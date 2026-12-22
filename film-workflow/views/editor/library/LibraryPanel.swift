import AppKit
import SwiftData
import SwiftUI
import VideoEditorCore

/// Left column: folders of footage cards on top, the selected project's
/// footage underneath.
struct LibraryPanel: View {
    @Environment(\.modelContext) private var libraryContext
    let index: LibraryIndex
    let groups: [ProjectGroup]
    @Bindable var state: EditorWindowState
    let document: ProjectDocument
    let onCreate: (FootageKind, UUID?) -> Void
    let onMove: (LibraryItemID, UUID?) -> Void
    let onImport: () -> Void
    let onCreateGroup: () -> Void
    let onRenameGroup: (ProjectGroup) -> Void
    let onDeleteGroup: (ProjectGroup) -> Void
    let onRename: (LibraryRow) -> Void
    let onDelete: (LibraryRow) -> Void
    let onExport: (LibraryRow) -> Void
    let onShowVersions: (LibraryRow, UUID?) -> Void
    /// Creates the captions for a narration row and puts them on the timeline.
    var onCreateCaptions: (LibraryRow) -> Void = { _ in }
    /// Same, for one of the film's recordings, named by its source id.
    var onGenerateCaptions: (String) -> Void = { _ in }
    /// Backs the Marketplace tab. Nil hides the tab.
    var marketplace: MarketplaceStore? = .shared

    @Environment(\.openWindow) private var openWindow
    @Environment(\.undoManager) private var undoManager
    @State private var tab: LibraryTab = .library
    @State private var filter: FootageKind?
    @State private var searchText = ""
    @State private var marketplaceError: String?
    @State private var storyboardError: String?
    @State private var takeRemovalError: String?
    @State private var denoiseTarget: AudioRecordingTake?
    @FocusState private var filterFocused: Bool
    /// Set once the user toggles the pane; until then the document's saved state applies.
    @State private var footageToggled: Bool?
    /// Gates the authoring actions in both panes: the grid's template action
    /// and the footage browser's. The editor window never opens the
    /// marketplace on its own, so without this they stay hidden from authors.
    @State private var authoring = MarketplaceAuthoringService.shared
    @State private var translationCoordinator = TranslationCoordinator.shared

    private var footageVisible: Bool { footageToggled ?? document.panelLayout.footageBrowserVisible ?? true }

    private var rows: [LibraryRow] {
        index.rows().compactMap { row in
            guard (filter == nil || row.id.kind == filter),
                  (searchText.isEmpty || row.name.localizedCaseInsensitiveContains(searchText)) else {
                return nil
            }
            var row = row
            if row.supportsTranslation {
                row.pendingLanguages = translationCoordinator.pendingLanguages(for: row.id, in: document.id)
            }
            return row
        }
    }

    private var marketplaceRows: [LibraryMarketplaceRow] {
        guard let marketplace else { return [] }
        return LibraryMarketplaceRow.rows(from: marketplace.libraryItems, directory: marketplace.directory(for:), search: searchText)
    }

