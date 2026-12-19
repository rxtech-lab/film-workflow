import Foundation
import SwiftData

/// Exact poses are cached beside a film-owned .blend. An external save, a
/// different active scene or a package copy invalidates the cache.
nonisolated struct BlenderDraft: Codable, Sendable {
    let design: BlenderDesign
    let fingerprint: BlenderFingerprint
    // Earlier sidecars lack camera optics, shutter and animated orthographic scale.
    fileprivate static let currentPreviewVersion = 2
    var previewVersion: Int? = Self.currentPreviewVersion

    // Decoding and validating large triangle buffers should never block the viewport.
    @concurrent fileprivate static func cached(at url: URL, fingerprint: BlenderFingerprint, scene: String?) async -> BlenderDraft? {
        guard let data = try? Data(contentsOf: url), let draft = try? JSONDecoder().decode(Self.self, from: data),
              draft.fingerprint == fingerprint, draft.design.scene.name == scene,
              (try? draft.design.validate()) != nil else { return nil }
        return draft
    }

    @concurrent fileprivate func refreshingPreviews(from extracted: BlenderDesign) async throws -> BlenderDraft {
        // The .blend stores rounded transforms and may assign different IDs.
        // Match by unique object name and retain the editor's exact authored data.
        let byName = Dictionary(uniqueKeysWithValues: extracted.nodes.map { ($0.name, $0) })
        var updated = design
        updated.shutterSpeed = extracted.shutterSpeed
        for index in updated.nodes.indices {
            let saved = design.nodes[index]
            guard let fresh = byName[saved.name], saved.kind == fresh.kind else { continue }
            if saved.kind == .camera {
                updated.nodes[index].orthoScale = fresh.orthoScale
                updated.nodes[index].pose.aperture = fresh.pose.aperture
                updated.nodes[index].pose.focusDistance = fresh.pose.focusDistance
                // Optics-only keys were invisible to older readers. Keep the
                // authored precision for every other camera channel.
                let frames = Set(saved.keyframes.map(\.frame)).union(fresh.keyframes.map(\.frame))
                updated.nodes[index].keyframes = frames.sorted().map { frame in
                    var pose = saved.pose(at: frame)
                    let optics = fresh.pose(at: frame)
                    pose.orthoScale = optics.orthoScale
                    pose.aperture = optics.aperture
                    pose.focusDistance = optics.focusDistance
                    return BlenderKeyframe(frame: frame, pose: pose)
                }
            } else if saved.kind == .mesh || (saved.kind == .text && saved.text == fresh.text) {
                updated.nodes[index].preview = fresh.preview
                updated.nodes[index].previewText = fresh.previewText
                updated.nodes[index].dimensions = fresh.dimensions
                updated.nodes[index].center = fresh.center
            }
        }
        try updated.validate()
        return BlenderDraft(design: updated, fingerprint: fingerprint)
    }
}

/// Shared by the editor and agent tools. Write into a private staging area,
/// then switch the source reference and scene metadata in a single store save.
/// A movie remains independent of the source until BlenderPublication succeeds.
@MainActor
enum BlenderAuthoring {
    static func create(name: String, design: BlenderDesign, groupID: UUID? = nil,
                       context: ModelContext) async throws -> ImportedAsset {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { throw BlenderFailure("Give the 3D film a name.") }
        let asset = ImportedAsset(name: title, kind: .video, originalPath: "")
        asset.groupID = groupID
        try await write(design, to: asset, replacing: nil, context: context)
        return asset
    }

    static func load(
        _ asset: ImportedAsset,
        read: @MainActor (ProjectStorage, URL, BlenderScene?) async throws -> BlenderDesign = readDesign
    ) async throws -> BlenderDraft {
        guard let context = asset.modelContext, !asset.isDeleted, let link = asset.blenderLink,
              let source = asset.blenderSourceURL(), let fingerprint = BlenderFingerprint(source) else {
            throw BlenderFailure("Relink the 3D film before editing it.")
        }
        let storage = ProjectStorage.forContainer(context.container)
        let cache = source.deletingPathExtension().appendingPathExtension("json")
        var legacy: BlenderDraft?
        if link.managedSource != nil, storage.containsBlenderFile(cache),
           let draft = await BlenderDraft.cached(at: cache, fingerprint: fingerprint, scene: link.selected) {
            try Task.checkCancellation()
            try check(asset, context: context, draft: draft)
            if (draft.previewVersion ?? 0) >= BlenderDraft.currentPreviewVersion { return draft }
            legacy = draft
        }
        let draft: BlenderDraft
        do {
            let design = try await read(storage, source, link.scene)
            draft = try await legacy?.refreshingPreviews(from: design) ?? BlenderDraft(design: design, fingerprint: fingerprint)
        } catch {
            // A valid older draft remains editable offline. Never mask cancellation or a source change.
            try Task.checkCancellation()
            guard let legacy, !(error is CancellationError) else { throw error }
            try check(asset, context: context, draft: legacy)
            return legacy
        }
        try Task.checkCancellation()
        try check(asset, context: context, draft: draft)
        if legacy != nil, storage.containsBlenderFile(cache) {
            try? JSONEncoder().encode(draft).write(to: cache, options: .atomic)
        }
        return draft
    }

