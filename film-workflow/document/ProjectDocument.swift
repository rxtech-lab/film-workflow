import AppKit
import Foundation
import SwiftData

nonisolated enum ProjectMode: String, Codable, Sendable, CaseIterable, Identifiable {
    case video
    case streaming

    var id: String { rawValue }
}

nonisolated struct DocumentMetadata: Codable, Sendable {
    static let currentFormatVersion = 2

    var id: UUID
    var formatVersion: Int
    var createdAt: Date
    var appVersion: String
    var mode: ProjectMode = .video
}

extension DocumentMetadata {
    nonisolated init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        formatVersion = try values.decode(Int.self, forKey: .formatVersion)
        createdAt = try values.decode(Date.self, forKey: .createdAt)
        appVersion = try values.decode(String.self, forKey: .appVersion)
        // Older projects, including partially built films, already store their
        // imported footage and any edits in the ordinary editor's library.
        mode = try values.decodeIfPresent(ProjectMode.self, forKey: .mode) ?? .video
    }
}

enum ProjectDocumentError: LocalizedError {
    case notAPackage(URL)
    case missingStore(URL)
    case unsupportedFormat(Int)
    case alreadyExists(URL)

    var errorDescription: String? {
        switch self {
        case .notAPackage(let url):
            return "\"\(url.lastPathComponent)\" is not a RxFilmStudio film."
        case .missingStore(let url):
            return "\"\(url.lastPathComponent)\" is missing its library database."
        case .unsupportedFormat(let v):
            return "This film was saved by a newer version of RxFilmStudio (format \(v))."
        case .alreadyExists(let url):
            return "\"\(url.lastPathComponent)\" already exists."
        }
    }
}

/// One open `.rxfilmstudio` package.
///
/// Owns the SwiftData container for that film. SwiftData autosaves into the
/// package in place, so there is no explicit dirty state; `save()` only flushes
/// pending changes at moments where a copy of the package might be taken.
@MainActor
@Observable
final class ProjectDocument: Identifiable {
    let id: UUID
    let packageURL: URL
    let container: ModelContainer
    let storage: ProjectStorage
    let blender = BlenderWorkspace()
    let metadata: DocumentMetadata
    @ObservationIgnored weak var broadcastDesk: BroadcastDesk?
    @ObservationIgnored private(set) var panelLayout: DocumentPanelLayout
    @ObservationIgnored private var panelLayoutSaveTask: Task<Void, Never>?
    @ObservationIgnored private var panelLayoutNeedsSave = false

    var displayName: String {
        packageURL.deletingPathExtension().lastPathComponent
    }

    @ObservationIgnored let storyboardWindows = NSHashTable<NSWindow>.weakObjects()
    var storyboardIntent: StoryboardIntent?
    var storyboardLink: StoryboardLink?
    /// The moment a view showing this film should move to next; see
    /// ``TimelineFocus``. Set by whatever changed the timeline, consumed by the
    /// editor window.
    var pendingTimelineFocus: TimelineFocus?

    /// Every model persisted inside a film. Agent threads live in the app-level
    /// store instead (`AppModelContainer`), because they span films.
    static let schema = Schema([
        ScreenRecordingProject.self,
        RecordingTake.self,
        AudioRecordingProject.self,
        AudioRecordingTake.self,
        MusicProject.self,
        GeneratedMusic.self,
        NarrativeProject.self,
        GeneratedNarrative.self,
        RemotionProject.self,
        ImageGenProject.self,
        GeneratedImage.self,
        VideoGenProject.self,
        GeneratedVideo.self,
        CaptionProject.self,
        CaptionSegment.self,
        ProjectGroup.self,
        RemotionRender.self,
        StoryboardProject.self,
        SequenceProject.self,
        SequenceRender.self,
        ImportedAsset.self,
    ])

    private init(packageURL: URL, metadata: DocumentMetadata) throws {
        let storage = ProjectStorage(packageURL: packageURL)
        try storage.ensureDirectories()
        let configuration = ModelConfiguration(schema: Self.schema, url: storage.storeURL)
        let container = try ModelContainer(for: Self.schema, configurations: [configuration])
        ProjectStorage.register(storage, for: container)

        storage.recoverBlenderMedia(context: container.mainContext)
        self.id = metadata.id
        self.packageURL = storage.packageURL
        self.container = container
        self.storage = storage
        self.metadata = metadata
        self.panelLayout = (try? JSONDecoder().decode(
            DocumentPanelLayout.self,
            from: Data(contentsOf: storage.packageURL.appendingPathComponent("Workspace.json"))
        )) ?? DocumentPanelLayout()
    }

