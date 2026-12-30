import FilmCoreProtocol
import AppKit
import SwiftData
import SwiftUI
import TipKit
import UniformTypeIdentifiers
import VideoEditorCore

/// The Final Cut–style editor: library, viewer, inspector and timeline.
struct EditorWindowView: View {
    let document: ProjectDocument

    @Environment(\.modelContext) private var modelContext
    @Environment(\.openWindow) private var openWindow
    @Environment(\.undoManager) private var undoManager
    @Environment(AgentController.self) private var agentController

    private var recordings: [ScreenRecordingProject] { document.editorStore.recordings }
    private var audioRecordings: [AudioRecordingProject] { document.editorStore.audioRecordings }
    private var music: [MusicProject] { document.editorStore.music }
    private var narrations: [NarrativeProject] { document.editorStore.narrations }
    private var captions: [CaptionProject] { document.editorStore.captions }
    private var images: [ImageGenProject] { document.editorStore.images }
    private var videos: [VideoGenProject] { document.editorStore.videos }
    private var remotions: [RemotionProject] { document.editorStore.remotions }
    private var imported: [ImportedAsset] { document.editorStore.imported }
    private var storyboards: [StoryboardProject] { document.editorStore.storyboards }
    private var sequences: [SequenceProject] { document.editorStore.sequences }
    private var groups: [ProjectGroup] { document.editorStore.groups }
    private var sequenceRenders: [SequenceRender] { document.editorStore.sequenceRenders }
    private var remotionRenders: [RemotionRender] { document.editorStore.remotionRenders }

    @State private var state: EditorWindowState

    init(document: ProjectDocument, state: EditorWindowState? = nil) {
        self.document = document
        _state = State(initialValue: state ?? EditorWindowState())
    }

    /// The last focus this window moved to; see ``TimelineFocus``.
    @State private var appliedFocus: UUID?
    @State private var isFirstFocus = true
    @State private var groupEditor: ProjectGroupEditorTarget?
    @State private var groupName = ""
    @State private var pendingGroupDeletion: ProjectGroup?
    @State private var groupErrorMessage: String?
    @State private var renamingRow: LibraryRow?
    @State private var renameText = ""
    @State private var pendingDeletion: LibraryRow?
    @State private var versionsTarget: LibraryVersionsTarget?
    @State private var exportingRemotion: RemotionProject?
    @State private var captionError: String?

    private var index: LibraryIndex {
        LibraryIndex(recordings: recordings, audioRecordings: audioRecordings, music: music, narrations: narrations, captions: captions, images: images, videos: videos,
                     remotions: remotions, imported: imported, sequences: sequences, storyboards: storyboards,
                     sequenceRenders: sequenceRenders, remotionRenders: remotionRenders)
    }

    /// Generated audio recorded before lengths were stored. Keyed on ids so
    /// the backfill runs once per set of files, not on every re-render.
    private var unmeasuredAudioIDs: [UUID] {
        music.flatMap(\.generatedFiles).filter { $0.durationSeconds <= 0 }.map(\.id)
            + narrations.flatMap(\.generatedFiles).filter { $0.durationSeconds <= 0 }.map(\.id)
    }

    /// Reads and records the length of older audio so the library can show it.
    private func backfillAudioDurations() async {
        let files: [(url: URL, set: (Double) -> Void)] =
            music.flatMap(\.generatedFiles).filter { $0.durationSeconds <= 0 }.map { f in (f.audioURL, { f.durationSeconds = $0 }) }
            + narrations.flatMap(\.generatedFiles).filter { $0.durationSeconds <= 0 }.map { f in (f.audioURL, { f.durationSeconds = $0 }) }
        guard !files.isEmpty else { return }
        var changed = false
        for file in files {
            if Task.isCancelled { break }
            let seconds = await AudioProbe.durationSeconds(of: file.url)
            guard seconds > 0 else { continue }
            file.set(seconds)
            changed = true
        }
        if changed { try? modelContext.save() }
    }

    private var currentSequence: SequenceProject? {
        if let id = state.currentSequenceID, let s = index.sequence(id) { return s }
        return sequences.first
    }

