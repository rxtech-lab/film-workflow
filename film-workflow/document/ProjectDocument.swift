import AppKit
import Foundation
import SwiftData

import FilmCoreProtocol

/// One open `.rxfilmstudio` package.
///
/// A live in-memory projection for SwiftUI. The CLI owns all package IO.
@MainActor
@Observable
final class ProjectDocument: Identifiable {
    let id: UUID
    let packageURL: URL
    let container: ModelContainer
    let storage: ProjectStorage
    let session: RemoteFilmDocumentSession?
    let editorStore: FilmEditorStore
    let blender = BlenderWorkspace()
    @ObservationIgnored let previewInputs = FilmPreviewInputs()
    let metadata: DocumentMetadata
    @ObservationIgnored weak var broadcastDesk: BroadcastDesk?
    @ObservationIgnored private(set) var panelLayout: DocumentPanelLayout
    @ObservationIgnored private var recovery: Task<Void, Never>?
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

    private init(packageURL: URL, client: FilmCoreClient, state: FilmCoreClient.InitialState,
                 staging: FilmMediaStaging) throws {
        let metadata = try Self.readMetadata(at: packageURL)
        guard metadata.id == state.snapshot.filmID else { throw RPCError.incompatible }
        let storage = ProjectStorage(packageURL: staging.directory, documentURL: packageURL)
        try storage.ensureDirectories()
        let config = ModelConfiguration(schema: Self.schema, isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: Self.schema, configurations: [config])
        ProjectStorage.register(storage, for: container)
        let session = try RemoteFilmDocumentSession(client: client, initial: state,
                                                    staging: staging, context: container.mainContext)
        self.session = session
        storage.session = session
        editorStore = FilmEditorStore(session: session, context: container.mainContext)
        id = metadata.id
        self.packageURL = packageURL
        self.container = container
        self.storage = storage
        self.metadata = metadata
        panelLayout = (try? state.layout.decode(DocumentPanelLayout.self)) ?? DocumentPanelLayout()
    }

    static func create(at url: URL, mode: ProjectMode = .video, id: UUID = UUID()) throws -> ProjectDocument {
        if FileManager.default.fileExists(atPath: url.path) { throw ProjectDocumentError.alreadyExists(url) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        return try connect(url, create: true, mode: mode, id: id)
    }

    static func open(_ url: URL) throws -> ProjectDocument {
        let metadata = try readMetadata(at: url)
        guard metadata.formatVersion <= DocumentMetadata.currentFormatVersion else {
            throw ProjectDocumentError.unsupportedFormat(metadata.formatVersion)
        }
        do { return try connect(url, create: false) }
        catch let error as RPCError where error.message == ProjectDocumentError.missingStore(url).localizedDescription {
            throw ProjectDocumentError.missingStore(url)
        }
    }

    private static func connect(_ url: URL, create: Bool, mode: ProjectMode = .video, id: UUID = UUID()) throws -> ProjectDocument {
        let url = url.standardizedFileURL
        let client = try FilmCoreClient(film: url)
        var params = RemoteFilmDocumentSession.parameters()
        if create {
            params["filmID"] = .string(id.uuidString)
            params["mode"] = .string(mode.rawValue)
        }
        let state = try FilmOpening().open(client, create: create, params: params)
        return try finishOpen(url, client, state)
    }

    static func openForEditor(_ url: URL) async throws -> ProjectDocument {
        let url = url.standardizedFileURL
        let client = try FilmCoreClient(film: url)
        let state = try await client.connect(create: false, params: RemoteFilmDocumentSession.parameters())
        return try finishOpen(url, client, state)
    }

    private static func finishOpen(_ url: URL, _ client: FilmCoreClient,
                                   _ state: FilmCoreClient.InitialState) throws -> ProjectDocument {
        do {
            let document = try ProjectDocument(packageURL: url, client: client, state: state,
                                               staging: FilmMediaStaging(package: url))
            document.recovery = Task { await RecordingRecoveryService.recover(document) }
            return document
        } catch {
            Task { try? await client.close() }
            throw error
        }
    }

    func save() {
        broadcastDesk?.save()
        savePanelLayout()
        let context = container.mainContext
        if context.hasChanges {
            try? context.save()
        }
        session?.scheduleSave()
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
            session?.workspace(try .encode(panelLayout))
            panelLayoutNeedsSave = false
        } catch {
            // Retain the dirty flag so the next resize or document save retries.
            NSLog("Could not save panel layout: %@", error.localizedDescription)
        }
    }

    func finishRecovery() async {
        await recovery?.value
        recovery = nil
    }

    /// Flushes changes and releases per-document registrations. Stops the
    /// native Remotion preview if it is serving a project inside this package.
    @discardableResult
    func close() async -> Bool {
        await finishRecovery()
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
        // A second projection of this film or a duplicated package shares
        // the film ID, but it must not stop the owning editor's recorder.
        if RecordingSession.shared.document === self { await RecordingSession.shared.stop() }
        if AudioRecordingSession.shared.document === self {
            await AudioRecordingSession.shared.stopRecording()
            AudioRecordingWindowController.shared.close()
        }
        save()
        #if os(macOS)
        RemotionProjectWatcher.stopAll(in: storage.packageURL)
        #endif
        do { try await session?.close() }
        catch {
            NSLog("Could not close film %@: %@", displayName, error.localizedDescription)
            return false
        }
        ProjectStorage.unregister(container: container)
        return true
    }
}
