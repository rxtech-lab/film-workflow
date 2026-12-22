import AppKit
import SwiftUI
import VideoEditorCore
import VideoEditorUI

/// The outputs of the selected project as a grid of draggable cells. Clicking
/// a cell shows it in the viewer; dragging one places it on the timeline.
/// Moving the pointer across a cell plays that take in the viewer, the way
/// the timeline previews the frame under the pointer when Skim is on.
struct FootageBrowserView: View {
    let libraryItem: LibraryItemID?
    let title: String
    let cells: [FootageCell]
    let selectedID: UUID?
    let onSelect: (FootageCell) -> Void
    let onDeselect: () -> Void
    /// The cell under the pointer and how far across it the pointer is
    /// (0...1), or nil once the pointer leaves the cell.
    var player: FootagePlayer?
    var onSkim: (FootageCell, Double?) -> Void = { _, _ in }

    var onSeek: (FootageCell, Double) -> Void = { _, _ in }
    var onEditScene: (() -> Void)?
    /// Collapsed, only the header row stays in view; the split above keeps
    /// the pane's height so expanding returns it to where it was.
    var isExpanded = true
    var onToggle: () -> Void = {}
    /// Whether this item came from the marketplace, which is where its takes
    /// stop being something to publish.
    var isFromMarketplace = false
    /// Creates the captions for one take of audio, named by its source id.
    var onGenerateCaptions: (String) -> Void = { _ in }
    /// Whether that take already has captions, which decides whether the item
    /// offers to make them or to open the ones that exist.
    var hasCaptions: (String) -> Bool = { _ in false }
    var onRemoveTake: ((FootageCell) -> Void)?
    var onDenoiseTake: ((FootageCell) -> Void)?
    var onRevertDenoiseTake: ((FootageCell) -> Void)?
    var isTakeDenoised: (FootageCell) -> Bool = { _ in false }
    /// Optional language info & callbacks when the selected library item supports translation.
    var languageInfo: (source: String, active: String, supported: [String], pending: [String])? = nil
    var onSelectLanguage: ((String) -> Void)? = nil
    var onAddLanguage: (() -> Void)? = nil

    /// Authoring is admin-only. `LibraryPanel` refreshes the flag; observing
    /// it here rebuilds the menus once it lands.
    @State private var authoring = MarketplaceAuthoringService.shared
    @State private var seedRequest: MarketplaceSeedRequest?
    @State private var lyricsRequest: MusicLyricsRequest?
    @State private var customAudioExport: AudioExportRequest?
    @State private var quickAudioExport: AudioExportRequest?

    /// The header's fixed height, which is all that remains of a collapsed pane.
    static let headerHeight: CGFloat = 28

