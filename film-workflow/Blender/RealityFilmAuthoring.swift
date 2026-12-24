import AppKit
import SwiftData

extension ImportedAsset {
    var isRealityFilm: Bool {
        !isBlender && kindEnum == .video && (realityDraft != nil || realityFilm != nil)
    }

    var is3DFilm: Bool { isBlender || isRealityFilm }
    var realityFrameRate: Int? { realityDraft?.realityKit.scene.fpsNumerator ?? realityFilm?.fps }
    var realityNeedsRender: Bool { realityDraft?.rendered == false || relativePath == nil }
}

@MainActor
enum RealityFilmAuthoring {
    static func create(name: String, scene: RealityFilm, groupID: UUID?, context: ModelContext) async throws -> ImportedAsset {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, scene.valid else { throw BlenderFailure("Check the 3D film name and output settings.") }
        let asset = ImportedAsset(name: title, kind: .video, originalPath: "")
        asset.groupID = groupID
        let draft = RealityFilmDraft(design: scene.editableDesign())
        try await store(draft, on: asset, replacing: nil, context: context)
        return asset
    }

    static func load(_ asset: ImportedAsset) throws -> RealityFilmDraft {
        guard !asset.isDeleted, asset.modelContext != nil, !asset.isBlender else {
            throw BlenderFailure("Reopen the RealityKit film before editing.")
        }
        if let draft = asset.realityDraft {
            try draft.realityKit.validate()
            return draft
        }
        // Old mobile and Mac takes contain a preset. Opening one never modifies the take.
        if let preset = asset.realityFilm {
            return RealityFilmDraft(design: preset.editableDesign(), revision: asset.id, rendered: true)
        }
        throw BlenderFailure("The RealityKit scene is unavailable.")
    }

    static func save(_ design: BlenderDesign, to asset: ImportedAsset, replacing revision: UUID) async throws -> UUID {
        guard let context = asset.modelContext else { throw BlenderFailure("The 3D film is closed.") }
        var draft = RealityFilmDraft(design: design)
        draft.movieByteCount = asset.realityDraft?.movieByteCount
        try await store(draft, on: asset, replacing: revision, context: context)
        return draft.revision
    }

    private static func store(_ draft: RealityFilmDraft, on asset: ImportedAsset, replacing revision: UUID?,
                              context: ModelContext) async throws {
        let design = draft.realityKit
        try design.validate()
        let data = try JSONEncoder().encode(draft)
        let poster = asset.relativePath == nil ? await BlenderDraftRenderer(design: design)
            .image(at: 0, maximumSize: CGSize(width: 800, height: 800)) : nil
        try Task.checkCancellation()
        try context.save()
        if let revision {
            try check(asset, context: context, revision: revision)
        }
        let storage = ProjectStorage.forContainer(context.container)
        let thumbnail = try renderFolder(for: asset, storage: storage).appendingPathComponent(draft.revision.uuidString + ".jpg")
        if let poster, let jpeg = NSBitmapImageRep(cgImage: poster).representation(using: .jpeg, properties: [:]),
           (try? jpeg.write(to: thumbnail, options: .atomic)) != nil {
            asset.thumbnailFilePath = storage.relativePath(for: thumbnail)
        }
        asset.captureMetadata = data
        asset.setDimensions(design.scene)
        asset.updatedAt = Date()
        if revision == nil { context.insert(asset) }
        do { try context.save() }
        catch {
            context.rollback()
            try? FileManager.default.removeItem(at: thumbnail)
            throw error
        }
    }

    // Use the same generation directory as Blender so a playing clip or an in-flight
    // export can finish reading an older render. ProjectStorage collects it on reopen.
    private static func renderFolder(for asset: ImportedAsset, storage: ProjectStorage) throws -> URL {
        let folder = storage.blenderFolder(for: asset.id).appendingPathComponent("Renders")
        guard storage.containsBlenderFile(folder) else { throw BlenderFailure("Invalid 3D film folder.") }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private static func check(_ asset: ImportedAsset, context: ModelContext, revision: UUID) throws {
        let id = asset.id
        let reader = ModelContext(context.container)
        guard !asset.isDeleted, asset.modelContext === context,
              let persisted = try reader.fetch(FetchDescriptor<ImportedAsset>(predicate: #Predicate { $0.id == id })).first,
              persisted.captureMetadata == asset.captureMetadata, persisted.relativePath == asset.relativePath,
              try load(asset).revision == revision else {
            throw BlenderFailure("The RealityKit scene changed. Reopen it before saving or rendering.")
        }
    }

    static func render(_ asset: ImportedAsset, id: UUID, preview: @escaping (CGImage) -> Void,
                       progress: (BlenderRenderProgress) -> Void) async throws {
        guard let context = asset.modelContext else { throw BlenderFailure("The 3D film is closed.") }
        try Task.checkCancellation()
        var draft = try load(asset)
        let scene = draft.realityKit.scene
        let storage = ProjectStorage.forContainer(context.container)
        // Autosave scans the whole media tree, including unreferenced files.
        // Keep the writer in an excluded job folder until verification completes.
        let job = try storage.blenderJob(id)
        defer { try? FileManager.default.removeItem(at: job) }
        let staged = job.appendingPathComponent(id.uuidString + ".mov")
        let renderer = try RealityFilmRenderer(design: draft.realityKit)
        var poster: CGImage?
        try await renderer.write(to: staged, preview: { image in
            if poster == nil { poster = image }
            preview(image)
        }) { fraction in
            progress(.init(frame: Int((Double(scene.frameCount) * fraction).rounded()), total: scene.frameCount,
                           stage: "RealityKit", previewURL: nil, fraction: fraction))
        }
        guard let file = BlenderFingerprint(staged), file.size > 0,
              let probe = await VideoThumbnailer.probe(url: staged),
              probe.width == scene.width, probe.height == scene.height,
              abs(probe.duration - scene.duration) < 0.01 else {
            throw BlenderFailure("Couldn’t verify the RealityKit movie.")
        }
        try Task.checkCancellation()
        try context.save()
        try check(asset, context: context, revision: draft.revision)
        draft.rendered = true
        draft.movieByteCount = file.size
        let data = try JSONEncoder().encode(draft)
        let folder = try renderFolder(for: asset, storage: storage)
        let movie = folder.appendingPathComponent(staged.lastPathComponent)
        let thumbnail = folder.appendingPathComponent(id.uuidString + ".jpg")
        guard let path = storage.relativePath(for: movie) else { throw BlenderFailure("Invalid 3D film folder.") }
        try FileManager.default.moveItem(at: staged, to: movie)
        if let poster, let jpeg = NSBitmapImageRep(cgImage: poster).representation(using: .jpeg, properties: [:]),
           (try? jpeg.write(to: thumbnail, options: .atomic)) != nil {
            asset.thumbnailFilePath = storage.relativePath(for: thumbnail)
        }
        asset.relativePath = path
        asset.captureMetadata = data
        asset.updatedAt = Date()
        do { try context.save() }
        catch {
            context.rollback()
            try? FileManager.default.removeItem(at: movie)
            try? FileManager.default.removeItem(at: thumbnail)
            throw error
        }
    }
}
