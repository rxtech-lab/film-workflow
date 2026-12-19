import AppKit
import Foundation
import Observation
import SwiftData
import VideoEditorCore

/// One coordinator per open film. Sheets can be dismissed while a render
/// continues. The job is intentionally transient, the last good movie is not.
@Observable @MainActor
final class BlenderWorkspace {
    enum Action { case inspect, open, render }
    struct Request: Identifiable {
        let id = UUID()
        let asset: ImportedAsset
        let action: Action
    }
    struct Job {
        let id: UUID
        let asset: ImportedAsset
        let start = Date()
        var progress: BlenderRenderProgress?
        var preview: NSImage?
    }
    enum SourceState { case missing, changed, current }

    var assets: [UUID: ImportedAsset] = [:]
    var badges: [String: String] {
        Dictionary(uniqueKeysWithValues: assets.values.map { ($0.clipSource.id, "Blender") })
    }
    var setup: Request?
    var missing: Request?
    var progressVisible = false
    var error: String? {
        didSet { if error == nil { retry = nil } }
    }
    private(set) var retry: Request?
    private(set) var job: Job?
    private(set) var inspecting: UUID?
    private(set) var revision = 0
    private(set) var sourceStates: [UUID: SourceState] = [:]
    @ObservationIgnored private var renderTask: Task<Void, Never>?
    @ObservationIgnored private var inspectionTask: Task<Void, Never>?
    @ObservationIgnored private var pendingActions: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var attempted: [UUID: BlenderFingerprint] = [:]
    @ObservationIgnored private static var activeRender: UUID?
    private let resolveInstallation: (@MainActor () -> BlenderInstallation?)?
    private let open: @MainActor (URL, BlenderInstallation) async throws -> Void

    init(resolveInstallation: (@MainActor () -> BlenderInstallation?)? = nil,
         open: @escaping @MainActor (URL, BlenderInstallation) async throws -> Void = BlenderProvider.open) {
        self.resolveInstallation = resolveInstallation
        self.open = open
    }