    private var remotionWatchKey: [String] {
        remotions.map {
            "\($0.id):\($0.durationSeconds):\($0.compositionFps):\($0.compositionWidth):\($0.compositionHeight):\($0.compositionSource.isEmpty):\($0.activeLanguage):\($0.translations.count)"
        }
    }

    private var narrationWatchKey: [String] {
        narrations.map { "\($0.id):\($0.activeLanguage):\($0.generatedFiles.count)" }
    }

    private var editorContent: some View {
        GeometryReader { geometry in
            VSplitView {
                HSplitView {
                    LibraryPanel(index: index, groups: groups, state: state, document: document,
                                 onCreate: create, onMove: move, onImport: chooseFilesToImport, onCreateGroup: beginCreatingGroup,
                                 onRenameGroup: beginRenamingGroup, onDeleteGroup: { pendingGroupDeletion = $0 },
                                 onRename: beginRenaming, onDelete: { pendingDeletion = $0 },
                                 onExport: { exportingRemotion = index.remotion($0.id.id) },
                                 onShowVersions: { versionsTarget = LibraryVersionsTarget(item: $0.id, versionID: $1) },
                                 onCreateCaptions: createCaptions,
                                 onGenerateCaptions: generateCaptions)
                        .frame(minWidth: 240, idealWidth: geometry.size.width / 3, maxWidth: .infinity, maxHeight: .infinity)
                        .background(.regularMaterial)
                    ViewerPanel(index: index, state: state, document: document, sequence: currentSequence)
                        .frame(minWidth: 320, idealWidth: max(320, geometry.size.width * 2 / 3 - 320), maxWidth: .infinity, maxHeight: .infinity)
                        .background(PersistedPanelSplit(document: document, panel: .editorColumns))
                    InspectorPanel(index: index, state: state, document: document, sequence: currentSequence, onRender: beginRender)
                        .frame(minWidth: 300, idealWidth: 320, maxWidth: 460, maxHeight: .infinity)
                        .background(Color(nsColor: .controlBackgroundColor))
                }
                .frame(minHeight: 300, idealHeight: geometry.size.height * 0.68, maxHeight: .infinity)
                TimelinePanel(state: state, document: document, sequence: currentSequence,
                              previewRevision: index.rows().map { "\($0.id.id):\($0.updatedAt.timeIntervalSinceReferenceDate)" }.joined(separator: ":"),
                              onCreateSequence: { create(.sequence, nil) })
                    .frame(minHeight: 190, idealHeight: geometry.size.height * 0.32, maxHeight: .infinity)
                    .background(PersistedPanelSplit(document: document, panel: .editorRows))
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
        }
        .frame(minWidth: 920, minHeight: 560)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var observedEditorContent: some View {
        editorContent
            .toolbar { toolbar }
            .modifier(StoryboardLibraryHost(document: document, state: state))
            .focusedSceneValue(\.importMedia, chooseFilesToImport)
            .publishesAgentTarget(agentTarget)
            .onChange(of: currentSequence?.id, initial: true) { _, _ in
                state.currentSequenceID = currentSequence?.id
                reloadPlayer()
            }
            .onChange(of: currentSequence?.timelineData) { _, _ in
                let stale = state.selectedClipIDs.filter { currentSequence?.timeline.clip(id: $0) == nil }
                if !stale.isEmpty { state.selectedClipIDs.subtract(stale) }
                if let id = state.selectedTransitionID, currentSequence?.timeline.transitions.contains(where: { $0.id == id }) != true {
                    state.modifierSelection = nil
                }
                reloadPlayer()
            }
            .onChange(of: currentSequence?.activeLanguage) { _, _ in
                reloadPlayer()
            }
            .onChange(of: remotions.map(\.id)) { _, ids in
                // The opened composition's project was deleted.
                if let id = state.composition?.projectID, !ids.contains(id) { state.closeComposition() }
            }
            .onChange(of: remotionWatchKey) { _, _ in
                if currentSequence?.timeline.renderedClips.contains(where: { $0.source.kind == .remotion }) == true { reloadPlayer() }
            }
            .onChange(of: narrationWatchKey) { _, _ in
                if currentSequence?.timeline.renderedClips.contains(where: { DocumentMediaResolver.parse($0.source.id)?.0 == .narration }) == true { reloadPlayer() }
            }
            .task(id: document.pendingTimelineFocus) {
                defer { isFirstFocus = false }
                await followTimelineFocus()
            }
            .onDisappear { state.player.unload() }
            .task(id: unmeasuredAudioIDs) { await backfillAudioDurations() }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
                state.endFootageSkim()
            }
            .onReceive(NotificationCenter.default.publisher(for: .remotionPreviewChanged)) { notification in
                guard let directory = notification.userInfo?["directory"] as? URL,
                      directory.path.hasPrefix(document.storage.packageURL.path + "/"),
                      currentSequence?.timeline.renderedClips.contains(where: { $0.source.kind == .remotion }) == true else { return }
                reloadPlayer()
            }
    }

    private var editorWithBlender: some View {
        observedEditorContent
            .modifier(BlenderEditingHost(state: state, editing: state.blenderEditing, sequence: currentSequence, assets: imported))
            .modifier(BlenderHost(workspace: document.blender, editing: state.blenderEditing, assets: imported.filter(\.is3DFilm)))
            .onChange(of: document.blender.revision) { reloadPlayer() }
            .onChange(of: currentSequence.flatMap { document.session?.previewRevision(for: $0.id) }) { reloadPlayer() }
    }

    private var editorWithMediaSheets: some View {
        editorWithBlender
            .modifier(EditorTranslationHost(state: state, document: document))
            .sheet(isPresented: $state.showImportSheet) {
                MediaImportSheet(urls: state.pendingImportURLs, groupID: nil, onLinked: { state.select($0.libraryItemID) }) {
                    state.showImportSheet = false
                    state.pendingImportURLs = []
                }
            }
            .sheet(item: $state.exportRequest) { request in
                ExportFlowSheet(request: request, document: document, index: index) { sequence, language, options, captions, destination, snapshot in
                    state.exportRequest = nil
                    startRender(sequence: sequence, language: language, options: options, captions: captions, destination: destination, snapshot: snapshot)
                } onClose: {
                    state.exportRequest = nil
                }
            }
            .sheet(isPresented: Binding(get: { state.renderProgress != nil }, set: { if !$0 { state.renderProgress = nil } })) {
                SequenceRenderProgressSheet(
                    sequenceName: state.renderingName,
                    progress: state.renderProgress ?? .finalizing
                ) {
                    state.renderTask?.cancel()
                }
            }
            .alert("Render failed", isPresented: $state.showRenderError) {
                Button("OK") {}
            } message: {
                Text(state.renderError ?? "An unknown error occurred.")
            }
    }

    var body: some View {
        editorWithMediaSheets
            .sheet(item: $versionsTarget) { target in
                LibraryVersionsSheet(index: index, target: target) { versionsTarget = nil }
            }
            .alert("Couldn’t create captions", isPresented: Binding(get: { captionError != nil }, set: { if !$0 { captionError = nil } })) {
                Button("OK") { captionError = nil }
            } message: {
                Text(captionError ?? "")
            }
            .remotionExportToDisk(project: $exportingRemotion)
            .sheet(item: $renamingRow) { row in
                RenameSheet(name: $renameText) {
                    rename(row, to: renameText)
                    renamingRow = nil
                } onCancel: {
                    renamingRow = nil
                }
            }
            .confirmationDialog(
                "Delete this item?",
                isPresented: Binding(get: { pendingDeletion != nil }, set: { if !$0 { pendingDeletion = nil } }),
                titleVisibility: .visible,
                presenting: pendingDeletion
            ) { row in
                Button("Delete", role: .destructive) {
                    delete(row)
                    pendingDeletion = nil
                }
                Button("Cancel", role: .cancel) { pendingDeletion = nil }
            } message: { row in
                Text(ProjectLifecycleService.deletionMessage(for: row.id.kind, name: row.name))
            }
            .projectGroupDialogs(editor: $groupEditor, name: $groupName, pendingDeletion: $pendingGroupDeletion, errorMessage: $groupErrorMessage)
            .onDrop(of: [.fileURL], isTargeted: nil) { providers in
                importDropped(providers)
            }
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .navigation) {
            Menu {
                ForEach(FootageKind.creatable.filter { $0 != .screenRecording && $0 != .audioRecording }) { kind in
                    Button { FilmFeatureTip.newFootage.didPerform(); create(kind, nil) } label: { Label(kind.displayName, systemImage: kind.systemImage) }
                    if kind == .sequence {
                        Button("New Storyboard…", systemImage: "rectangle.split.3x1") { state.boardSheet = BoardSheet() }
                    }
                }
                Button("3D", systemImage: "cube") {
                    FilmFeatureTip.newFootage.didPerform()
                    state.blenderEditing.newScene(groupID: nil)
                }
                .accessibilityIdentifier("blender.new")
                Divider()
                Button {
                    FilmFeatureTip.newFootage.didPerform()
                    createRecording(initialKind: .display)
                } label: {
                    Label("Screen Recording…", systemImage: "record.circle")
                }
                Button {
                    FilmFeatureTip.newFootage.didPerform()
                    createRecording(initialKind: .webcam)
                } label: {
                    Label("Webcam Recording…", systemImage: "web.camera")
                }
                Button {
                    FilmFeatureTip.newFootage.didPerform()
                    createAudioRecording(groupID: nil)
                } label: {
                    Label("Audio Recording…", systemImage: "mic.circle")
                }
                .accessibilityIdentifier("audioRecording.new")
                Divider()
                Button { beginCreatingGroup() } label: { Label("New Folder…", systemImage: "folder.badge.plus") }
            } label: {
                Label("New", systemImage: "plus")
            }
            .filmTip(.newFootage)
            Button {
                FilmFeatureTip.importMedia.didPerform()
                chooseFilesToImport()
            } label: {
                Label("Import…", systemImage: "square.and.arrow.down")
            }
            .filmTip(.importMedia)
            .help("Import video, audio or images from disk")
            AccountControl(placement: .toolbar)
        }
        ToolbarSpacer(.flexible, placement: .automatic)
        ToolbarItemGroup(placement: .automatic) {
            if let link = document.storyboardLink {
                Button("Return to Storyboard", systemImage: "arrow.uturn.backward") {
                    openWindow(id: StoryboardWindowKey.window, value: link.key)
                    document.storyboardLink = nil
                }
            }
            RenderQueueToolbarButton()
            // The 3D timeline has its own Render action for the scene being edited.
            if state.blenderEditing.session == nil {
                Menu {
                    Button("Export to Disk…", systemImage: "square.and.arrow.down") { beginExport(.disk) }
                    Button("Publish to Social…", systemImage: "paperplane") { beginExport(.social) }
                } label: {
                    if state.renderProgress != nil {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("Export", systemImage: "square.and.arrow.up")
                    }
                }
                .disabled(state.renderProgress != nil)
                .help("Export a sequence or publish it")
                .accessibilityIdentifier("editor.export")
                .filmTip(.sequenceRender, when: currentSequence != nil && currentSequence?.timeline.isEmpty == false && state.renderProgress == nil)
            }
            Button {
                openWindow(id: MarketplaceWindowID.value)
            } label: {
                Label("Marketplace", systemImage: "storefront")
            }
            .help("Browse footage, sounds, fonts and effects to install")
            .popoverTip(FilmWorkflowTips.MarketplaceTip(), arrowEdge: .top)
        }
        ToolbarItem(placement: .primaryAction) {
            Button {
                openWindow(id: AgentWindowID.value)
            } label: {
                Label("Agent", systemImage: "sparkles")
                    .overlay(alignment: .topTrailing) {
                        if agentController.runningCount > 0 {
                            Circle().fill(Color.accentColor).frame(width: 6, height: 6).offset(x: 3, y: -2)
                        }
                    }
            }
            .help(agentController.runningCount > 0 ? "Open the agent (running)" : "Open the agent")
            .popoverTip(FilmWorkflowTips.AgentButtonTip(), arrowEdge: .top)
        }
    }