    private static func readDesign(_ storage: ProjectStorage, _ source: URL, _ scene: BlenderScene?) async throws -> BlenderDesign {
        let installation = try await installation()
        let directory = try storage.blenderJob(UUID())
        defer { try? FileManager.default.removeItem(at: directory) }
        return try await BlenderDesignService.read(installation: installation, source: source, directory: directory, scene: scene)
    }

    static func save(_ design: BlenderDesign, to asset: ImportedAsset, replacing draft: BlenderDraft) async throws {
        guard let context = asset.modelContext, design.scene.name == draft.design.scene.name else {
            throw BlenderFailure("Reopen the selected 3D scene before editing.")
        }
        try await write(design, to: asset, replacing: draft, context: context)
    }

    private static func installation() async throws -> BlenderInstallation {
        let service = BlenderInstallationService.shared
        await service.refresh().value
        try Task.checkCancellation()
        guard let installation = service.installation else {
            throw BlenderFailure("Set up Blender in Settings → External Editors first.")
        }
        return installation
    }

    private static func check(_ asset: ImportedAsset, context: ModelContext, draft: BlenderDraft) throws {
        guard asset.modelContext === context, !asset.isDeleted, let link = asset.blenderLink,
              link.selected == nil || link.selected == draft.design.scene.name,
              BlenderFingerprint(asset.blenderSourceURL()) == draft.fingerprint else {
            throw BlenderFailure("The 3D film source or selected scene changed. Reopen it before saving.")
        }
    }

    private static func write(_ design: BlenderDesign, to asset: ImportedAsset, replacing draft: BlenderDraft?,
                              context: ModelContext) async throws {
        try design.validate()
        if let draft { try check(asset, context: context, draft: draft) }
        let installation = try await installation()
        let storage = ProjectStorage.forContainer(context.container)
        let directory = try storage.blenderJob(UUID())
        defer { try? FileManager.default.removeItem(at: directory) }
        let output = try await BlenderDesignService.write(design, replacing: draft?.design, installation: installation,
                                                          source: asset.blenderSourceURL(), directory: directory)
        try Task.checkCancellation()
        try context.save()
        if let draft {
            try check(asset, context: context, draft: draft)
            // A separate ModelContext may have saved a replacement while
            // Blender was running, before SwiftData delivers a merge.
            let reader = ModelContext(context.container)
            let id = asset.id
            guard let saved = try reader.fetch(FetchDescriptor<ImportedAsset>(predicate: #Predicate { $0.id == id })).first,
                  saved.blenderLink == asset.blenderLink, saved.originalPath == asset.originalPath else {
                throw BlenderFailure("Another editor changed this footage. Reopen it before saving.")
            }
        }
        try publish(output, design: design, to: asset, context: context)
    }

    static func publish(_ output: URL, design: BlenderDesign, to asset: ImportedAsset, context: ModelContext) throws {
        let storage = ProjectStorage.forContainer(context.container)
        let managed = BlenderSource(owner: asset.id, revision: UUID())
        let file = storage.absoluteURL(for: managed.relativePath)
        let cache = file.deletingPathExtension().appendingPathExtension("json")
        let fm = FileManager.default
        guard storage.containsBlenderFile(file), storage.containsBlenderFile(cache) else {
            throw BlenderFailure("Invalid 3D film media folder.")
        }
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.moveItem(at: output, to: file)
        do {
            guard let fingerprint = BlenderFingerprint(file), fingerprint.size > 0 else {
                throw BlenderFailure("Blender did not produce a readable scene.")
            }
            let draft = BlenderDraft(design: design, fingerprint: fingerprint)
            try JSONEncoder().encode(draft).write(to: cache, options: .withoutOverwriting)
            var link = asset.blenderLink ?? BlenderLink()
            link.managedSource = managed
            link.failure = nil
            link.incompatible = false
            link.selected = design.scene.name
            link.scenes.removeAll { $0.name == design.scene.name }
            link.scenes.append(design.scene)
            // Let the workspace inspect the new file and generate a draft thumbnail.
            link.inspected = nil
            try asset.setBlenderLink(link)
            asset.originalPath = file.path
            asset.bookmarkData = nil
            asset.bookmarkIsSecurityScoped = false
            if link.movie == nil {
                asset.setDimensions(link.scene ?? design.scene)
                asset.thumbnailFilePath = nil
            }
            asset.updatedAt = Date()
            if asset.modelContext == nil { context.insert(asset) }
            do { try context.save() } catch {
                context.rollback()
                throw error
            }
        } catch {
            try? fm.removeItem(at: file)
            try? fm.removeItem(at: cache)
            throw error
        }
    }
}