    /// Lookup by stable film-local ID on each action. A name is not unique,
    /// and a split clip may have been created long before a relink.
    static func linkedAsset(for source: ClipSource, in context: ModelContext) -> ImportedAsset? {
        guard let (prefix, id) = DocumentMediaResolver.parse(source.id), prefix == .imported,
              let asset = try? context.fetch(FetchDescriptor<ImportedAsset>(predicate: #Predicate { $0.id == id })).first,
              asset.isBlender else { return nil }
        return asset
    }

    func status(_ asset: ImportedAsset) -> String {
        if job?.asset.id == asset.id { return "Rendering" }
        if sourceStates[asset.id] == .missing { return "Source Missing" }
        guard let link = asset.blenderLink else { return "Unreadable Link" }
        if inspecting == asset.id { return "Reading Scene" }
        if link.incompatible { return "Replacement Incompatible" }
        if sourceStates[asset.id] == .changed { return "Source Changed" }
        if link.failure != nil { return "Render Failed" }
        if link.movie != nil {
            if asset.resolveURL() == nil { return "Movie Missing" }
            return link.needsRender ? "Settings Changed" : "Ready"
        }
        return BlenderInstallationService.shared.installation == nil ? "Blender Required" : "Not Rendered"
    }

    /// Blender may return several kilobytes of diagnostics. The File inspector
    /// keeps the full log, while an alert should fit on the user's screen.
    static func summary(_ message: String) -> String {
        guard message.count > 360 else { return message }
        let first = message.split(separator: "\n").first ?? ""
        return String(first.prefix(260)) + "\nSee the File inspector for details."
    }

    func updateState(_ asset: ImportedAsset) {
        let current = BlenderFingerprint(asset.blenderSourceURL())
        let link = asset.blenderLink
        let baseline = link?.movie?.fingerprint ?? link?.inspected
        let state: SourceState = current == nil ? .missing :
            (baseline != nil && current != baseline ? .changed : .current)
        if sourceStates[asset.id] != state { sourceStates[asset.id] = state }
    }

    func observe(_ assets: [ImportedAsset]) async {
        self.assets = Dictionary(uniqueKeysWithValues: assets.map { ($0.id, $0) })
        guard !assets.isEmpty else { return }
        let service = BlenderInstallationService.shared
        await service.refresh().value
        while !Task.isCancelled {
            for asset in assets where asset.modelContext != nil && !asset.isDeleted {
                updateState(asset)
            }
            if let installation = service.installation {
                if !FileManager.default.isExecutableFile(atPath: installation.executableURL.path) {
                    service.refresh()
                } else if inspecting == nil, job == nil {
                    for asset in assets where asset.modelContext != nil && !asset.isDeleted {
                        guard let fingerprint = BlenderFingerprint(asset.blenderSourceURL()),
                              asset.blenderLink?.inspected != fingerprint,
                              attempted[asset.id] != fingerprint else { continue }
                        inspect(asset, installation: installation)
                        break
                    }
                }
            }
            try? await Task.sleep(for: .seconds(1))
        }
    }

    /// Reserve the inspection before yielding. A setup continuation and the
    /// file watcher can both try to start the first read on the same turn.
    private func inspect(_ asset: ImportedAsset, installation: BlenderInstallation) {
        guard inspectionTask == nil, job == nil else { return }
        inspecting = asset.id
        inspectionTask = Task {
            defer {
                inspecting = nil
                inspectionTask = nil
            }
            await readScene(asset, installation: installation)
        }
    }

    private func readScene(_ asset: ImportedAsset, installation: BlenderInstallation) async {
        guard !Task.isCancelled, !asset.isDeleted else { return }
        guard let context = asset.modelContext, let url = asset.blenderSourceURL(),
              let fingerprint = BlenderFingerprint(url), let old = asset.blenderLink else { return }
        attempted[asset.id] = fingerprint
        do {
            let storage = ProjectStorage.for(model: asset)
            let directory = try storage.blenderJob(UUID())
            defer { try? FileManager.default.removeItem(at: directory) }
            let result = try await BlenderProvider.inspect(installation: installation, source: url, directory: directory)
            try Task.checkCancellation()
            guard asset.modelContext != nil, !asset.isDeleted, old == asset.blenderLink,
                  fingerprint == BlenderFingerprint(asset.blenderSourceURL()) else {
                attempted[asset.id] = nil
                return
            }
            var link = old
            link.apply(result, fingerprint: fingerprint)
            link.failure = nil
            link.incompatible = false
            if link.movie == nil {
                if let scene = link.scene { asset.setDimensions(scene) }
                if let thumbnail = result.thumbnailURL {
                    let folder = storage.blenderFolder(for: asset.id)
                    guard storage.containsBlenderFile(folder) else { throw BlenderFailure("Invalid Blender media folder.") }
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    let destination = folder.appendingPathComponent("Thumbnail.jpg")
                    try Data(contentsOf: thumbnail).write(to: destination, options: .atomic)
                    asset.thumbnailFilePath = storage.relativePath(for: destination)
                } else {
                    asset.thumbnailFilePath = nil
                }
            }
            try asset.setBlenderLink(link)
            asset.updatedAt = Date()
            try context.save()
            updateState(asset)
        } catch {
            if Task.isCancelled { attempted[asset.id] = nil }
            else if asset.modelContext === context, !asset.isDeleted, old == asset.blenderLink,
                    fingerprint == BlenderFingerprint(asset.blenderSourceURL()) {
                record(error, asset: asset)
            }
        }
    }

    func perform(_ action: Action, on asset: ImportedAsset) {
        guard asset.modelContext != nil, !asset.isDeleted else { return }
        if let resolveInstallation {
            perform(action, on: asset, installation: resolveInstallation())
            return
        }
        // A double click, relink or document close can supersede a pending
        // request. Only resolve the live source and reserve the job after detection.
        let id = asset.id
        pendingActions[id]?.cancel()
        let service = BlenderInstallationService.shared
        let discovery = service.refresh()
        pendingActions[id] = Task {
            await discovery.value
            guard !Task.isCancelled else { return }
            pendingActions[id] = nil
            perform(action, on: asset, installation: service.installation)
        }
    }

    private func perform(_ action: Action, on asset: ImportedAsset, installation: BlenderInstallation?) {
        guard asset.modelContext != nil, !asset.isDeleted else { return }
        let request = Request(asset: asset, action: action)
        if action == .render, job?.asset.id == asset.id { progressVisible = true; return }
        guard asset.blenderSourceURL() != nil else {
            missing = request
            return
        }
        guard let installation else { setup = request; return }
        switch action {
        case .inspect:
            attempted[asset.id] = nil
            inspect(asset, installation: installation)
        case .open:
            Task {
                guard asset.modelContext != nil, !asset.isDeleted else { return }
                guard let source = asset.blenderSourceURL() else { missing = request; return }
                do { try await open(source, installation) }
                catch { self.error = error.localizedDescription }
            }
        case .render:
            do { try startRender(asset, installation: installation) }
            catch { self.error = error.localizedDescription }
        }
    }

    /// Reserve the same job for the UI and agent before returning to either caller.
    func startRender(_ asset: ImportedAsset, installation: BlenderInstallation) throws {
        guard asset.modelContext != nil, !asset.isDeleted, let link = asset.blenderLink else {
            throw BlenderFailure("The Blender link is unreadable.")
        }
        guard let url = asset.blenderSourceURL(), let fingerprint = BlenderFingerprint(url) else {
            throw BlenderFailure("Relink the missing Blender source before rendering.")
        }
        if job?.asset.id == asset.id { return }
        guard Self.activeRender == nil else {
            throw BlenderFailure("Another Blender render is running. Wait for it to finish or cancel it first.")
        }
        let id = UUID()
        Self.activeRender = id
        job = Job(id: id, asset: asset)
        progressVisible = true
        // A library action can arrive partway through automatic inspection.
        // Only the render may apply metadata once the job owns this asset.
        inspectionTask?.cancel()
        renderTask = Task { [inspectionTask] in
            await inspectionTask?.value
            await render(asset, id: id, installation: installation, url: url, fingerprint: fingerprint, settings: link)
        }
    }

    func cancel() {
        for action in pendingActions.values { action.cancel() }
        pendingActions.removeAll()
        inspectionTask?.cancel()
        renderTask?.cancel()
    }

    func relink(_ asset: ImportedAsset, then action: Action = .inspect) {
        let picker = NSOpenPanel()
        picker.allowedContentTypes = [.blenderProject]
        picker.prompt = "Relink"
        picker.message = "Select the original Blender project for “\(asset.name)”."
        guard picker.runModal() == .OK, let url = picker.url else { return }
        relink(asset, to: url, then: action)
    }

    func relink(_ asset: ImportedAsset, to url: URL, then action: Action = .inspect) {
        guard let context = asset.modelContext, !asset.isDeleted else { return }
        do {
            try context.save()
            pendingActions.removeValue(forKey: asset.id)?.cancel()
            if job?.asset.id == asset.id || inspecting == asset.id { cancel() }
            do {
                try asset.linkBlenderSource(url)
                try context.save()
            } catch {
                context.rollback()
                throw error
            }
            updateState(asset)
            attempted[asset.id] = nil
            if action != .inspect || BlenderInstallationService.shared.installation != nil {
                perform(action, on: asset)
            }
        } catch { self.error = error.localizedDescription }
    }

    func save(_ link: BlenderLink, for asset: ImportedAsset) {
        guard let context = asset.modelContext, !asset.isDeleted, asset.blenderLink?.movie == link.movie else { return }
        do {
            var next = link
            next.failure = nil
            next.incompatible = false
            try context.save()
            do {
                try asset.setBlenderLink(next)
                if next.movie == nil, let scene = next.scene { asset.setDimensions(scene) }
                asset.updatedAt = Date()
                try context.save()
            } catch {
                context.rollback()
                throw error
            }
        } catch { self.error = error.localizedDescription }
    }

    func importSeparately(_ asset: ImportedAsset, state: EditorWindowState) {
        guard let context = asset.modelContext, let source = asset.blenderSourceURL(),
              var link = asset.blenderLink else { return }
        do {
            let copy = ImportedAsset(name: asset.name + " (New Timing)", kind: .video, originalPath: source.path)
            try copy.linkBlenderSource(source)
            copy.groupID = asset.groupID
            link.movie = nil
            link.failure = nil
            link.incompatible = false
            try copy.setBlenderLink(link)
            if let scene = link.scene { copy.setDimensions(scene) }
            context.insert(copy)
            try context.save()
            state.select(copy.libraryItemID)
            perform(.render, on: copy)
        } catch { self.error = error.localizedDescription }
    }

    private func render(_ asset: ImportedAsset, id: UUID, installation: BlenderInstallation,
                        url: URL, fingerprint: BlenderFingerprint, settings: BlenderLink) async {
        defer {
            if Self.activeRender == id { Self.activeRender = nil }
            if job?.id == id {
                job = nil
                renderTask = nil
                progressVisible = false
            }
        }
        guard !Task.isCancelled, let context = asset.modelContext, !asset.isDeleted else { return }
        var link = settings
        do {
            guard asset.blenderLink == settings, asset.blenderSourceURL() == url,
                  BlenderFingerprint(url) == fingerprint else {
                throw BlenderFailure("The source or settings changed. Render again.")
            }
            let storage = ProjectStorage.for(model: asset)
            if link.inspected != fingerprint {
                let probe = try storage.blenderJob(UUID())
                defer { try? FileManager.default.removeItem(at: probe) }
                let result = try await BlenderProvider.inspect(installation: installation, source: url, directory: probe)
                try Task.checkCancellation()
                guard asset.modelContext === context, !asset.isDeleted, asset.blenderLink == link, asset.blenderSourceURL() == url,
                      BlenderFingerprint(url) == fingerprint else { throw BlenderFailure("Source Changed. Render again.") }
                link.apply(result, fingerprint: fingerprint)
            }
            guard let scene = link.scene, link.scenes.contains(where: { $0.name == scene.name }) else {
                throw BlenderFailure("The selected scene is missing. Choose a scene in the File inspector.")
            }
            link.failure = nil
            link.incompatible = false
            try asset.setBlenderLink(link)
            let directory = try storage.blenderJob(id)
            defer { try? FileManager.default.removeItem(at: directory) }
            let result = try await BlenderProvider.render(installation: installation, source: url,
                directory: directory, scene: scene, transparent: link.transparent) { [weak self] value in
                Task { @MainActor [weak self] in
                    guard let self, self.job?.id == id, value.fraction >= (self.job?.progress?.fraction ?? 0) else { return }
                    self.job?.progress = value
                    if let url = value.previewURL, let image = NSImage(contentsOf: url) {
                        self.job?.preview = image
                    }
                }
            }
            try Task.checkCancellation()
            guard job?.id == id, !asset.isDeleted, asset.modelContext === context,
                  asset.blenderSourceURL() == url, BlenderFingerprint(url) == fingerprint else {
                throw BlenderFailure("Source Changed. Render again to use the latest save.")
            }
            try BlenderPublication.publish(result, to: asset, job: id, fingerprint: fingerprint,
                                           expected: link, context: context)
            updateState(asset)
            revision += 1
        } catch {
            guard !Task.isCancelled, asset.modelContext != nil, !asset.isDeleted else { return }
            updateState(asset)
            if asset.blenderLink == settings || asset.blenderLink == link {
                record(error, asset: asset)
                retry = Request(asset: asset, action: .render)
            }
            self.error = Self.summary(error.localizedDescription)
        }
    }

    private func record(_ error: Error, asset: ImportedAsset) {
        guard var link = asset.blenderLink, !asset.isDeleted else { return }
        link.failure = error.localizedDescription
        link.incompatible = error is BlenderCompatibilityError
        try? asset.setBlenderLink(link)
    }
}