    private var agentTarget: AgentTarget {
        if let session = state.blenderEditing.session {
            guard session.asset.isBlender else { return .none }
            return AgentTarget(kind: .blender, projectUUID: session.asset.id)
        }
        if let selection = state.selection, selection.kind == .imported, index.imported(selection.id)?.isBlender == true {
            return AgentTarget(kind: .blender, projectUUID: selection.id)
        }
        guard let selection = state.selection, let kind = selection.kind.agentKind else { return .none }
        return AgentTarget(kind: kind, projectUUID: selection.id)
    }

    // MARK: - Library actions

    private func create(_ kind: FootageKind, _ groupID: UUID?) {
        if kind == .screenRecording {
            createRecording(initialKind: .display, groupID: groupID)
            return
        }
        if kind == .audioRecording {
            createAudioRecording(groupID: groupID)
            return
        }
        if let item = ProjectLifecycleService.create(kind: kind, groupID: groupID, context: modelContext) {
            try? modelContext.save()
            state.select(item, updateViewer: kind == .sequence)
        }
    }

    private func createAudioRecording(groupID: UUID? = nil) {
        let project = AudioRecordingProject(name: String(localized: "Audio Recording"))
        project.groupID = groupID
        modelContext.insert(project)
        try? modelContext.save()
        state.select(LibraryItemID(kind: .audioRecording, id: project.id), updateViewer: false)
        AudioRecordingWindowController.shared.open(project: project, document: document)
    }