    var body: some View {
        LibraryFootageSplit(document: document, footageVisible: footageVisible) {
            VStack(spacing: 0) {
                StudioPanelHeader(title: "Library", symbol: "sidebar.left") {
                    if marketplace != nil {
                        Picker("Show", selection: $tab) {
                            ForEach(LibraryTab.allCases) { tab in
                                Text(tab.title).tag(tab)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .fixedSize()
                        .accessibilityIdentifier("library.tab")
                        .filmTip(.libraryMarketplace, when: tab == .library)
                        .onChange(of: tab) { FilmFeatureTip.libraryMarketplace.didPerform() }
                    }
                }
                .simultaneousGesture(TapGesture().onEnded { dismissTextFieldFocus() })
                HStack(spacing: 6) {
                    TextField("Filter", text: $searchText)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                        .focused($filterFocused)
                        .onExitCommand { filterFocused = false }
                        .filmTip(.libraryFilter, when: tab == .library && !filterFocused && searchText.isEmpty)
                        .onChange(of: searchText) { FilmFeatureTip.libraryFilter.didPerform() }
                    // Marketplace items are sectioned by kind already.
                    if tab == .library {
                        Picker("Kind", selection: $filter) {
                            Text("All").tag(FootageKind?.none)
                            ForEach(FootageKind.allCases) { kind in
                                Label(kind.displayName, systemImage: kind.systemImage).tag(FootageKind?.some(kind))
                            }
                        }
                        .labelsHidden()
                        .controlSize(.small)
                        .frame(width: 100)
                    }
                }
                .padding(8)
                Group {
                    switch tab {
                    case .library: libraryGrid
                    case .marketplace:
                        LibraryMarketplaceGrid(rows: marketplaceRows, groups: groups, taxonomy: marketplace?.taxonomy ?? .builtIn,
                                               onAdd: addMarketplaceItem,
                                               onReveal: { marketplace?.revealInFinder($0.id) },
                                               onOpenMarketplace: { openWindow(id: MarketplaceWindowID.value) },
                                               selectedID: state.marketplaceSelection?.rowID,
                                               onDeselect: state.clearMarketplacePreview,
                                               player: state.footagePlayer,
                                               onSkim: { row, fraction in
                                                   if let fraction, let preview = row.preview {
                                                       state.skimMarketplace(preview, fraction: fraction)
                                                   } else {
                                                       state.endMarketplaceSkim()
                                                   }
                                               },
                                               onSeek: { row, fraction in
                                                   if let preview = row.preview { state.selectMarketplace(preview, fraction: fraction) }
                                               })
                            .task { await marketplace?.loadTaxonomy() }
                    }
                }
                // Clicking away from the filter gives up the caret, the way it
                // does for a field elsewhere on macOS. Simultaneous so the
                // grid's own selection and drag gestures still see the click.
                .simultaneousGesture(TapGesture().onEnded { dismissTextFieldFocus() })
                // An installed item previews only while its tab is on screen;
                // leaving hands the viewer back to this film.
                .onChange(of: tab) { _, _ in state.clearMarketplacePreview() }
            }
            .frame(maxWidth: .infinity, minHeight: 180, maxHeight: .infinity)
        } footage: {
            footageBrowser
                .simultaneousGesture(TapGesture().onEnded { dismissTextFieldFocus() })
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task { _ = await authoring.refreshAccess() }
        .task(id: rows.map(\.id)) { await warmDurations() }
        // A new window's initial focus goes to its first text field, which puts
        // the caret in this filter before anyone asked for it. Handing it back
        // leaves the panel unfocused without disabling the field — a click into
        // it still focuses normally.
        //
        // Watched for a moment rather than checked once: that focus is assigned
        // as the window becomes key, which can land either side of this view's
        // appearance. The window is short enough that it can't catch a real
        // click, and it closes as soon as focus has been handed back.
        .task {
            for _ in 0..<5 {
                if filterFocused {
                    filterFocused = false
                    return
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
        .contextMenu {
            Button(action: onImport) {
                Label("Import Media…", systemImage: "square.and.arrow.down")
            }
            Button { openWindow(id: MarketplaceWindowID.value) } label: {
                Label("From Marketplace…", systemImage: "storefront")
            }
        }
        .alert("Couldn’t Add to Film", isPresented: Binding(get: { marketplaceError != nil }, set: { if !$0 { marketplaceError = nil } })) {
            Button("OK") { marketplaceError = nil }
        } message: {
            Text(marketplaceError ?? "")
        }
        .alert("Couldn’t Remove Take", isPresented: Binding(get: { takeRemovalError != nil }, set: { if !$0 { takeRemovalError = nil } })) {
            Button("OK") { takeRemovalError = nil }
        } message: { Text(takeRemovalError ?? "") }
        .boardError($storyboardError)
        .sheet(item: $denoiseTarget) { take in
            AudioDenoiseSheet(take: take, document: document) {
                denoiseTarget = nil
            }
        }
    }

    /// Hands back the caret when the user clicks in the library.
    ///
    /// Clearing `filterFocused` only covers this panel's own field, and the
    /// field the user was typing in is often somewhere else — an inspector, an
    /// inline rename — so the window's first responder goes too. Only when it
    /// is text being edited: anything else there (the timeline, a list) is
    /// holding key handling the click should leave alone.
    private func dismissTextFieldFocus() {
        filterFocused = false
        let window = NSApp.keyWindow
        // Anything editing text is an input client — the field editor a
        // TextField types into, and SwiftUI's own text views, whose classes
        // are not public.
        guard let responder = window?.firstResponder, responder is any NSTextInputClient else { return }
        window?.makeFirstResponder(nil)
    }

    private var libraryGrid: some View {
        // Each card asks for its current footage many times per render (the
        // card, its drag payload, and several context-menu entries), and
        // `index.footage(for:)` builds a cell for every version each time.
        // Resolve it once per row up front — the flow layout renders every row
        // anyway — and answer the closures from that.
        let rows = rows
        let resolved = Dictionary(
            rows.map { ($0.id, resolveCurrent(for: $0.id)) },
            uniquingKeysWith: { first, _ in first }
        )
        return LibraryGrid(
            rows: rows,
            groups: groups,
            selection: Binding(get: { state.selection }, set: { state.select($0) }),
            onMove: onMove,
            onCreate: onCreate,
            onImport: onImport,
            onCreateGroup: onCreateGroup,
            onRenameGroup: onRenameGroup,
            onDeleteGroup: onDeleteGroup,
            onRename: onRename,
            onDelete: onDelete,
            onExport: onExport,
            onShowVersions: onShowVersions,
            onDuplicateStoryboard: duplicateStoryboard,
            onNewStoryboard: { state.boardSheet = BoardSheet(group: $0) },
            onCreateCaptions: onCreateCaptions,
            onGenerateCaptions: onGenerateCaptions,
            hasCaptions: hasCaptions,
            currentVersion: { resolved[$0]?.version ?? currentVersion(for: $0) },
            onSelectVersion: selectVersion,
            dragPayload: { row in
                dragPayload(for: row, cell: resolved[row.id].map { $0.cell } ?? currentFootage(for: row.id))
            },
            footage: { resolved[$0].map { $0.cell } ?? currentFootage(for: $0) },
            player: state.footagePlayer,
            onSkim: { item, cell, fraction in
                if let fraction { state.skimFootage(item, cell: cell, fraction: fraction) }
                else { state.endFootageSkim() }
            },
            onSeek: { item, cell, fraction in state.seekFootage(item, cell: cell, fraction: fraction) },
            onOpen: { row in openComposition(row.id) },
            onSelectLanguage: selectLanguage,
            onAddLanguage: addLanguage
        )
    }

    private func selectLanguage(_ row: LibraryRow, _ language: String) {
        switch row.id.kind {
        case .remotion:
            guard let project = index.remotion(row.id.id) else { return }
            project.activeLanguage = language
            project.updatedAt = Date()
            try? libraryContext.save()
            NotificationCenter.default.post(name: .remotionPreviewChanged, object: nil,
                                            userInfo: ["directory": project.projectDir.standardizedFileURL])
        case .narration:
            guard let project = index.narration(row.id.id) else { return }
            project.activeLanguage = language
            project.updatedAt = Date()
            try? libraryContext.save()
        case .caption:
            guard let project = index.caption(row.id.id) else { return }
            project.activeLanguage = language
            try? libraryContext.save()
        case .sequence:
            guard let sequence = index.sequence(row.id.id) else { return }
            sequence.setActiveLanguage(language)
            try? libraryContext.save()
        case .imported:
            guard let asset = index.imported(row.id.id), var link = asset.blenderLink else { return }
            link.activeLanguage = language.isEmpty ? nil : language
            try? asset.setBlenderLink(link)
            asset.updatedAt = Date()
            try? libraryContext.save()
        default:
            break
        }
    }

    private func addLanguage(_ row: LibraryRow) {
        guard let target = ProjectTranslationTarget(libraryItem: row.id) else { return }
        state.openTranslationSheet(for: target)
    }

    private func duplicateStoryboard(_ row: LibraryRow) {
        guard let project = index.storyboard(row.id.id) else { return }
        do {
            var data = try project.read()
            data.jobs = []
            data.revision = UUID()
            let copy = try StoryboardProject(name: project.name + " Copy", board: data, group: project.groupID)
            libraryContext.insert(copy)
            do { try libraryContext.save() }
            catch { libraryContext.delete(copy); throw error }
            state.select(copy.libraryItemID)
        } catch { storyboardError = error.localizedDescription }
    }

    /// Drill into the editable source from the library, even before the first render.
    private func openComposition(_ item: LibraryItemID) {
        if item.kind == .storyboard, let project = index.storyboard(item.id) {
            state.select(item)
            openWindow(id: StoryboardWindowKey.window, value: StoryboardWindowKey(document, project))
            return
        }
        if item.kind == .imported, let asset = index.imported(item.id), asset.is3DFilm {
            state.blenderEditing.open(asset, in: state)
            return
        }
        if item.kind == .audioRecording, let project = index.audioRecording(item.id) {
            AudioRecordingWindowController.shared.open(project: project, document: document)
            return
        }
        guard item.kind == .remotion else { return }
        let id = item.id
        guard let project = try? libraryContext.fetch(FetchDescriptor<RemotionProject>(predicate: #Predicate { $0.id == id })).first else { return }
        state.openComposition(project)
    }

    @ViewBuilder
    private var footageBrowser: some View {
    let cells = state.selection.map { index.footage(for: $0) } ?? []
    let selectedRow = state.selection.flatMap { id in index.rows().first { $0.id == id } }
    let langInfo: (source: String, active: String, supported: [String], pending: [String])? = selectedRow.flatMap { row in
        guard row.supportsTranslation else { return nil }
        let pending = translationCoordinator.pendingLanguages(for: row.id, in: document.id)
        return (row.sourceLanguage, row.activeLanguage, row.supportedLanguages, pending)
    }
    FootageBrowserView(
        libraryItem: state.selection,
        title: state.selection.flatMap { index.name(of: $0) } ?? "Footage",
        cells: cells,
        selectedID: state.selection.flatMap { currentVersion(for: $0) } ?? cells.first?.id,
        onSelect: { cell in
            if let item = state.selection { state.setCurrentVersion(cell.id, for: item) }
        },
        onDeselect: { state.select(nil) },
        player: state.footagePlayer,
        onSkim: { cell, fraction in
            if let fraction, let item = state.selection {
                state.skimFootage(item, cell: cell, fraction: fraction)
            } else {
                state.endFootageSkim()
            }
        },
        onSeek: { cell, fraction in
            if let item = state.selection { state.seekFootage(item, cell: cell, fraction: fraction) }
        },
        onEditScene: { if let item = state.selection { openComposition(item) } },
        isExpanded: footageVisible,
        onToggle: toggleFootage,
        isFromMarketplace: state.selection.map(index.isFromMarketplace) ?? false,
        onGenerateCaptions: onGenerateCaptions,
        hasCaptions: hasCaptions,
        onRemoveTake: recordingTakeRemovalAction,
        onDenoiseTake: audioRecordingDenoiseAction,
        onRevertDenoiseTake: audioRecordingRevertDenoiseAction,
        isTakeDenoised: isAudioTakeDenoised,
        languageInfo: langInfo,
        onSelectLanguage: selectedRow.map { row in { code in selectLanguage(row, code) } },
        onAddLanguage: selectedRow.map { row in { addLanguage(row) } }
    )
    }

    /// Whether one of the film's recordings already has a caption project, so
    /// the menus can offer to open it rather than make a second one.
    private func hasCaptions(_ sourceID: String) -> Bool {
        index.captions.contains { $0.lyricsSourceID == sourceID }
    }

    /// Copies an installed marketplace item into this film, switches to the
    /// Library tab and selects the copy, so it is previewed and ready to drag.
    private func addMarketplaceItem(_ row: LibraryMarketplaceRow, groupID: UUID?) {
        guard let marketplace, let manifest = marketplace.manifest(for: row.id) else {
            marketplaceError = MarketplaceError.notInstalled.errorDescription
            return
        }
        Task {
            do {
                let added = try await MarketplaceInstaller.addToFilm(manifest, contentURL: row.mediaURL, document: document, groupID: groupID)
                tab = .library
                state.select(added)
            } catch {
                marketplaceError = error.localizedDescription
            }
        }
    }

    private func toggleFootage() {
        let visible = !footageVisible
        footageToggled = visible
        document.setFootageBrowserVisible(visible)
    }

    /// The version in force for an item: the one chosen here, a caption
    /// project's active transcript, else the newest.
    private func currentVersion(for item: LibraryItemID) -> UUID? {
        if item.kind == .caption { return index.caption(item.id)?.activeVersionID }
        return currentVersion(for: item, in: index.footage(for: item))
    }

    private func currentVersion(for item: LibraryItemID, in cells: [FootageCell]) -> UUID? {
        if item.kind == .caption { return index.caption(item.id)?.activeVersionID }
        if let selected = state.currentVersion(for: item), cells.contains(where: { $0.id == selected }) { return selected }
        return cells.first?.id
    }

    /// The version in force and its cell, from one `footage(for:)` call.
    private func resolveCurrent(for item: LibraryItemID) -> (version: UUID?, cell: FootageCell?) {
        let cells = index.footage(for: item)
        let version = currentVersion(for: item, in: cells)
        return (version, version.flatMap { id in cells.first { $0.id == id } } ?? cells.first)
    }

    private func removeTake(_ cell: FootageCell) {
        if state.selection?.kind == .audioRecording,
           let project = index.audioRecording(state.selection!.id),
           let take = project.takes.first(where: { $0.id == cell.id }) {
            take.isRemovedFromLibrary = true
            project.updatedAt = Date()
            try? document.container.mainContext.save()
            state.endFootageSkim()
            return
        }
        do {
            let context = document.container.mainContext
            let take = try RecordingTimelineService.take(id: cell.id, context: context)
            try RecordingTakeLibrary.remove(take, context: context, undoManager: undoManager)
            state.endFootageSkim()
        } catch { takeRemovalError = error.localizedDescription }
    }

    private var recordingTakeRemovalAction: ((FootageCell) -> Void)? {
        guard state.selection?.kind == .screenRecording || state.selection?.kind == .audioRecording else { return nil }
        return { cell in removeTake(cell) }
    }

    private var audioRecordingDenoiseAction: ((FootageCell) -> Void)? {
        guard let sel = state.selection, sel.kind == .audioRecording, let project = index.audioRecording(sel.id) else { return nil }
        return { cell in
            if let take = project.takes.first(where: { $0.id == cell.id }) {
                denoiseTarget = take
            }
        }
    }

    private var audioRecordingRevertDenoiseAction: ((FootageCell) -> Void)? {
        guard let sel = state.selection, sel.kind == .audioRecording, let project = index.audioRecording(sel.id) else { return nil }
        return { cell in
            if let take = project.takes.first(where: { $0.id == cell.id }) {
                do {
                    try AudioRecordingSession.shared.revertDenoise(for: take, document: document)
                } catch {
                    takeRemovalError = error.localizedDescription
                }
            }
        }
    }

    private func isAudioTakeDenoised(_ cell: FootageCell) -> Bool {
        guard let sel = state.selection, sel.kind == .audioRecording,
              let project = index.audioRecording(sel.id),
              let take = project.takes.first(where: { $0.id == cell.id }) else { return false }
        return take.isDenoiseApplied
    }

    /// Versions that are footage become the preview and drag payload; a
    /// caption transcript is activated on the project; sequence renders, which
    /// the footage strip does not list, open the sheet.
    private func selectVersion(_ row: LibraryRow, _ versionID: UUID) {
        switch row.id.kind {
        case .music, .narration, .image, .video, .remotion, .screenRecording, .audioRecording:
            state.setCurrentVersion(versionID, for: row.id)
        case .caption:
            if let p = index.caption(row.id.id) { _ = CaptionTranscriptionService.activateVersion(versionID, in: p) }
        case .sequence, .imported, .storyboard:
            onShowVersions(row, versionID)
        }
    }

    private func dragPayload(for row: LibraryRow, cell: FootageCell?) -> FootageDragPayload? {
        guard row.id.kind != .sequence else { return nil }
        guard let cell else { return row.dragItem.map { FootageDragPayload(item: $0, thumbnailURL: nil) } }
        guard cell.isTimelineDraggable else { return nil }
        var item = cell.drag
        if item.duration == nil, let url = cell.mediaURL, let cached = MediaDurationCache.cached(url) {
            item.duration = cached
        }
        return FootageDragPayload(item: item, thumbnailURL: cell.thumbnailURL)
    }

    private func currentFootage(for item: LibraryItemID) -> FootageCell? {
        resolveCurrent(for: item).cell
    }

    /// Reads the length of every generated audio take once, so a row dragged
    /// straight from the grid already knows how long it is.
    private func warmDurations() async {
        for row in rows where row.id.kind == .music || row.id.kind == .narration || row.id.kind == .audioRecording {
            for cell in index.footage(for: row.id) where cell.duration == nil {
                guard !Task.isCancelled, let url = cell.mediaURL else { return }
                _ = await MediaDurationCache.duration(of: url)
            }
        }
    }
}

/// What the library panel lists: this film's footage, or what is installed
/// from the marketplace and can be added to it.
enum LibraryTab: String, CaseIterable, Identifiable {
    case library
    case marketplace

    var id: String { rawValue }

    var title: LocalizedStringKey {
        switch self {
        case .library: return "Library"
        case .marketplace: return "Marketplace"
        }
    }
}