    /// Creates a new, empty film at `url` (which must end in `.rxfilmstudio`).
    static func create(at url: URL, mode: ProjectMode = .video, id: UUID = UUID()) throws -> ProjectDocument {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: url.path) else { throw ProjectDocumentError.alreadyExists(url) }
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
        let metadata = DocumentMetadata(
            id: id,
            formatVersion: DocumentMetadata.currentFormatVersion,
            createdAt: Date(),
            appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "",
            mode: mode
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(metadata).write(to: url.appendingPathComponent(ProjectStorage.metadataFilename))
        return try ProjectDocument(packageURL: url, metadata: metadata)
    }

    /// Inspect a package without opening SwiftData or running migrations.
    static func readMetadata(at url: URL) throws -> DocumentMetadata {
        let metadataURL = url.appendingPathComponent(ProjectStorage.metadataFilename)
        guard let data = try? Data(contentsOf: metadataURL) else {
            throw ProjectDocumentError.notAPackage(url)
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(DocumentMetadata.self, from: data)
    }

    /// Opens an existing film, validating its metadata and store.
    static func open(_ url: URL) throws -> ProjectDocument {
        let fm = FileManager.default
        let metadataURL = url.appendingPathComponent(ProjectStorage.metadataFilename)
        var metadata = try readMetadata(at: url)
        guard metadata.formatVersion <= DocumentMetadata.currentFormatVersion else {
            throw ProjectDocumentError.unsupportedFormat(metadata.formatVersion)
        }
        // Never let SwiftData recreate an empty library and make recovery
        // mistake the film's committed Blender movies for abandoned renders.
        let storage = ProjectStorage(packageURL: url)
        if fm.fileExists(atPath: storage.blenderRoot.path),
           (try? storage.storeURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0 == 0 {
            throw ProjectDocumentError.missingStore(url)
        }
        let needsMigration = metadata.formatVersion < DocumentMetadata.currentFormatVersion
        if needsMigration {
            let backup = url.deletingLastPathComponent().appendingPathComponent(url.lastPathComponent + ".before-recording-migration-" + UUID().uuidString)
            try fm.copyItem(at: url, to: backup)
            metadata.formatVersion = DocumentMetadata.currentFormatVersion
        }
        let document = try ProjectDocument(packageURL: url, metadata: metadata)
        if needsMigration {
            let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
            try encoder.encode(metadata).write(to: metadataURL, options: .atomic)
        }
        Task { await RecordingRecoveryService.recover(document) }
        return document
    }

    func save() {
        broadcastDesk?.save()
        savePanelLayout()
        let context = container.mainContext
        if context.hasChanges {
            try? context.save()
        }
    }

    func setEffectsBrowserVisible(_ visible: Bool) {
        panelLayout.effectsBrowserVisible = visible
        panelLayoutNeedsSave = true
        savePanelLayout()
    }

    func setFootageBrowserVisible(_ visible: Bool) {
        panelLayout.footageBrowserVisible = visible
        panelLayoutNeedsSave = true
        savePanelLayout()
    }

    func setPanelSizes(_ sizes: [Double], for panel: DocumentPanelLayout.Panel) {
        guard sizes.count >= 2, sizes.allSatisfy({ $0.isFinite && $0 > 0 }),
              panelLayout.splits[panel.rawValue] != sizes else { return }
        panelLayout.splits[panel.rawValue] = sizes
        panelLayoutNeedsSave = true
        panelLayoutSaveTask?.cancel()
        panelLayoutSaveTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            self?.savePanelLayout()
        }
    }

    private func savePanelLayout() {
        panelLayoutSaveTask?.cancel()
        panelLayoutSaveTask = nil
        guard panelLayoutNeedsSave else { return }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(panelLayout).write(
                to: packageURL.appendingPathComponent("Workspace.json"), options: .atomic
            )
            panelLayoutNeedsSave = false
        } catch {
            // Retain the dirty flag so the next resize or document save retries.
            NSLog("Could not save panel layout: %@", error.localizedDescription)
        }
    }

    /// Flushes changes and releases per-document registrations. Stops the
    /// native Remotion preview if it is serving a project inside this package.
    func close() async {
        // Tear down children before unregistering their shared media storage.
        // A SwiftUI dismiss action can target an active sheet instead.
        for window in storyboardWindows.allObjects where window.isVisible || window.isMiniaturized {
            if let sheet = window.attachedSheet { window.endSheet(sheet, returnCode: .cancel) }
            window.close()
        }
        storyboardWindows.removeAllObjects()
        await broadcastDesk?.close()
        blender.cancel()
        // Stops this film's local render; its restart settings stay saved.
        LocalVideoGenerationQueue.shared.cancelRenders(documentID: id)
        if RecordingSession.shared.document?.id == id { await RecordingSession.shared.stop() }
        if AudioRecordingSession.shared.document?.id == id {
            await AudioRecordingSession.shared.stopRecording()
            AudioRecordingWindowController.shared.close()
        }
        save()
        #if os(macOS)
        RemotionProjectWatcher.stopAll(in: packageURL)
        #endif
        ProjectStorage.unregister(container: container)
    }
}