    private func createRecording(initialKind: RecordingSourceKind, groupID: UUID? = nil) {
        let project = ScreenRecordingProject(
            name: initialKind == .webcam ? String(localized: "Webcam Recording") : String(localized: "Screen Recording")
        )
        project.groupID = groupID
        var settings = project.settings
        settings.sourceKind = initialKind
        if initialKind == .webcam {
            settings.mode = .content
        }
        project.settings = settings
        modelContext.insert(project)
        try? modelContext.save()
        state.select(LibraryItemID(kind: .screenRecording, id: project.id), updateViewer: false)
        if !RecordingSession.shared.isActive {
            RecordingSetup.shared.open(project: project, document: document, initialKind: initialKind)
        }
    }

    private func move(_ item: LibraryItemID, to groupID: UUID?) {
        do {
            switch item.kind {
            case .music: if let p = index.music(item.id) { try ProjectGroupService.move(p, to: groupID, context: modelContext) }
            case .narration: if let p = index.narration(item.id) { try ProjectGroupService.move(p, to: groupID, context: modelContext) }
            case .caption: if let p = index.caption(item.id) { try ProjectGroupService.move(p, to: groupID, context: modelContext) }
            case .image: if let p = index.image(item.id) { try ProjectGroupService.move(p, to: groupID, context: modelContext) }
            case .screenRecording: if let p = index.recording(item.id) { try ProjectGroupService.move(p, to: groupID, context: modelContext) }
            case .audioRecording: if let p = index.audioRecording(item.id) { try ProjectGroupService.move(p, to: groupID, context: modelContext) }
            case .video: if let p = index.video(item.id) { try ProjectGroupService.move(p, to: groupID, context: modelContext) }
            case .remotion: if let p = index.remotion(item.id) { try ProjectGroupService.move(p, to: groupID, context: modelContext) }
            case .storyboard: if let p = index.storyboard(item.id) { try ProjectGroupService.move(p, to: groupID, context: modelContext) }
            case .sequence: if let p = index.sequence(item.id) { try ProjectGroupService.move(p, to: groupID, context: modelContext) }
            case .imported: if let p = index.imported(item.id) { try ProjectGroupService.move(p, to: groupID, context: modelContext) }
            }
        } catch {
            groupErrorMessage = error.localizedDescription
        }
    }