    var body: some View {
        VStack(spacing: 0) {
            header
            if cells.isEmpty {
                StudioEmptyState(title: "No footage yet", symbol: "rectangle.stack",
                                 message: "Import media or generate footage, then drag it to the timeline.")
            } else {
                // Stretched to the viewport so the space past the last take
                // takes the click that clears the selection, the way the
                // library's grid does.
                GeometryReader { proxy in
                    ScrollView {
                        FootageFlowLayout {
                            ForEach(cells) { cell in
                                FootageCellView(cell: cell, libraryItem: libraryItem, isSelected: cell.id == selectedID,
                                                onSelect: { onSelect(cell) }, onSkim: { onSkim(cell, $0) },
                                                player: player, onSeek: { onSeek(cell, $0) },
                                                onEditScene: cell.is3DFilm ? onEditScene : nil,
                                                onCreateMarketplaceItem: request(for: cell).map { request in { seedRequest = request } },
                                                onLyricsRequest: { player?.pause(); lyricsRequest = $0 },
                                                onGenerateCaptions: onGenerateCaptions,
                                                hasCaptions: hasCaptions,
                                                onRemoveTake: onRemoveTake.map { remove in { remove(cell) } },
                                                onDenoiseTake: onDenoiseTake.map { denoise in { denoise(cell) } },
                                                onRevertDenoiseTake: (onRevertDenoiseTake != nil && isTakeDenoised(cell)) ? { onRevertDenoiseTake?(cell) } : nil,
                                                onQuickExportAudio: { quickAudioExport = $0 },
                                                onCustomExportAudio: { customAudioExport = $0 },
                                                exportTitlePrefix: title,
                                                languageInfo: languageInfo,
                                                onSelectLanguage: onSelectLanguage,
                                                onAddLanguage: onAddLanguage)
                            }
                        }
                        .padding(4)
                        .frame(maxWidth: .infinity, minHeight: proxy.size.height, alignment: .top)
                        .contentShape(Rectangle())
                        .onTapGesture(perform: onDeselect)
                    }
                    .accessibilityIdentifier("footage.versions")
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .marketplaceSeedHost($seedRequest)
        .musicLyricsHost($lyricsRequest)
        .audioExportHost(customRequest: $customAudioExport, quickExport: $quickAudioExport)
    }

    /// The item's own name titles the draft; a take's own title is only "v3".
    ///
    /// A Remotion take publishes the composition behind it, with this render as
    /// the listing's preview, rather than the rendered file as the content.
    private func request(for cell: FootageCell) -> MarketplaceSeedRequest? {
        guard authoring.canAuthor, !isFromMarketplace, libraryItem?.kind != .sequence, MarketplaceKind.canBeFootage(cell.kind), cell.mediaURL != nil else { return nil }
        if cell.kind == .remotion, let libraryItem, libraryItem.kind == .remotion {
            return .remotion(title: title, projectID: libraryItem.id, renderID: cell.id)
        }
        return .file(title: title, sourceKind: cell.kind, file: cell.mediaURL)
    }

    private var header: some View {
        Button(action: onToggle) {
            HStack(spacing: 6) {
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                Text(LocalizedStringKey(title)).font(.caption.weight(.semibold)).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                Text("\(cells.count)").font(.caption).foregroundStyle(.tertiary)
                    .accessibilityIdentifier("footage.version-count")
            }
            .padding(.horizontal, 10)
            .frame(height: Self.headerHeight)
            .background(.bar)
            .overlay(alignment: .bottom) { Divider() }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(isExpanded ? "Collapse footage" : "Expand footage")
        .accessibilityLabel(title)
        .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
        .accessibilityIdentifier("toggle-footage-browser")
    }
}

struct FootageCellView: View {
    let cell: FootageCell
    let libraryItem: LibraryItemID?
    var isSelected = false
    var onSelect: () -> Void = {}
    var onSkim: (Double?) -> Void = { _ in }

    var player: FootagePlayer?
    var onSeek: (Double) -> Void = { _ in }
    var onEditScene: (() -> Void)?
    /// Nil hides the marketplace action, which is all that gates it.
    var onCreateMarketplaceItem: (() -> Void)?
    var onLyricsRequest: (MusicLyricsRequest) -> Void = { _ in }
    var onGenerateCaptions: (String) -> Void = { _ in }
    var hasCaptions: (String) -> Bool = { _ in false }
    var onRemoveTake: (() -> Void)?
    var onDenoiseTake: (() -> Void)?
    var onRevertDenoiseTake: (() -> Void)?
    var onQuickExportAudio: (AudioExportRequest) -> Void = { _ in }
    var onCustomExportAudio: (AudioExportRequest) -> Void = { _ in }
    var exportTitlePrefix: String = ""
    var languageInfo: (source: String, active: String, supported: [String], pending: [String])? = nil
    var onSelectLanguage: ((String) -> Void)? = nil
    var onAddLanguage: (() -> Void)? = nil

    @State private var loadedDuration: TimeInterval?
    private var duration: TimeInterval? { cell.duration ?? loadedDuration }

    /// The payload carries the length once it is known, so the timeline can
    /// draw the clip at its true size while it is still being dragged.
    private var dragItem: FootageDragItem {
        var item = cell.drag
        if item.duration == nil, let duration { item.duration = duration }
        return item
    }

    var body: some View {
        draggableContent
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("footage.cell.\(cell.id.uuidString)")
            .contextMenu {
                if let onEditScene {
                    Button("Edit 3D Scene", systemImage: "cube", action: onEditScene)
                    Divider()
                }
                if let info = languageInfo, let onSelectLanguage, let onAddLanguage {
                    let pendingSet = Set(info.pending)
                    let ready = info.supported.filter { !pendingSet.contains($0) }
                    Menu {
                        Toggle(isOn: Binding(
                            get: { info.active.isEmpty },
                            set: { if $0 { onSelectLanguage("") } }
                        )) {
                            Text(ProjectLanguageBadge.displayName("", sourceLanguage: info.source))
                        }
                        ForEach(ready, id: \.self) { code in
                            Toggle(isOn: Binding(
                                get: { info.active == code },
                                set: { if $0 { onSelectLanguage(code) } }
                            )) {
                                Text(CaptionTranslationAvailability.displayName(code))
                            }
                        }
                        ForEach(info.pending, id: \.self) { code in
                            Button {} label: {
                                Text("\(CaptionTranslationAvailability.displayName(code)) (Translating…)")
                            }
                            .disabled(true)
                        }
                        Divider()
                        Button {
                            onAddLanguage()
                        } label: {
                            Label("Add Language…", systemImage: "plus")
                        }
                    } label: {
                        Label(info.pending.isEmpty ? "Language" : "Language (Translating…)", systemImage: "globe")
                    }
                    Divider()
                }
                MusicLyricsContextMenu(sourceID: cell.drag.source.id, onRequest: onLyricsRequest)
                if let audio = captionableAudio {
                    Button { onGenerateCaptions(audio) } label: {
                        Label(hasCaptions(audio) ? "Open Captions" : "Generate Captions…", systemImage: "captions.bubble")
                    }
                    .help("Add captions for this take to the timeline, ready to transcribe")
                }
                if let onDenoiseTake {
                    Button(action: onDenoiseTake) {
                        Label(onRevertDenoiseTake != nil ? "Adjust Denoise…" : "Denoise Audio…", systemImage: "sparkles")
                    }
                    .help("Apply or adjust noise reduction on this audio recording")
                }
                if let onRevertDenoiseTake {
                    Button(action: onRevertDenoiseTake) {
                        Label("Revert to Original Audio", systemImage: "arrow.uturn.backward")
                    }
                }
                if cell.kind == .audio, let mediaURL = cell.mediaURL {
                    AudioExportContextMenu(
                        sourceURL: mediaURL,
                        title: exportTitlePrefix.isEmpty ? cell.title : "\(exportTitlePrefix) \(cell.title)",
                        onQuickExport: onQuickExportAudio,
                        onCustomExport: onCustomExportAudio
                    )
                }
                if let onCreateMarketplaceItem {
                    Button(action: onCreateMarketplaceItem) {
                        Label("Create Marketplace Item…", systemImage: "storefront")
                    }
                    .help("Start a marketplace draft from this take, with its file attached")
                }
                if let onRemoveTake {
                    Button("Remove Take", systemImage: "trash", role: .destructive, action: onRemoveTake)
                }
            }
    }

    /// This take's source id when it is audio the caption tools can take on:
    /// a music take or an imported file. A narration take is excluded — its
    /// captions come from the library row, which brings the script too.
    private var captionableAudio: String? {
        guard cell.kind == .audio,
              let (prefix, _) = DocumentMediaResolver.parse(cell.drag.source.id),
              prefix == .music || prefix == .imported || prefix == .audioRecording
        else { return nil }
        return cell.drag.source.id
    }

    @ViewBuilder
    private var draggableContent: some View {
        let base = content
            .padding(4)
            .contentShape(Rectangle())
            .onTapGesture(perform: onSelect)
            .simultaneousGesture(TapGesture(count: 2).onEnded { onEditScene?() }, isEnabled: onEditScene != nil)
            // Select on press, not on release: a drag source swallows taps
            // unless the mouse stays perfectly still, and a press is what a
            // drag begins with anyway.
            .simultaneousGesture(DragGesture(minimumDistance: 0).onChanged { _ in onSelect() })
        if cell.isTimelineDraggable {
            base.timelineDraggable(dragItem, thumbnailURL: cell.thumbnailURL) { provider in
                if let libraryItem { provider.register(LibraryDragToken(item: libraryItem)) }
            }
        } else if let libraryItem {
            base.draggable(LibraryDragToken(item: libraryItem))
        } else {
            base
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 4) {
            FootageFilmstrip(cell: cell, duration: duration, isSelected: isSelected,
                             player: player, onSkim: onSkim, onSeek: onSeek)
                .overlay(alignment: .topLeading) {
                    if cell.is3DFilm { BlenderBadge().padding(4).allowsHitTesting(false) }
                }
            Text(cell.title).font(.caption).lineLimit(1)
            Text(cell.subtitle).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
        }
        .frame(minWidth: 0,
               idealWidth: ceil(FilmstripLayout.preferredWidth(duration: duration,
                   isTemporal: cell.previewSource?.isTemporal == true, is3DFilm: cell.is3DFilm)),
               maxWidth: .infinity, alignment: .leading)
        .help(cell.isTimelineDraggable
              ? "Click to preview, drag onto the timeline or into a library group"
              : "Click to select, drag into a library group")
        .task(id: cell) {
            loadedDuration = nil
            guard cell.duration == nil, cell.kind == .audio || cell.kind == .video, let url = cell.mediaURL else { return }
            let result = await MediaDurationCache.duration(of: url)
            guard !Task.isCancelled else { return }
            loadedDuration = result
        }
    }

}