    private func beginCreatingGroup() {
        groupName = ""
        groupEditor = .create
    }

    private func beginRenamingGroup(_ group: ProjectGroup) {
        groupName = group.name
        groupEditor = .rename(group)
    }

    private func beginRenaming(_ row: LibraryRow) {
        if row.id.kind == .storyboard, let project = index.storyboard(row.id.id) {
            state.boardSheet = BoardSheet(project: project)
            return
        }
        renameText = row.name
        renamingRow = row
    }

    private func rename(_ row: LibraryRow, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let id = row.id.id
        switch row.id.kind {
        case .music: index.music(id).map { $0.name = trimmed; $0.updatedAt = Date() }
        case .narration: index.narration(id).map { $0.name = trimmed; $0.updatedAt = Date() }
        case .caption: index.caption(id).map { $0.name = trimmed; $0.updatedAt = Date() }
        case .image: index.image(id).map { $0.name = trimmed; $0.updatedAt = Date() }
        case .screenRecording: index.recording(id).map { $0.name = trimmed; $0.updatedAt = Date() }
        case .audioRecording: index.audioRecording(id).map { $0.name = trimmed; $0.updatedAt = Date() }
        case .video: index.video(id).map { $0.name = trimmed; $0.updatedAt = Date() }
        case .remotion: index.remotion(id).map { $0.name = trimmed; $0.updatedAt = Date() }
        case .storyboard: index.storyboard(id).map { $0.name = trimmed; $0.updatedAt = Date() }
        case .sequence: index.sequence(id).map { $0.name = trimmed; $0.updatedAt = Date() }
        case .imported: index.imported(id).map { $0.name = trimmed; $0.updatedAt = Date() }
        }
    }

    /// Captions for the narration take the library is showing: the caption
    /// project is created and laid over the narration on the timeline, but
    /// nothing is transcribed — the user starts that from the inspector, which
    /// the new clip's selection opens onto.
    private func createCaptions(_ row: LibraryRow) {
        guard let narrative = index.narration(row.id.id) else { return }
        let current = state.currentVersion(for: row.id)
        let file = current.flatMap { id in narrative.generatedFiles.first { $0.id == id } }
            ?? narrative.generatedFiles.max { $0.createdAt < $1.createdAt }
        guard let file else {
            captionError = NarrativeCaptionClip.Failure.noAudio.errorDescription
            return
        }
        Task {
            do {
                let result = try await NarrativeCaptionClip.create(
                    for: file, narrative: narrative, sequence: currentSequence,
                    playhead: state.playhead, context: modelContext, undoManager: undoManager
                )
                if let clipID = result.clipID {
                    state.selectedClipID = clipID
                } else {
                    state.select(LibraryItemID(kind: .caption, id: result.project.projectUUID))
                }
            } catch {
                captionError = error.localizedDescription
            }
        }
    }

    /// Captions for one of the film's own recordings — a music take or an
    /// imported audio file. Like the narration action, the project is created
    /// and laid over the audio on the timeline but nothing is transcribed:
    /// starting that stays the user's call in the inspector, which the new
    /// clip's selection opens onto.
    private func generateCaptions(forAudio sourceID: String) {
        Task {
            do {
                let project = try await CaptionAudioSource.prepareProject(for: sourceID, context: modelContext)
                let seconds = Double(project.audioDurationMs) / 1000
                guard let sequence = currentSequence else {
                    state.select(LibraryItemID(kind: .caption, id: project.projectUUID))
                    return
                }
                var timeline = sequence.timeline
                // Captions already on the timeline are shown rather than laid
                // down again, so repeating the action leaves no empty undo step.
                if let existing = NarrativeCaptionClip.clip(playing: project.dragItem.source.id, in: timeline) {
                    state.selectedClipID = existing.id
                    return
                }
                guard let placement = NarrativeCaptionClip.placement(
                    playing: sourceID, in: timeline, audioDuration: seconds, fallbackStart: state.playhead
                ) else {
                    state.select(LibraryItemID(kind: .caption, id: project.projectUUID))
                    return
                }
                let clipID = try NarrativeCaptionClip.insert(
                    source: project.dragItem.source,
                    style: project.captionStyle,
                    placement: placement,
                    sourceDuration: seconds > 0 ? seconds : nil,
                    into: &timeline
                )
                sequence.editTimeline(timeline, undoManager: undoManager, actionName: String(localized: "Add Captions"))
                state.selectedClipID = clipID
            } catch {
                captionError = error.localizedDescription
            }
        }
    }

    private func delete(_ row: LibraryRow) {
        do {
            if let conflict = try StoryboardMediaResolver.deletionConflict(row.id, in: modelContext) {
                groupErrorMessage = conflict
                return
            }
        } catch { groupErrorMessage = error.localizedDescription; return }
        if row.id.kind == .sequence, let sequence = index.sequence(row.id.id) {
            sequence.discardTimelineUndo()
        }
        if state.selection == row.id { state.select(nil, updateViewer: false) }
        if state.viewerSelection == row.id { state.viewerSelection = nil }
        if row.id.kind == .sequence, state.currentSequenceID == row.id.id {
            state.currentSequenceID = nil
            state.player.unload()
        }
        if document.blender.job?.asset.id == row.id.id { document.blender.cancel() }
        ProjectLifecycleService.delete(row.id, context: modelContext)
    }

    // MARK: - Import

    private func chooseFilesToImport() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.movie, .audio, .image, .blenderProject]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.title = "Import Media"
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        state.pendingImportURLs = panel.urls
        state.showImportSheet = true
    }

    private func importDropped(_ providers: [NSItemProvider]) -> Bool {
        let fileProviders = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        guard !fileProviders.isEmpty else { return false }
        Task {
            var urls: [URL] = []
            for provider in fileProviders {
                if let url = try? await provider.loadFileURL() { urls.append(url) }
            }
            guard !urls.isEmpty else { return }
            state.pendingImportURLs = urls
            state.showImportSheet = true
        }
        return true
    }

    // MARK: - Player and render

    /// Follows the agent: when a tool changes a clip, show that clip.
    ///
    /// Without this the timeline rearranges itself while the playhead sits
    /// wherever the user left it, and a long build looks like nothing is
    /// happening. Playback the user started is left alone.
    private func followTimelineFocus() async {
        guard let focus = document.pendingTimelineFocus else { return }
        // Whatever was pending when this window opened belongs to work that
        // finished elsewhere; following it would yank the playhead the moment
        // the editor appears.
        guard appliedFocus != nil || !isFirstFocus else {
            appliedFocus = focus.token
            return
        }
        guard appliedFocus != focus.token else { return }
        // Watching takes precedence over following: seeking pauses the player
        // and moves the viewer, so a user who pressed play would have the film
        // stop under them every time the agent touched a clip.
        guard !state.player.isPlaying else {
            appliedFocus = focus.token
            return
        }
        if state.currentSequenceID != focus.sequenceID {
            guard index.sequence(focus.sequenceID) != nil else { return }
            state.currentSequenceID = focus.sequenceID
        }
        guard await TimelineFocusFollower.waitUntilLoaded(state.player) else { return }
        guard document.pendingTimelineFocus == focus else { return }
        appliedFocus = focus.token
        state.selectedClipIDs = focus.clipID.map { [$0] } ?? []
        state.playhead = focus.time
    }

    private func reloadPlayer() {
        guard let sequence = currentSequence else {
            state.player.unload()
            return
        }
        // MotionSwift draws every picture (MotionSequenceStage); the transport is the clock
        // and plays file audio, which it mixes sample-accurately.
        if document.session != nil {
            let resolver = FilmPreviewAudioResolver(sequenceID: sequence.id, timeline: sequence.timeline,
                                                    language: sequence.activeLanguage, document: document)
            state.player.load(sequence.timeline, resolver: resolver, audioOnly: true)
            return
        }
        let resolver = DocumentMediaResolver(document: document, width: sequence.width, height: sequence.height, fps: sequence.fps,
                                             language: sequence.activeLanguage)
        state.player.load(sequence.timeline, resolver: resolver, audioOnly: true)
    }

    private func beginRender() {
        guard let id = currentSequence?.id else { return }
        state.exportRequest = ExportRequest(goal: .disk, sequenceID: id, skipsSequencePicker: true)
    }

    /// The sequence picked in the library comes first, then the one on the timeline.
    private func beginExport(_ goal: ExportRequest.Goal) {
        FilmFeatureTip.sequenceRender.didPerform()
        let picked = state.selection.flatMap { $0.kind == .sequence ? $0.id : nil }
        state.exportRequest = ExportRequest(goal: goal, sequenceID: picked ?? currentSequence?.id)
    }

    private func startRender(sequence: SequenceProject, language: String, options: TimelineExporter.Options, captions: CaptionRenderRequest,
                             destination: SequenceRenderDestination, snapshot: BlenderExportSnapshot) {
        state.renderError = nil
        state.renderingName = sequence.name
        state.renderProgress = .exporting(0)
        state.renderTask = Task { @MainActor in
            defer {
                state.renderProgress = nil
                state.renderTask = nil
            }
            do {
                let output = try await SequenceRenderService.render(sequence: sequence, language: language, document: document, options: options,
                                                                    captions: captions, destination: destination, blenderSnapshot: snapshot) { p in
                    state.renderProgress = p
                }
                switch output {
                case .version:
                    reloadPlayer()
                case .file(let url, let captionFiles):
                    NSWorkspace.shared.activateFileViewerSelecting([url] + captionFiles)
                }
            } catch is CancellationError {
                // User cancelled.
            } catch TimelineExportError.cancelled {
                // Same, surfaced by the exporter.
            } catch {
                state.renderError = error.localizedDescription
                state.showRenderError = true
            }
        }
    }
}

extension NSItemProvider {
    func loadFileURL() async throws -> URL? {
        try await withCheckedThrowingContinuation { continuation in
            loadItem(forTypeIdentifier: UTType.fileURL.identifier) { item, error in
                if let error { continuation.resume(throwing: error); return }
                if let data = item as? Data, let url = URL(dataRepresentation: data, relativeTo: nil) {
                    continuation.resume(returning: url)
                } else if let url = item as? URL {
                    continuation.resume(returning: url)
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }
}

/// Quiet content surfaces keep glass reserved for navigation and actions.
/// A panel's title bar. Controls that switch what the panel shows, such as
/// the inspector's tab row, go in `accessory` so they sit beside the title
/// instead of taking a row of their own.
struct StudioPanelHeader<Accessory: View>: View {
    let title: LocalizedStringKey
    let symbol: String
    @ViewBuilder let accessory: Accessory

    init(title: LocalizedStringKey, symbol: String) where Accessory == EmptyView {
        self.title = title
        self.symbol = symbol
        self.accessory = EmptyView()
    }

    init(title: LocalizedStringKey, symbol: String, @ViewBuilder accessory: () -> Accessory) {
        self.title = title
        self.symbol = symbol
        self.accessory = accessory()
    }

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: symbol).foregroundStyle(.secondary)
            Text(title).fontWeight(.semibold)
            Spacer()
            accessory.controlSize(.small)
        }
        .font(.system(size: 12))
        .padding(.horizontal, 14)
        .frame(height: 24)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
    }
}

struct StudioEmptyState: View {
    let title: LocalizedStringKey
    let symbol: String
    let message: LocalizedStringKey

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
            Text(title).font(.system(size: 14, weight: .semibold))
            Text(message)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct ImportMediaFocusKey: FocusedValueKey {
    typealias Value = () -> Void
}

extension FocusedValues {
    var importMedia: (() -> Void)? {
        get { self[ImportMediaFocusKey.self] }
        set { self[ImportMediaFocusKey.self] = newValue }
    }
}

struct MediaImportCommands: Commands {
    @FocusedValue(\.importMedia) private var importMedia

    var body: some Commands {
        CommandGroup(after: .newItem) {
            Button("Import Media…") { importMedia?() }
                .keyboardShortcut("i", modifiers: .command)
                .disabled(importMedia == nil)
        }
    }
}
