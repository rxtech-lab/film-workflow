import AppKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers
import VideoEditorCore
import VideoEffectsCore
import VideoEffectsUI

/// A context-menu offer to line a clip up with the clip it came from.
/// `targetClipID` is nil when the origin isn't on the timeline; the item then
/// shows disabled so the relationship is still visible.
nonisolated public struct ClipAlignment: Hashable, Sendable {
    public var title: String
    public var targetClipID: UUID?

    public init(title: String, targetClipID: UUID?) {
        self.title = title
        self.targetClipID = targetClipID
    }
}

/// A context-menu item the host adds to one clip, above the destructive ones.
/// The host decides which clips carry which items and what they do; the
/// timeline only draws them.
public struct ClipMenuItem: Identifiable {
    public var id: String
    public var title: String
    public var systemImage: String?
    /// Shown greyed out when false, so the offer stays visible.
    public var isEnabled: Bool
    public var action: () -> Void

    public init(id: String, title: String, systemImage: String? = nil, isEnabled: Bool = true, action: @escaping () -> Void) {
        self.id = id
        self.title = title
        self.systemImage = systemImage
        self.isEnabled = isEnabled
        self.action = action
    }
}

/// The timeline panel: ruler, track lanes, clips, playhead, zoom, drag and
/// drop, move and trim. All edits go through `TimelineEditor` so the
/// timeline stays valid.
///
/// Selection holds any number of clips: click picks one, command- or
/// shift-click toggles, and dragging across empty lane space sweeps a
/// selection rectangle. A selected group moves and deletes together.
public struct SequenceTimelineView: View {
    @Binding var timeline: Timeline
    @Binding var playhead: TimeInterval
    @Binding var selectedClipIDs: Set<UUID>
    /// The clip a click landed on, when selecting it drew its linked siblings
    /// into the selection too. It is what the inspector and the single-clip
    /// readouts work on; nil whenever the selection isn't one clip's doing.
    @Binding var primaryClipID: UUID?
    let selectedTransitionID: UUID?
    let onInspectEffects: ((UUID) -> Void)?
    let onInspectTransition: ((UUID) -> Void)?
    /// Composition lanes supply their element types instead of using track kinds.
    private let trackTypeNames: [UUID: String]?
    @State private var includedTrackTypes: Set<TimelineTrackFilterType>?
    @State private var showsFilterSheet = false
    @State private var modifierDropTarget: ModifierDropTarget?
    @State private var modifierDropTrackID: UUID?

    let resolver: (any MediaResolver)?
    let previewRevision: String
    /// Called with the dropped item, the track and the snapped drop time.
    let onDrop: (FootageDragItem, UUID, TimeInterval) -> Void
    /// Hosts with concurrent writers need both the mouse-down state and the
    /// final draft to reconcile an edit that arrived while dragging.
    private let onCommitClipDrag: ((Timeline, Timeline) -> Void)?
    /// Called with every clip to delete in one edit; nil removes them directly.
    let onDeleteClips: ((Set<UUID>) -> Void)?
    let onDeselect: (() -> Void)?
    /// Offers "Align with …" on clips derived from another clip. Nil hides the item.
    let alignment: ((Clip, Timeline) -> ClipAlignment?)?
    /// Host-supplied context-menu items for a clip. Nil, or an empty result,
    /// adds nothing.
    let clipMenuItems: ((Clip, Timeline) -> [ClipMenuItem])?
    /// Called when a clip body is double-clicked, to open what the clip contains (a nested
    /// composition, say). Nil leaves double-clicks to the speed and volume strips only.
    let onOpenClip: ((Clip) -> Void)?
    /// Linked movies keep their source ID across replacements. Use their
    /// current clip duration and revision-aware filmstrip instead of caches
    /// keyed solely by the stable ID.
    let linkedSourceBadges: [String: String]

    @Binding private var pixelsPerSecond: Double
    /// Whether moving the pointer across the lanes previews the frame under
    /// it (skimming). The toolbar shows the toggle only when `onSkim` is set.
    @Binding private var skimming: Bool
    private let isPlaying: Bool
    /// Called with the time under the pointer while skimming, and with nil
    /// once the pointer leaves the lanes so the host can restore its playhead.
    let onSkim: ((TimeInterval?) -> Void)?
    @State private var dragState = ClipDragState()
    @GestureState private var clipDragActive = false
    @State private var hoveredHandle: TrimHandleID?
    @State private var hoveredRetimeHandle: TrimHandleID?
    /// The clip whose waveform strip is under the pointer; dragging it
    /// vertically changes that clip's volume.
    @State private var hoveredVolumeClipID: UUID?
    @State private var dropTarget: (trackID: UUID, time: TimeInterval)?
    /// The footage being dragged over the lanes, decoded on entry so the
    /// ghost clip can take its real length.
    @State private var dragPreviewItem: FootageDragItem?
    @State private var thumbnails: [String: CGImage] = [:]
    @State private var tool: TimelineTool = .select
    @State private var speedClipID: UUID?
    @State private var editError: String?
    @State private var sourceDurations: [String: TimeInterval] = [:]
    @FocusState private var timelineFocused: Bool
    /// The lanes' horizontal scroll, driven when the zoom changes so the
    /// playhead (or the visible centre) keeps its screen position.
    @State private var scrollPosition = ScrollPosition(x: 0)
    @State private var viewport = TimelineViewportState()
    /// The zoom when a trackpad pinch began; the pinch scales from here.
    @State private var pinchBaseZoom: Double?
    /// The selection rectangle being swept across the lanes, if any.
    @State private var marquee: MarqueeSelection?
    @GestureState private var trackDrag: TrackHeaderDrag?
    /// How wide the track headers are, remembered across sessions so a
    /// sequence whose lanes carry long aliases stays readable.
    @AppStorage("timeline.trackHeaderWidth") private var storedHeaderWidth: Double = 132
    /// The header width the resize drag started from, so the drag reads as an
    /// offset rather than as an absolute position, and the width it is at now.
    /// Only the release writes the remembered width.
    @State private var headerResizeOrigin: CGFloat?
    @State private var headerResizeWidth: CGFloat?
    @State private var headerResizeHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private struct TrackHeaderDrag {
        let trackID: UUID
        let insertionIndex: Int?
        let translationY: CGFloat
    }

    private static let zoomRange: ClosedRange<Double> = 0.5...400
    private static let headerWidthRange: ClosedRange<CGFloat> = 66...320
    private static let defaultHeaderWidth: CGFloat = 132
    private var headerWidth: CGFloat { Self.clampedHeaderWidth(headerResizeWidth ?? CGFloat(storedHeaderWidth)) }
    /// Narrow headers tuck the eye and speaker buttons under the name instead
    /// of sitting them beside it.
    private var headerIsCompact: Bool { headerWidth < 150 }

    private static func clampedHeaderWidth(_ width: CGFloat) -> CGFloat {
        min(max(width, headerWidthRange.lowerBound), headerWidthRange.upperBound)
    }
    private let rulerHeight: CGFloat = 20
    private let laneHeight: CGFloat = 52
    private var rowHeight: CGFloat { laneHeight + 1 }
    private let clipTitleHeight: CGFloat = 14
    private let snapTolerancePixels: Double = 8

    public init(
        timeline: Binding<Timeline>,
        playhead: Binding<TimeInterval>,
        selectedClipIDs: Binding<Set<UUID>>,
        primaryClipID: Binding<UUID?> = .constant(nil),
        pixelsPerSecond: Binding<Double>,
        skimming: Binding<Bool> = .constant(false),
        isPlaying: Bool = false,
        onSkim: ((TimeInterval?) -> Void)? = nil,
        resolver: (any MediaResolver)? = nil,
        previewRevision: String = "",
        onDrop: @escaping (FootageDragItem, UUID, TimeInterval) -> Void,
        onCommitClipDrag: ((Timeline, Timeline) -> Void)? = nil,
        onDeleteClips: ((Set<UUID>) -> Void)? = nil,
        onDeselect: (() -> Void)? = nil,
        alignment: ((Clip, Timeline) -> ClipAlignment?)? = nil,
        clipMenuItems: ((Clip, Timeline) -> [ClipMenuItem])? = nil,
        selectedTransitionID: UUID? = nil,
        onInspectEffects: ((UUID) -> Void)? = nil,
        onInspectTransition: ((UUID) -> Void)? = nil,
        onOpenClip: ((Clip) -> Void)? = nil,
        linkedSourceBadges: [String: String] = [:],
        trackTypeNames: [UUID: String]? = nil
    ) {
        _timeline = timeline
        _playhead = playhead
        _selectedClipIDs = selectedClipIDs
        _primaryClipID = primaryClipID
        _pixelsPerSecond = pixelsPerSecond
        _skimming = skimming
        self.isPlaying = isPlaying
        self.onSkim = onSkim
        self.resolver = resolver
        self.previewRevision = previewRevision
        self.onDrop = onDrop
        self.onCommitClipDrag = onCommitClipDrag
        self.onDeleteClips = onDeleteClips
        self.onDeselect = onDeselect
        self.alignment = alignment
        self.clipMenuItems = clipMenuItems
        self.selectedTransitionID = selectedTransitionID
        self.onInspectEffects = onInspectEffects
        self.onInspectTransition = onInspectTransition
        self.onOpenClip = onOpenClip
        self.linkedSourceBadges = linkedSourceBadges
        self.trackTypeNames = trackTypeNames
    }

    private var trackTypes: [TimelineTrackFilterType] {
        guard let trackTypeNames else {
            return TrackKind.allCases.map(TimelineTrackFilterType.kind)
        }
        let names = Set(timeline.tracks.map { trackTypeNames[$0.id] })
        var types = names.compactMap { $0 }.sorted().map(TimelineTrackFilterType.element)
        if names.contains(nil) { types.append(.otherElement) }
        return types
    }

    private func includesTrack(_ track: Track) -> Bool {
        guard let includedTrackTypes else { return true }
        if let trackTypeNames {
            return includedTrackTypes.contains(trackTypeNames[track.id].map(TimelineTrackFilterType.element) ?? .otherElement)
        }
        return includedTrackTypes.contains(.kind(track.kind))
    }

    private var canvasTimeline: Timeline { dragState.canvasTimeline(current: timeline) }

    private var visibleTracks: [Track] {
        let tracks = canvasTimeline.tracks
        return includedTrackTypes == nil ? tracks : tracks.filter(includesTrack)
    }

    private func visibleClipIDs(from ids: Set<UUID>) -> Set<UUID> {
        guard includedTrackTypes != nil, !ids.isEmpty else { return ids }
        return Set(visibleTracks.lazy.flatMap(\.clips).map(\.id).filter { ids.contains($0) })
    }

    private var visibleSelection: Set<UUID> { visibleClipIDs(from: selectedClipIDs) }

    private var contentDuration: TimeInterval {
        var extent = max(canvasTimeline.duration, playhead)
        if let dropTarget, let dragPreviewItem {
            extent = max(extent, dropTarget.time + dragPreviewItem.defaultClipDuration)
        }
        return max(extent + 10, 30)
    }
    public var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            GeometryReader { geometry in
                let tracks = visibleTracks
                let layout = TimelineTrackLayout(tracks: tracks)
                let selection = visibleSelection
                // A clip moving between lanes does not change global membership.
                // Share this animation value across the rows instead of rebuilding it per lane.
                let clipIDs = canvasTimeline.tracks.reduce(into: Set<UUID>()) { $0.formUnion($1.clips.lazy.map(\.id)) }
                let tracksEnd = rulerHeight + CGFloat(tracks.count) * rowHeight
                let canvasHeight = max(geometry.size.height, tracksEnd)
                let duration = contentDuration
                let canvasWidth = max(duration * pixelsPerSecond, geometry.size.width - headerWidth - 1)
                let initialWindow = TimelineRowWindow(offset: 0, height: geometry.size.height, rulerHeight: rulerHeight, rowHeight: rowHeight)

                // Headers and lanes share vertical scrolling so they never drift apart.
                ScrollView(.vertical) {
                    HStack(alignment: .top, spacing: 0) {
                        trackHeaders(layout, height: canvasHeight, initialWindow: initialWindow)
                        headerResizeHandle
                        ScrollView(.horizontal) {
                            ZStack(alignment: .topLeading) {
                                VStack(spacing: 0) {
                                    ruler(duration: duration)
                                    TimelineTrackRows(
                                        layout: layout, viewport: viewport, initialWindow: initialWindow,
                                        width: canvasWidth, rowHeight: rowHeight,
                                        activeTrackID: trackDrag?.trackID ?? dragState.trackID ?? dropTarget?.trackID ?? modifierDropTrackID,
                                        reorderAnimation: reorderAnimation, clipRowOffset: dragState.rowOffset
                                    ) { track, index in
                                        animatedTrackRow(track, at: index, in: layout) {
                                            lane(track, width: canvasWidth, selection: selection, clipIDs: clipIDs)
                                            Divider()
                                        }
                                    }
                                    .animation(insertionAnimation, value: layout.trackIDs)
                                    if canvasHeight > tracksEnd {
                                        Color.clear
                                            .frame(width: canvasWidth, height: canvasHeight - tracksEnd)
                                            .contentShape(Rectangle())
                                            .gesture(marqueeGesture(scrubs: false))
                                    }
                                }
                                TimelineHoverIndicator(viewport: viewport, playhead: playhead, fps: timeline.fps,
                                                       pixelsPerSecond: pixelsPerSecond, height: canvasHeight)
                                playheadLine(height: canvasHeight)
                                marqueeOverlay
                            }
                            .frame(width: canvasWidth, height: canvasHeight, alignment: .topLeading)
                            .onContinuousHover(coordinateSpace: .local) { phase in
                                switch phase {
                                case .active(let point):
                                    guard !isPlaying else { return }
                                    let time = timeline.quantized(min(max(0, point.x / pixelsPerSecond), duration))
                                    guard viewport.hoverTime != time else { return }
                                    viewport.hoverTime = time
                                    // A clip or marquee drag already moves things; skimming then would fight it.
                                    if skimming, dragState.clipID == nil, marquee == nil { onSkim?(time) }
                                case .ended:
                                    viewport.hoverTime = nil
                                    onSkim?(nil)
                                }
                            }
                            .coordinateSpace(name: "timelineCanvas")
                        }
                        .defaultScrollAnchor(.topLeading)
                        .scrollPosition($scrollPosition)
                        .onScrollGeometryChange(for: TimelineViewport.self) { geometry in
                            TimelineViewport(offsetX: geometry.contentOffset.x, width: geometry.containerSize.width)
                        } action: { _, latest in
                            viewport.horizontal = latest
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .frame(height: canvasHeight, alignment: .top)
                    .overlay(alignment: .topLeading) {
                        if let index = trackDrag?.insertionIndex {
                            Rectangle().fill(Color.accentColor)
                                .frame(height: 3)
                                .offset(y: rulerHeight + CGFloat(index) * rowHeight - 1)
                                .allowsHitTesting(false)
                        }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { deselect() }
                }
                .defaultScrollAnchor(.topLeading)
                .onScrollGeometryChange(for: TimelineVerticalViewport.self) { geometry in
                    let maxOffset = max(0, geometry.contentSize.height - geometry.containerSize.height)
                    let offset = min(max(0, geometry.contentOffset.y), maxOffset)
                    return TimelineVerticalViewport(
                        offset: geometry.contentOffset.y,
                        window: TimelineRowWindow(offset: offset, height: geometry.containerSize.height, rulerHeight: rulerHeight, rowHeight: rowHeight)
                    )
                } action: { _, latest in
                    if viewport.rowWindow != latest.window { viewport.rowWindow = latest.window }
                    viewport.verticalOffset = latest.offset
                }
                .simultaneousGesture(pinchToZoom)
                .overlay {
                    if tracks.isEmpty && !timeline.tracks.isEmpty {
                        VStack(spacing: 8) {
                            Text("No tracks match the filter").foregroundStyle(.secondary)
                            Button("Show All Tracks") { includedTrackTypes = nil }
                        }
                        .accessibilityIdentifier("timeline.filter.empty")
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

        .focusable()
        .focusEffectDisabled()
        .focused($timelineFocused)
        .onDeleteCommand { deleteSelection() }
        // Edit > Select All (Command-A) reaches the timeline through the
        // responder chain while it holds focus, so text fields keep theirs.
        .onCommand(#selector(NSResponder.selectAll(_:))) { selectAllClips() }
        .onKeyPress(.delete) { deleteSelection(); return .handled }
        .onKeyPress(characters: CharacterSet(charactersIn: "bB")) { press in
            guard press.modifiers.isDisjoint(with: [.command, .control, .option]) else { return .ignored }
            tool = .blade
            return .handled
        }
        .onKeyPress(characters: CharacterSet(charactersIn: "aA")) { press in
            guard press.modifiers.isDisjoint(with: [.command, .control, .option]) else { return .ignored }
            tool = .select
            return .handled
        }
        .onKeyPress(characters: CharacterSet(charactersIn: "sS")) { press in
            guard onSkim != nil, press.modifiers.isDisjoint(with: [.command, .control, .option]) else { return .ignored }
            skimming.toggle()
            return .handled
        }
        .onKeyPress(characters: CharacterSet(charactersIn: "vV")) { press in
            guard !visibleSelection.isEmpty, press.modifiers.isDisjoint(with: [.command, .control, .option]) else { return .ignored }
            toggleSelectionEnabled()
            return .handled
        }
        .onKeyPress(.escape) {
            if dragState.clipID != nil { dragState.cancel() }
            tool = .select
            return .handled
        }
        .onChange(of: clipDragActive) { _, active in
            // SwiftUI skips onEnded if the system cancels a gesture.
            if !active { dragState = ClipDragState() }
        }
        .sheet(isPresented: $showsFilterSheet) {
            TimelineTrackFilterSheet(types: trackTypes, selection: includedTrackTypes) { selection in
                includedTrackTypes = selection
                showsFilterSheet = false
            }
        }
        .popover(isPresented: Binding(get: { speedClipID != nil }, set: { if !$0 { speedClipID = nil } })) {
            if let speedClipID { ClipSpeedEditor(timeline: $timeline, clipID: speedClipID) }
        }
        .alert("Couldn’t edit footage", isPresented: Binding(get: { editError != nil }, set: { if !$0 { editError = nil } })) {
            Button("OK") { editError = nil }
        } message: { Text(editError ?? "") }
        .onChange(of: pixelsPerSecond) { previous, current in
            keepAnchorInPlace(from: previous, to: current)
        }
        .onChange(of: isPlaying) { _, playing in
            if playing {
                viewport.hoverTime = nil
                hoveredHandle = nil
                hoveredRetimeHandle = nil
                hoveredVolumeClipID = nil
                onSkim?(nil)
            }
        }
    }

    private static func clampedZoom(_ zoom: Double) -> Double {
        min(zoomRange.upperBound, max(zoomRange.lowerBound, zoom))
    }

    /// Trackpad pinch over the lanes: spreading zooms in, pinching zooms out,
    /// scaled from the zoom at the start of the gesture.
    private var pinchToZoom: some Gesture {
        MagnifyGesture()
            .onChanged { value in
                let base = pinchBaseZoom ?? pixelsPerSecond
                pinchBaseZoom = base
                pixelsPerSecond = Self.clampedZoom(base * value.magnification)
            }
            .onEnded { _ in pinchBaseZoom = nil }
    }

    /// Re-scrolls the lanes after a zoom so the playhead stays under the same
    /// screen x; when the playhead is out of view the visible centre holds
    /// still instead, so the user never loses their place.
    private func keepAnchorInPlace(from previous: Double, to current: Double) {
        let horizontal = viewport.horizontal
        guard horizontal.width > 0, previous > 0, current > 0, previous != current else { return }
        let offset = TimelineViewport.scrollOffset(
            keeping: playhead, from: previous, to: current, offsetX: horizontal.offsetX, viewportWidth: horizontal.width
        )
        scrollPosition.scrollTo(x: offset)
    }

    // MARK: - Toolbar

    private func deselect() {
        timelineFocused = true
        selectedClipIDs = []
        onDeselect?()
    }

    private var toolbar: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                addTrackMenu
                trackFilterButton
                editingToolbar
                Text("\(timeline.width)×\(timeline.height) · \(timeline.fps) fps")
                    .font(.caption2).foregroundStyle(.secondary).fixedSize()
                selectionSummary
                Spacer(minLength: 8)
                toolbarTimecode
                zoomControl(compact: false)
            }
            HStack(spacing: 6) {
                addTrackMenu.labelStyle(.iconOnly)
                trackFilterButton.labelStyle(.iconOnly)
                editingToolbar.labelStyle(.iconOnly)
                Spacer(minLength: 0)
                toolbarTimecode
                zoomControl(compact: true)
            }
        }
        .controlSize(.small)
        .padding(.horizontal, 10)
        .padding(.vertical, 3)
        .background(.bar)
    }

    private var addTrackMenu: some View {
        Menu {
            Button { TimelineEditor.addTrack(&timeline, kind: .video) } label: {
                Label(LocalizedStringKey("Video Track"), systemImage: "film")
            }
            Button { TimelineEditor.addTrack(&timeline, kind: .audio) } label: {
                Label(LocalizedStringKey("Audio Track"), systemImage: "waveform")
            }
            Button { TimelineEditor.addTrack(&timeline, kind: .caption) } label: {
                Label(LocalizedStringKey("Caption Track"), systemImage: "captions.bubble")
            }
            Button { TimelineEditor.addTrack(&timeline, kind: .overlay) } label: {
                Label(LocalizedStringKey("Overlay Track"), systemImage: "square.3.layers.3d")
            }
        } label: { Label(LocalizedStringKey("Add Track"), systemImage: "plus") }
        .fixedSize()
        .help("Add a video, audio, caption or overlay track")
        .accessibilityIdentifier("timeline.add-track")
    }

    private var trackFilterButton: some View {
        Button {
            showsFilterSheet = true
        } label: {
            Label("Filter", systemImage: includedTrackTypes == nil ? "line.3.horizontal.decrease" : "line.3.horizontal.decrease.circle.fill")
        }
        .buttonStyle(.bordered)
        .tint(includedTrackTypes == nil ? .secondary : .accentColor)
        .fixedSize()
        .disabled(trackTypeNames != nil && timeline.tracks.isEmpty)
        .help("Filter timeline by track type")
        .accessibilityLabel("Filter Timeline")
        .accessibilityValue(includedTrackTypes == nil ? "All types shown" : "Filtered")
        .accessibilityIdentifier("timeline.filter")
    }

    private func isTransitionVisible(_ id: UUID) -> Bool {
        guard includedTrackTypes != nil else { return true }
        guard let transition = timeline.transitions.first(where: { $0.id == id }) else { return false }
        return !visibleClipIDs(from: transition.attachment.clipIDs).isEmpty
    }

    private var toolbarTimecode: some View {
        Text(Timecode.string(seconds: playhead, fps: timeline.fps))
            .font(.system(.caption, design: .monospaced)).fixedSize()
    }

    private func zoomControl(compact: Bool) -> some View {
        HStack(spacing: 6) {
            if !compact { Image(systemName: "minus.magnifyingglass").foregroundStyle(.secondary) }
            // A logarithmic scale keeps the wider zoom-out range easy to adjust.
            Slider(value: Binding(
                get: { log2(Self.clampedZoom(pixelsPerSecond)) },
                set: { pixelsPerSecond = pow(2, $0) }
            ), in: log2(Self.zoomRange.lowerBound)...log2(Self.zoomRange.upperBound))
                .frame(width: compact ? 60 : 120)
                .accessibilityLabel("Timeline zoom")
                .help("Timeline zoom")
            if !compact { Image(systemName: "plus.magnifyingglass").foregroundStyle(.secondary) }
        }
    }

    /// Whether the command would turn these clips on: one clip that is off
    /// is enough, so a mixed selection lands on everything rendering.
    private func enables(_ clipIDs: Set<UUID>) -> Bool {
        guard !clipIDs.isEmpty else { return false }
        return timeline.tracks.contains { track in
            track.clips.contains { !$0.isEnabled && clipIDs.contains($0.id) }
        }
    }

    private func toggleSelectionEnabled() {
        let selection = visibleSelection
        guard !selection.isEmpty else { return }
        timelineFocused = true
        performEdit { try TimelineEditor.setEnabled(&timeline, clipIDs: selection, isEnabled: enables(selection)) }
    }

    /// The one selected clip, for edits that only make sense on a single clip.
    /// A click that pulled in linked siblings still counts as one clip: the
    /// one that was clicked.
    private var selectedClip: Clip? {
        let selection = visibleSelection
        guard let id = selection.count == 1 ? selection.first
                : primaryClipID.flatMap({ selection.contains($0) ? $0 : nil }) else { return nil }
        return timeline.clip(id: id)
    }

    /// Picks one clip, and with it everything linked to it — a recording's
    /// screen, microphone and shortcut lanes come as a set. Holding Option
    /// picks the one clip out of its group.
    @discardableResult
    private func select(_ clip: Clip) -> Set<UUID> {
        let group = linkedSelection(for: clip)
        selectedClipIDs = group
        primaryClipID = clip.id
        return group
    }

    private func linkedSelection(for clip: Clip) -> Set<UUID> {
        Self.isLinkOverride ? [clip.id] : visibleClipIDs(from: timeline.editLinkedClipIDs([clip.id]))
    }

    private var editingToolbar: some View {
        let selection = visibleSelection
        let enabling = enables(selection)
        return HStack(spacing: 8) {
            Button { tool = .select; timelineFocused = true } label: {
                Label(LocalizedStringKey("Select"), systemImage: "cursorarrow")
            }
            .tint(tool == .select ? .accentColor : .secondary)
            .help("Selection tool (A)")
            .accessibilityIdentifier("timeline.tool.select")
            Button { tool = .blade; timelineFocused = true } label: {
                Label(LocalizedStringKey("Cut"), systemImage: "scissors")
            }
            .tint(tool == .blade ? .accentColor : .secondary)
            .help("Blade tool (B): click footage to split it")
            .accessibilityIdentifier("timeline.tool.cut")
            if onSkim != nil {
                Button { skimming.toggle(); timelineFocused = true } label: {
                    Label(LocalizedStringKey("Skim"), systemImage: "cursorarrow.motionlines")
                }
                .tint(skimming ? .accentColor : .secondary)
                .help(skimming ? "Skim (S): moving the pointer over the timeline previews that frame. Click to turn off."
                               : "Skim (S): preview the frame under the pointer as it moves over the timeline")
                .accessibilityIdentifier("timeline.skim")
                .accessibilityValue(skimming ? "On" : "Off")
            }
            Divider().frame(height: 16)
            Button { speedClipID = selectedClip?.id } label: {
                Label(LocalizedStringKey("Speed"), systemImage: "speedometer")
            }
            .disabled(selectedClip?.source.capabilities.contains(.speed) != true)
            .accessibilityIdentifier("timeline.speed")
            .help("Change playback speed")
            Button {
                if let selectedClip { performEdit { try TimelineEditor.reverse(&timeline, clipID: selectedClip.id) } }
            } label: {
                Label(LocalizedStringKey("Reverse"), systemImage: "backward.end")
            }
            .tint(selectedClip?.isReversed == true ? .accentColor : .secondary)
            .disabled(selectedClip?.source.capabilities.contains(.reverse) != true)
            .accessibilityIdentifier("timeline.reverse")
            .help("Reverse selected footage")
            Button { toggleSelectionEnabled() } label: {
                Label(enabling ? LocalizedStringKey("Enable") : LocalizedStringKey("Disable"),
                      systemImage: enabling ? "eye.slash.fill" : "eye")
            }
            .tint(enabling ? .orange : .secondary)
            .disabled(selection.isEmpty)
            .accessibilityIdentifier("timeline.enable")
            .help("Enable or disable the selected clips (V): a disabled clip keeps its place but is left out of the preview and the render")
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .fixedSize()
    }

    @ViewBuilder private var selectionSummary: some View {
        let selectionCount = visibleSelection.count
        if selectionCount > 1 {
            Text("\(selectionCount) clips selected")
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary).fixedSize()
                .accessibilityIdentifier("timeline.selection.count")
        } else if let selectedClip, selectedClip.source.capabilities.contains(.speed) {
            Text("\((selectedClip.playbackRate * 100).formatted(.number.precision(.fractionLength(0...3))))%\(selectedClip.isReversed ? " · Reversed" : "")")
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary).fixedSize()
        }
    }

    private func performEdit(_ edit: () throws -> Void) {
        do { try edit() } catch { editError = error.localizedDescription }
    }

    // MARK: - Headers

    private func trackHeaders(_ layout: TimelineTrackLayout, height: CGFloat, initialWindow: TimelineRowWindow) -> some View {
        VStack(spacing: 0) {
            Color.clear.frame(height: rulerHeight)
            TimelineTrackRows(layout: layout, viewport: viewport, initialWindow: initialWindow,
                              width: headerWidth, rowHeight: rowHeight, activeTrackID: trackDrag?.trackID,
                              reorderAnimation: reorderAnimation) { track, index in
                animatedTrackRow(track, at: index, in: layout) {
                    trackHeader(track)
                    Divider()
                }
            }
            .animation(insertionAnimation, value: layout.trackIDs)
        }
        .frame(width: headerWidth, height: height, alignment: .topLeading)
        .background(.bar)
        .coordinateSpace(name: "timelineTrackHeaders")
    }

    /// One header. The name and its alias each keep to a single line and
    /// truncate, so however long an alias runs the row still reads at a
    /// glance; widening the headers reveals more of it.
    private func trackHeader(_ track: Track) -> some View {
        let identity = trackIdentity(track)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .gesture(trackReorderGesture(track))
            .help("\(track.displayName) — drag to reorder, right-click to rename, pin or delete")
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(track.isPinned ? "Reorder \(track.displayName), pinned" : "Reorder \(track.displayName)")
            .accessibilityIdentifier("timeline.track.drag.\(track.id.uuidString)")

        return VStack(alignment: .leading, spacing: 0) {
            if headerIsCompact {
                identity
                HStack(spacing: 8) {
                    trackControls(track)
                    Color.clear
                        .frame(maxWidth: .infinity, maxHeight: 16)
                        .contentShape(Rectangle())
                        .gesture(trackReorderGesture(track))
                        .accessibilityHidden(true)
                }
            } else {
                HStack(spacing: 6) {
                    identity
                    trackControls(track)
                }
            }
        }
        .padding(.leading, 7)
        .padding(.trailing, 6)
        .padding(.vertical, 3)
        .frame(height: laneHeight, alignment: .leading)
        .background(trackDrag?.trackID == track.id ? Color.accentColor.opacity(0.15) : .clear)
        .background(.bar)
        .contextMenu { trackMenu(track) }
        .overlay(alignment: .leading) {
            // A slim bar of the lane's own colour, so kinds stay tellable
            // apart once the names are truncated.
            Rectangle()
                .fill(track.kind.tint.opacity(track.isEnabled ? 0.9 : 0.3))
                .frame(width: 2)
                .allowsHitTesting(false)
        }
    }

    private func trackIdentity(_ track: Track) -> some View {
        HStack(spacing: 5) {
            Image(systemName: "line.3.horizontal")
                .font(.system(size: 9))
                .foregroundStyle(.tertiary)
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 4) {
                    Image(systemName: track.kind.symbolName)
                        .font(.system(size: 9))
                        .foregroundStyle(track.isEnabled ? track.kind.tint : Color.secondary)
                    Text(track.name)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(track.isEnabled ? .primary : .secondary)
                        .lineLimit(1)
                        .fixedSize()
                    if track.isPinned {
                        Image(systemName: "pin.fill")
                            .font(.system(size: 8))
                            .foregroundStyle(Color.accentColor)
                            .accessibilityHidden(true)
                    }
                }
                if let alias = track.alias, !alias.isEmpty {
                    Text(alias)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder
    private func trackControls(_ track: Track) -> some View {
        Button {
            performEdit { try TimelineEditor.setTrackEnabled(&timeline, trackID: track.id, isEnabled: !track.isEnabled) }
        } label: {
            Image(systemName: track.isEnabled ? "eye" : "eye.slash.fill")
                .font(.caption2)
        }
        .buttonStyle(.borderless)
        .tint(track.isEnabled ? .secondary : .orange)
        .accessibilityIdentifier("timeline.track.enabled.\(track.id.uuidString)")
        .accessibilityLabel(track.isEnabled ? "Disable \(track.name)" : "Enable \(track.name)")
        .accessibilityValue(track.isEnabled ? "On" : "Off")
        .help(track.isEnabled
              ? "Disable track: its clips stay in place but are left out of the preview and the render"
              : "Enable track")
        if track.kind.carriesAudio {
            Button {
                if let index = timeline.tracks.firstIndex(where: { $0.id == track.id }) {
                    timeline.tracks[index].isMuted.toggle()
                }
            } label: {
                Image(systemName: track.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .font(.caption2)
            }
            .buttonStyle(.borderless)
            .tint(track.isMuted ? .orange : .secondary)
            .accessibilityIdentifier("timeline.track.mute.\(track.id.uuidString)")
            .help(track.isMuted ? "Unmute" : "Mute")
        }
    }

    /// Right-clicking a header offers its alias, whether the lane is held on
    /// screen, and removing it.
    @ViewBuilder
    private func trackMenu(_ track: Track) -> some View {
        TextField("Track alias", text: Binding(get: { track.alias ?? "" }, set: { value in
            performEdit { try TimelineEditor.setTrackAlias(&timeline, trackID: track.id, alias: value) }
        }))
        Divider()
        Button {
            performEdit { try TimelineEditor.setTrackPinned(&timeline, trackID: track.id, isPinned: !track.isPinned) }
        } label: {
            Label(track.isPinned ? "Unpin Track" : "Pin Track", systemImage: track.isPinned ? "pin.slash" : "pin")
        }
        .accessibilityIdentifier("timeline.track.pin.\(track.id.uuidString)")
        Divider()
        Button(role: .destructive) {
            deleteTrack(track)
        } label: {
            Label("Delete Track", systemImage: "trash")
        }
        // The timeline always keeps at least one lane.
        .disabled(timeline.tracks.count <= 1)
        .accessibilityIdentifier("timeline.track.delete.\(track.id.uuidString)")
    }

    /// Removes a lane with everything on it, and drops whatever it held out
    /// of the selection.
    private func deleteTrack(_ track: Track) {
        performEdit { try TimelineEditor.removeTrack(&timeline, trackID: track.id) }
        guard !timeline.tracks.contains(where: { $0.id == track.id }) else { return }
        selectedClipIDs.subtract(Set(track.clips.map(\.id)))
        if let primary = primaryClipID, timeline.clip(id: primary) == nil { primaryClipID = nil }
    }

    // MARK: - Header width

    /// The divider between the headers and the lanes, doubling as the grip
    /// that resizes the headers. A double-click puts the width back.
    private var headerResizeHandle: some View {
        Divider()
            .overlay(alignment: .center) {
                Rectangle()
                    .fill(Color.accentColor.opacity(headerResizeOrigin != nil ? 0.9 : (headerResizeHovered ? 0.5 : 0)))
                    .frame(width: headerResizeOrigin != nil || headerResizeHovered ? 2 : 1)
                    .frame(width: 7)
                    .contentShape(Rectangle())
                    .pointerStyle(.columnResize)
                    .onHover { headerResizeHovered = $0 }
                    .onTapGesture(count: 2) { storedHeaderWidth = Double(Self.defaultHeaderWidth) }
                    .gesture(headerResizeGesture)
                    .help("Drag to resize the track headers, double-click to reset")
                    .accessibilityElement()
                    .accessibilityLabel("Track header width")
                    .accessibilityValue("\(Int(headerWidth)) points")
                    .accessibilityIdentifier("timeline.track.header.resize")
                    .accessibilityAdjustableAction { direction in
                        switch direction {
                        case .increment: storedHeaderWidth = Double(Self.clampedHeaderWidth(headerWidth + 12))
                        case .decrement: storedHeaderWidth = Double(Self.clampedHeaderWidth(headerWidth - 12))
                        @unknown default: break
                        }
                    }
            }
    }

    private var headerResizeGesture: some Gesture {
        // Read in global coordinates: the handle itself moves as the headers
        // resize, and a local translation would chase that movement and judder.
        DragGesture(minimumDistance: 1, coordinateSpace: .global)
            .onChanged { value in
                let origin = headerResizeOrigin ?? headerWidth
                headerResizeOrigin = origin
                headerResizeWidth = Self.clampedHeaderWidth(origin + value.translation.width)
            }
            .onEnded { value in
                let origin = headerResizeOrigin ?? headerWidth
                storedHeaderWidth = Double(Self.clampedHeaderWidth(origin + value.translation.width))
                headerResizeOrigin = nil
                headerResizeWidth = nil
            }
    }

    /// Only the row presentation moves during the gesture. Committing once on
    /// release creates one undoable edit; cancellation leaves the timeline alone.
    private func trackReorderGesture(_ track: Track) -> some Gesture {
        DragGesture(minimumDistance: 4, coordinateSpace: .named("timelineTrackHeaders"))
            .updating($trackDrag) { value, state, _ in
                let index = trackInsertionIndex(at: value.location, for: track, in: visibleTracks)
                state = TrackHeaderDrag(trackID: track.id, insertionIndex: index, translationY: value.translation.height)
            }
            .onEnded { value in
                let tracks = visibleTracks
                guard let destination = trackInsertionIndex(at: value.location, for: track, in: tracks),
                      let source = tracks.firstIndex(where: { $0.id == track.id }) else { return }
                var visibleIDs = tracks.map(\.id)
                visibleIDs.move(fromOffsets: IndexSet(integer: source), toOffset: destination)
                // Only the visible tracks trade places. Hidden tracks keep their slots.
                var order = visibleIDs.makeIterator()
                let ids = timeline.tracks.map { includesTrack($0) ? (order.next() ?? $0.id) : $0.id }
                guard ids != timeline.tracks.map(\.id) else { return }
                performEdit {
                    var reordered = timeline
                    try TimelineEditor.reorderTracks(&reordered, trackIDs: ids)
                    timeline = reordered
                }
            }
    }

    private func trackInsertionIndex(at point: CGPoint, for track: Track, in tracks: [Track]) -> Int? {
        // Undo the visual offset of a pinned row to read against its layout position.
        let y = point.y - pinnedOffset(track, in: tracks)
        guard point.x >= 0, point.x <= headerWidth, y >= 0 else { return nil }
        return min(tracks.count, max(0, Int(floor((y - rulerHeight + rowHeight / 2) / rowHeight))))
    }

    private var reorderAnimation: Animation? { reduceMotion ? nil : .snappy(duration: 0.2) }

    private var insertionAnimation: Animation? { reduceMotion ? nil : .easeOut(duration: 0.24) }

    private var insertionTransition: AnyTransition {
        .asymmetric(
            insertion: reduceMotion ? .identity : .opacity.combined(with: .offset(y: 6)),
            removal: .identity
        )
    }

    private func animatedTrackRow<Content: View>(
        _ track: Track, at index: Int, in layout: TimelineTrackLayout, @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(spacing: 0, content: content)
            .frame(height: rowHeight, alignment: .top)
            .modifier(TimelineTrackRowPosition(viewport: viewport,
                                              reorderOffset: trackRowOffset(at: index, in: layout),
                                              pinThreshold: layout.pinSlots[index].map { rulerHeight + CGFloat(index - $0) * rowHeight },
                                              isDragging: trackDrag?.trackID == track.id, reorderAnimation: reorderAnimation))
            .transition(insertionTransition)
    }

    /// How far a pinned row is lifted from its place to stay on screen. It
    /// stays put until the scroll would take it off the top, then rides along
    /// under the rows pinned above it — so the order still reads as it is.
    private func pinnedOffset(_ track: Track, in tracks: [Track]) -> CGFloat {
        guard track.isPinned, let index = tracks.firstIndex(where: { $0.id == track.id }) else { return 0 }
        let pinnedAbove = tracks[..<index].lazy.filter(\.isPinned).count
        return viewport.pinnedOffset(threshold: rulerHeight + CGFloat(index - pinnedAbove) * rowHeight)
    }

    private func trackRowOffset(at index: Int, in layout: TimelineTrackLayout) -> CGFloat {
        guard let drag = trackDrag, let source = layout.indicesByID[drag.trackID] else { return 0 }
        if index == source { return drag.translationY }
        guard let insertion = drag.insertionIndex else { return 0 }
        let destination = insertion > source ? insertion - 1 : insertion
        if index > source, index <= destination { return -rowHeight }
        if index >= destination, index < source { return rowHeight }
        return 0
    }

    // MARK: - Ruler

    private func ruler(duration: TimeInterval) -> some View {
        let step = rulerStep
        return ZStack(alignment: .topLeading) {
            Rectangle().fill(.quaternary.opacity(0.4))
            ForEach(Array(stride(from: 0.0, through: duration, by: step)), id: \.self) { t in
                VStack(alignment: .leading, spacing: 0) {
                    Text(Timecode.string(seconds: t, fps: timeline.fps).dropFirst(3))
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(.secondary)
                    Rectangle().fill(.secondary).frame(width: 1, height: 6)
                }
                .offset(x: CGFloat(t * pixelsPerSecond))
            }
        }
        .frame(height: rulerHeight)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    deselect()
                    playhead = timeline.quantized(max(0, value.location.x / pixelsPerSecond))
                }
        )
    }

    private var rulerStep: TimeInterval {
        let candidates: [TimeInterval] = [0.5, 1, 2, 5, 10, 15, 30, 60, 120, 300]
        return candidates.first { $0 * pixelsPerSecond >= 70 } ?? 600
    }

    // MARK: - Lanes

    private func lane(_ track: Track, width: CGFloat, selection: Set<UUID>, clipIDs: Set<UUID>) -> some View {
        ZStack(alignment: .topLeading) {
            Rectangle()
                .fill(laneColor(track.kind).opacity(track.isEnabled ? 1 : 0.55))
                .contentShape(Rectangle())
                .gesture(marqueeGesture(scrubs: true))
            ForEach(track.clips) { clip in
                clipView(clip, on: track, selection: selection)
                    .transition(insertionTransition)
            }
            .animation(insertionAnimation, value: clipIDs)
            TimelineModifierRegions(timeline: $timeline, track: track, pixelsPerSecond: pixelsPerSecond, laneHeight: laneHeight,
                                    selectedTransitionID: selectedTransitionID,
                                    onInspectEffects: { timelineFocused = true; onInspectEffects?($0) }, onInspectTransition: { timelineFocused = true; onInspectTransition?($0) },
                                    onError: { editError = $0 }, movedStarts: dragState.movedStarts, laneOffset: dragState.rowOffset)
            if modifierDropTrackID == track.id, let target = modifierDropTarget {
                modifierDropHighlight(target)
            }
        }
        .frame(width: width, height: laneHeight, alignment: .topLeading)
        // Clips previewing a lane change draw over the lanes they cross.
        .zIndex(dragState.rowOffset != 0 && track.clips.contains { dragState.movedStarts[$0.id] != nil } ? 1 : 0)
        .overlay(alignment: .topLeading) {
            if let dropTarget, dropTarget.trackID == track.id {
                if let dragPreviewItem {
                    dropGhost(dragPreviewItem, start: dropTarget.time, allowed: dragPreviewItem.canBePlaced(on: track.kind))
                } else {
                    Rectangle()
                        .fill(Color.accentColor.opacity(0.6))
                        .frame(width: 2, height: laneHeight)
                        .offset(x: CGFloat(dropTarget.time * pixelsPerSecond))
                }
            }
        }
        .onDrop(of: [.rxFootage, .videoModifier], delegate: FootageLaneDropDelegate(
            entered: { item in
                dragPreviewItem = item
                Task { await loadThumbnail(for: item.source) }
            },
            // The ghost always sits under the pointer on the hovered lane; a
            // lane that cannot hold the kind shows it as not allowed.
            hover: { point in
                if let point {
                    dropTarget = (track.id, landingTime(for: dragPreviewItem, at: point.x / pixelsPerSecond, on: track))
                } else {
                    dropTarget = nil
                }
            },
            accepts: { item in item.canBePlaced(on: track.kind) },
            drop: { item, point in
                dropTarget = nil
                dragPreviewItem = nil
                guard item.canBePlaced(on: track.kind) else { return }
                onDrop(item, track.id, landingTime(for: item, at: point.x / pixelsPerSecond, on: track))
            },
            modifier: ModifierLaneDropDelegate(target: { item, point in
                modifierDropTrackID = track.id
                modifierDropTarget = ModifierDropHitTesting.target(item: item, point: point, track: track, timeline: timeline, pixelsPerSecond: pixelsPerSecond)
                return modifierDropTarget != nil
            }, exited: { modifierDropTarget = nil; modifierDropTrackID = nil }, drop: { item, point in
                guard let target = ModifierDropHitTesting.target(item: item, point: point, track: track, timeline: timeline, pixelsPerSecond: pixelsPerSecond) else { return }
                performEdit {
                    switch target {
                    case .effect(let id):
                        try TimelineEditor.addEffect(&timeline, definitionID: item.definitionID, clipID: id)
                        onInspectEffects?(id)
                    case .transition(let attachment):
                        let id = try TimelineEditor.addTransition(&timeline, definitionID: item.definitionID, attachment: attachment)
                        onInspectTransition?(id)
                    }
                }
            })
        ))
    }

    @ViewBuilder
    private func modifierDropHighlight(_ target: ModifierDropTarget) -> some View {
        let range: Range<Double> = {
            switch target {
            case .effect(let id): return timeline.clip(id: id)?.range ?? 0..<0
            case .transition(let attachment):
                var candidate = timeline
                if let id = try? TimelineEditor.addTransition(&candidate, definitionID: "rx.cross-dissolve", attachment: attachment),
                   let item = candidate.transitions.first(where: { $0.id == id }), let range = item.range(in: candidate) { return range }
                return timeline.clip(id: attachment.clipIDs.first ?? UUID())?.range ?? 0..<0
            }
        }()
        let label: String = {
            switch target {
            case .effect: return "Add Effect"
            case .transition(.start): return "In"
            case .transition(.end): return "Out"
            case .transition(.between): return "Join"
            }
        }()
        RoundedRectangle(cornerRadius: 4).fill(.purple.opacity(0.45))
            .overlay(RoundedRectangle(cornerRadius: 4).stroke(.white, style: StrokeStyle(lineWidth: 2, dash: [4, 2])))
            .overlay(Text(label).font(.caption2.bold()).foregroundStyle(.white).fixedSize())
            .frame(width: max(24, (range.upperBound - range.lowerBound) * pixelsPerSecond), height: laneHeight - 6)
            .offset(x: range.lowerBound * pixelsPerSecond, y: 3)
            .allowsHitTesting(false)
    }

    /// Where footage would start from a pointer time: snapped to nearby clip
    /// edges and pushed past any clip already there.
    private func landingTime(for item: FootageDragItem?, at raw: TimeInterval, on track: Track) -> TimeInterval {
        let duration = item?.defaultClipDuration ?? FootageDragItem.defaultStillDuration
        return snappedDropTime(max(0, raw), duration: duration, on: track)
    }

    /// The clip as it will sit once dropped: its real length at the current
    /// zoom, its thumbnail, and the start and end timecodes it will get.
    private func dropGhost(_ item: FootageDragItem, start: TimeInterval, allowed: Bool) -> some View {
        let duration = item.defaultClipDuration
        let width = max(4, CGFloat(duration * pixelsPerSecond))
        let inset: CGFloat = 3
        let thumbnailHeight = clipThumbnailHeight(clipHeight: laneHeight - inset * 2, footerHeight: 14)
        let tint: Color = allowed ? .accentColor : .red
        let startLabel = Timecode.string(seconds: start, fps: timeline.fps)
        let endLabel = Timecode.string(seconds: start + duration, fps: timeline.fps)
        return ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 5)
                .fill((allowed ? item.source.kind.clipColor : Color.red).opacity(allowed ? 0.55 : 0.3))
            if let image = thumbnails[item.source.id] {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: max(0, min(width - 8, 70)), height: thumbnailHeight)
                    .clipShape(RoundedRectangle(cornerRadius: 3))
                    .padding(.leading, 4)
                    .padding(.top, clipTitleHeight)
                    .opacity(0.8)
            }
            Text(allowed ? item.source.displayName : placementHint(for: item.source.kind))
                .font(.caption2.weight(.medium))
                .foregroundStyle(.white)
                .lineLimit(1)
                .padding(.horizontal, 6)
                .padding(.top, 3)
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .background(alignment: .topLeading) {
                    Rectangle().fill(.black.opacity(0.35)).frame(height: clipTitleHeight)
                }
            HStack(spacing: 4) {
                Text(startLabel)
                if width > 150 {
                    Spacer(minLength: 0)
                    Text(endLabel)
                }
            }
            .font(.system(size: 9, weight: .semibold, design: .monospaced))
            .foregroundStyle(.white)
            .padding(.horizontal, 5)
            .padding(.bottom, 2)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
            RoundedRectangle(cornerRadius: 5)
                .strokeBorder(tint, style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
        }
        .frame(width: width, height: laneHeight - inset * 2)
        .clipped()
        .overlay(alignment: .topLeading) {
            // The end time sits past the clip when there is no room inside it.
            if width <= 150 {
                Text(endLabel)
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(tint)
                    .padding(.horizontal, 4)
                    .background(.background.opacity(0.85), in: RoundedRectangle(cornerRadius: 3))
                    .offset(x: width + 4, y: laneHeight - inset * 2 - 14)
                    .fixedSize()
            }
        }
        .offset(x: CGFloat(start * pixelsPerSecond), y: inset)
        .allowsHitTesting(false)
    }

    private func snappedDropTime(_ raw: TimeInterval, duration: TimeInterval, on track: Track) -> TimeInterval {
        let points = TimelineEditor.snapPoints(timeline)
        let snapped = TimelineEditor.snapped(max(0, raw), to: points, tolerance: snapTolerancePixels / pixelsPerSecond)
        return TimelineEditor.nextFreeStart(timeline, on: track.id, at: snapped, duration: duration) ?? snapped
    }

    private func laneColor(_ kind: TrackKind) -> Color {
        switch kind {
        case .video: return Color(nsColor: .controlBackgroundColor)
        case .audio: return Color(nsColor: .controlBackgroundColor).opacity(0.7)
        case .overlay: return Color(nsColor: .controlBackgroundColor).opacity(0.5)
        case .caption: return Color(nsColor: .controlBackgroundColor).opacity(0.4)
        case .zoom: return Color(nsColor: .controlBackgroundColor).opacity(0.45)
        }
    }

    // MARK: - Clips

    private func clipThumbnailHeight(clipHeight: CGFloat, footerHeight: CGFloat) -> CGFloat {
        // Keep pictures below the title and above the waveform or drop timecodes.
        min(clipHeight * 0.7, max(0, clipHeight - clipTitleHeight - footerHeight))
    }

    private func clipView(_ clip: Clip, on track: Track, selection: Set<UUID>) -> some View {
        let isSelected = selection.contains(clip.id)
        let isDragging = dragState.clipID == clip.id
        // A clip moving with the grabbed one previews at its shifted start.
        let movedStart = dragState.movedStarts[clip.id]
        let x = CGFloat((movedStart ?? (isDragging ? dragState.previewStart : clip.start)) * pixelsPerSecond)
        let width = max(4, CGFloat((isDragging ? dragState.previewDuration : clip.duration) * pixelsPerSecond))
        let inset: CGFloat = 3
        let y = inset + (movedStart == nil ? 0 : CGFloat(dragState.rowOffset) * (laneHeight + 1))
        let displayedClip = isDragging ? (dragState.previewClip ?? clip) : clip
        let showsSpeed = TimelineClipInteraction.showsSpeedOverlay(for: clip) || (isDragging && dragState.mode.isRetiming)
        let waveformHeight = TimelineClipInteraction.waveformHeight(for: clip.source.kind)
        let thumbnailHeight = clipThumbnailHeight(clipHeight: laneHeight - inset * 2, footerHeight: waveformHeight)
        let waveformTop: CGFloat? = waveformHeight > 0 ? laneHeight - inset * 2 - waveformHeight : nil
        let adjustingVolume = isDragging && dragState.mode == .volume
        let volumeLit = adjustingVolume || hoveredVolumeClipID == clip.id
        // A clip on a disabled lane is left out of the render as surely as one
        // turned off itself, so both read the same way.
        let renders = clip.isEnabled && track.isEnabled
        let isRecordingLane = clip.recording != nil || clip.recordingShortcuts != nil

        return ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 5)
                .fill(clip.source.kind.clipColor.opacity(isSelected ? 1 : 0.85))
            if let settings = clip.recordingZoom {
                // Every zoom clip of a recording shares one source, so there is
                // no per-clip picture to fetch: its scale is what distinguishes it.
                zoomClipBadge(settings, width: width, height: thumbnailHeight)
                    .padding(.horizontal, 2)
                    .padding(.top, clipTitleHeight)
            } else {
                // The poster is keyed on the source alone and never redrawn for a
                // new revision, so recording lanes — whose picture is generated
                // from presentation data — take the filmstrip only.
                if isRecordingLane == false, linkedSourceBadges[clip.source.id] == nil, let image = thumbnails[clip.source.id] {
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: max(0, min(width - 8, 70)), height: thumbnailHeight)
                        .clipShape(RoundedRectangle(cornerRadius: 3))
                        .padding(.leading, 4)
                        .padding(.top, clipTitleHeight)
                }
                if let resolver {
                    TimelineClipFilmstrip(clip: displayedClip, resolver: resolver, revision: previewRevision,
                                          width: max(1, width - 4), height: thumbnailHeight)
                        .padding(.horizontal, 2)
                        .clipShape(RoundedRectangle(cornerRadius: 3))
                        .padding(.top, clipTitleHeight)
                }
            }
            if clip.source.kind.hasAudio, let resolver {
                ClipWaveformView(
                    source: clip.source,
                    resolver: resolver,
                    inPoint: displayedClip.inPoint,
                    duration: displayedClip.duration,
                    playbackRate: displayedClip.playbackRate,
                    isReversed: clip.isReversed,
                    volume: track.isMuted || !clip.isEnabled ? 0 : (adjustingVolume ? dragState.previewVolume ?? clip.volume : clip.volume)
                )
                .frame(height: waveformHeight)
                .overlay(alignment: .top) {
                    // A level line marks the strip as the volume control.
                    Rectangle()
                        .fill(.white.opacity(volumeLit ? 0.9 : 0))
                        .frame(height: 1)
                }
                .frame(maxHeight: .infinity, alignment: .bottom)
                .clipShape(RoundedRectangle(cornerRadius: 5))
                .allowsHitTesting(false)
            }
            VStack(spacing: 0) {
                if showsSpeed { speedOverlay(displayedClip, width: width) }
                clipTitle(clip, width: width)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .padding(.horizontal, 6)
                    .padding(.top, 2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .frame(height: clipTitleHeight, alignment: .top)
                    .background(.black.opacity(0.35))
                    // The clip's own box is offset inside its lane and reports
                    // the lane's bounds to accessibility; the title is the one
                    // element over the clip a test can address and click.
                    .accessibilityIdentifier("timeline.clip.name.\(clip.id.uuidString)")
                Spacer(minLength: 0)
            }
            .clipShape(RoundedRectangle(cornerRadius: 5))
            RoundedRectangle(cornerRadius: 5)
                .strokeBorder(isSelected ? Color.white : Color.black.opacity(0.25),
                              style: StrokeStyle(lineWidth: isSelected ? 2 : 1, dash: renders ? [] : [4, 3]))
        }
        .frame(width: width, height: laneHeight - inset * 2)
        .saturation(renders ? 1 : 0)
        .opacity(renders ? 1 : 0.55)
        // The badge sits outside the dimming so it stays readable on a clip
        // that is off, which is the one time it is drawn.
        .overlay(alignment: .topTrailing) {
            if !renders {
                Image(systemName: "eye.slash.fill")
                    .font(.system(size: 9))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 4)
                    .padding(.top, 2)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .contentShape(Rectangle())
        // The readout is an overlay, not a layer of the stack: it keeps its
        // own width on a clip too short to hold it, and a layer that wide
        // would stretch the stack — and with it the clip's own box — past
        // the picture rail and handles, which stay at the clip's real width.
        // The volume readout sits above the waveform being dragged.
        .overlay(alignment: adjustingVolume ? .topTrailing : dragState.mode.isLeading ? .bottomLeading : .bottomTrailing) {
            if isDragging { dragReadout() }
        }
        .overlay {
            if tool == .select, clip.source.capabilities.contains(.duration) {
                HStack(spacing: 0) {
                    trimHandle(clip, leading: true, width: width)
                    Spacer(minLength: 0)
                    trimHandle(clip, leading: false, width: width)
                }
                .allowsHitTesting(false)
            }
        }
        .pointerStyle(clipPointer(clip))
        .onContinuousHover { phase in
            switch phase {
            case .active(let location):
                guard !isPlaying else { return }
                let mode = TimelineClipInteraction.mode(at: location.x, y: location.y, width: width, capabilities: clip.source.capabilities, tool: tool, showsSpeedOverlay: showsSpeed, waveformTop: waveformTop)
                let retimeHandle = mode?.isRetiming == true
                    ? TrimHandleID(clipID: clip.id, leading: mode == .retimeLeading) : nil
                let trimHandle = mode == .trimLeading || mode == .trimTrailing
                    ? TrimHandleID(clipID: clip.id, leading: mode == .trimLeading) : nil
                let volumeClipID = mode == .volume ? clip.id : nil
                if hoveredRetimeHandle != retimeHandle { hoveredRetimeHandle = retimeHandle }
                if hoveredHandle != trimHandle { hoveredHandle = trimHandle }
                if hoveredVolumeClipID != volumeClipID { hoveredVolumeClipID = volumeClipID }
            case .ended:
                if hoveredHandle?.clipID == clip.id { hoveredHandle = nil }
                if hoveredRetimeHandle?.clipID == clip.id { hoveredRetimeHandle = nil }
                if hoveredVolumeClipID == clip.id { hoveredVolumeClipID = nil }
            }
        }
        .onTapGesture { location in
            timelineFocused = true
            let time = timeline.quantized(min(max(0, clip.start + location.x / pixelsPerSecond), clip.end))
            if tool == .blade {
                if clip.source.capabilities.contains(.cut) { split(clip, at: time) }
            } else if Self.isAdditiveSelection {
                let group = linkedSelection(for: clip)
                let selection = visibleSelection
                selectedClipIDs = selection.contains(clip.id) ? selection.subtracting(group) : selection.union(group)
                primaryClipID = nil
            } else {
                select(clip)
                playhead = time
            }
        }
        .simultaneousGesture(
            SpatialTapGesture(count: 2).onEnded { value in
                let mode = TimelineClipInteraction.mode(
                    at: value.location.x, y: value.location.y, width: width,
                    capabilities: clip.source.capabilities, tool: tool, showsSpeedOverlay: showsSpeed, waveformTop: waveformTop
                )
                switch mode {
                case .retimeTrailing:
                    performEdit { try TimelineEditor.changeSpeed(&timeline, clipID: clip.id, rate: 1) }
                case .volume:
                    // Double-clicking the waveform restores 100%, like the speed strip.
                    performEdit { try TimelineEditor.update(&timeline, clipID: clip.id) { $0.volume = 1 } }
                case .move, nil:
                    // The clip body: open what it contains.
                    if tool != .blade { onOpenClip?(clip) }
                default:
                    break
                }
            }
        )
        .gesture(clipGesture(clip, on: track, width: width, waveformTop: waveformTop))
        .offset(x: x, y: y)
        // The clip being edited draws above its neighbours and the transition
        // chips so its readout stays visible at a shared edge.
        .zIndex(isDragging ? 2 : 0)
        .contextMenu {
            // Destructive items act on the whole selection when this clip is part of it.
            let targets = isSelected ? selection : [clip.id]
            let canUnlink = clip.linkGroupID != nil || (targets.count > 1 && timeline.tracks.contains { track in
                track.clips.contains { $0.linkGroupID != nil && targets.contains($0.id) }
            })
            Button("Link Clips") { performEdit { _ = try TimelineEditor.link(&timeline, clipIDs: targets) } }.disabled(targets.count < 2)
            Button("Unlink Clips") { performEdit { TimelineEditor.unlink(&timeline, clipIDs: targets) } }.disabled(!canUnlink)
            Divider()
            Button("Split at Playhead") { split(clip, at: playhead) }
                .disabled(!clip.source.capabilities.contains(.cut) || !(clip.start < playhead && playhead < clip.end))
            Button("Change Speed…") { selectedClipIDs = [clip.id]; speedClipID = clip.id }
                .disabled(!clip.source.capabilities.contains(.speed))
            Button(clip.isReversed ? "Play Forward" : "Reverse") { performEdit { try TimelineEditor.reverse(&timeline, clipID: clip.id) } }
                .disabled(!clip.source.capabilities.contains(.reverse))
            let enabling = targets.count == 1 ? !clip.isEnabled : enables(targets)
            Button(enabling
                   ? (targets.count > 1 ? "Enable \(targets.count) Clips" : "Enable")
                   : (targets.count > 1 ? "Disable \(targets.count) Clips" : "Disable")) {
                performEdit { try TimelineEditor.setEnabled(&timeline, clipIDs: targets, isEnabled: enabling) }
            }
            // The host's items are resolved in a child view's body rather than
            // here: this builder runs for every clip on every timeline render
            // (each skim frame included), and the host answers with model
            // fetches. A child body is only evaluated when the menu is.
            if alignment != nil || clipMenuItems != nil {
                ClipHostMenuSection(
                    clip: clip,
                    timeline: timeline,
                    alignment: alignment,
                    clipMenuItems: clipMenuItems,
                    align: { target in
                        performEdit { try TimelineEditor.align(&timeline, clipID: clip.id, with: target) }
                    }
                )
            }
            Button(targets.count > 1 ? "Delete \(targets.count) Clips" : "Delete", role: .destructive) { delete(targets) }
            Button(targets.count > 1 ? "Ripple Delete \(targets.count) Clips" : "Ripple Delete", role: .destructive) {
                performEdit { try TimelineEditor.rippleDelete(&timeline, clipIDs: targets) }
                selectedClipIDs.subtract(targets)
            }
        }
        .task(id: clip.source.id) {
            guard linkedSourceBadges[clip.source.id] == nil else { return }
            if !isRecordingLane { await loadThumbnail(for: clip.source) }
            await loadSourceDuration(for: clip)
        }
        .help("\(clip.source.displayName) · \(Timecode.string(seconds: clip.duration, fps: timeline.fps))")
    }

    @ViewBuilder
    private func clipTitle(_ clip: Clip, width: CGFloat) -> some View {
        if let badge = linkedSourceBadges[clip.source.id] {
            HStack(spacing: 4) {
                HStack(spacing: 2) {
                    Image(systemName: "cube.fill")
                    if width >= 100 { Text(badge) }
                }
                .font(.system(size: 9, weight: .semibold))
                .padding(.horizontal, 3)
                .background(.orange, in: RoundedRectangle(cornerRadius: 3))
                .foregroundStyle(.black)
                Text(clip.source.displayName)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(badge), \(clip.source.displayName)")
        } else {
            Text(clip.source.displayName)
        }
    }

    /// A zoom clip shows what it does: how far it zooms, and the ramp in and
    /// out that `RecordingClipPresentation.zoom(at:)` eases through.
    private func zoomClipBadge(_ settings: RecordingZoomSettings, width: CGFloat, height: CGFloat) -> some View {
        let ramp = min(width / 3, 14)
        return ZStack {
            RoundedRectangle(cornerRadius: 3).fill(.black.opacity(0.25))
            Path { path in
                path.move(to: CGPoint(x: 0, y: height))
                path.addLine(to: CGPoint(x: ramp, y: 2))
                path.addLine(to: CGPoint(x: max(ramp, width - ramp), y: 2))
                path.addLine(to: CGPoint(x: width, y: height))
            }
            .stroke(.white.opacity(0.5), lineWidth: 1)
            if width > 44 {
                Label(String(format: "%.1f×", settings.scale), systemImage: "plus.magnifyingglass")
                    .font(.caption2).foregroundStyle(.white.opacity(0.9)).labelStyle(.titleAndIcon)
            }
        }
        .frame(width: max(1, width - 4), height: height)
        .clipShape(RoundedRectangle(cornerRadius: 3))
    }

    /// The amber strip represents the same source range, stretched to its
    /// current timeline duration. Only its ends retime; lower edges still trim.
    private func speedOverlay(_ clip: Clip, width: CGFloat) -> some View {
        HStack(spacing: 0) {
            speedHandle(clip, leading: true, width: width)
            Text("\((clip.playbackRate * 100).formatted(.number.precision(.fractionLength(0...2))))%")
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .lineLimit(1)
                .frame(maxWidth: .infinity)
                .clipped()
            speedHandle(clip, leading: false, width: width)
        }
        .foregroundStyle(.black.opacity(0.9))
        .frame(width: width, height: TimelineClipInteraction.speedOverlayHeight)
        .background(Color.orange.opacity(0.95))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Speed \((clip.playbackRate * 100).formatted()) percent")
        .accessibilityIdentifier("timeline.clip.speed.\(clip.id)")
        .help("Drag either end to change speed. Double-click the right end to restore 100%.")
    }

    private func speedHandle(_ clip: Clip, leading: Bool, width: CGFloat) -> some View {
        let hovered = hoveredRetimeHandle == TrimHandleID(clipID: clip.id, leading: leading)
        let active = dragState.clipID == clip.id && dragState.mode == (leading ? .retimeLeading : .retimeTrailing)
        return RoundedRectangle(cornerRadius: 1)
            .fill(.black.opacity(0.6))
            .frame(width: 2, height: 10)
            .frame(width: TimelineClipInteraction.handleWidth(for: width), height: TimelineClipInteraction.speedOverlayHeight)
            .background(.white.opacity(hovered || active ? 0.4 : 0.15))
    }

    /// The length and edge times of the clip being moved or trimmed.
    private func dragReadout() -> some View {
        let start = dragState.previewStart
        let end = start + dragState.previewDuration
        let text: String
        switch dragState.mode {
        case .volume:
            text = "Volume \(Int(((dragState.previewVolume ?? 1) * 100).rounded()))%"
        case .move:
            text = "\(Timecode.string(seconds: start, fps: timeline.fps)) – \(Timecode.string(seconds: end, fps: timeline.fps))"
        default:
            text = "\(Timecode.string(seconds: dragState.previewDuration, fps: timeline.fps)) · \(Timecode.string(seconds: dragState.mode.isLeading ? start : end, fps: timeline.fps))"
        }
        return Text(text)
            .font(.system(size: 9, weight: .semibold, design: .monospaced))
            .foregroundStyle(.white)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 3))
            .padding(3)
            .allowsHitTesting(false)
    }

    /// Which lanes take a kind, for the not-allowed ghost.
    private func placementHint(for kind: SourceKind) -> String {
        let names = TrackKind.allCases.filter { $0.accepts(kind) }.map { kind -> String in
            switch kind {
            case .video: return "video"
            case .audio: return "audio"
            case .overlay: return "overlay"
            case .caption: return "caption"
            case .zoom: return "zoom"
            }
        }
        return "Drop on \(names.joined(separator: " or ")) track"
    }

    /// A grab zone on each end of a clip. The pointer becomes a resize arrow
    /// as it nears the edge, and the edge lights up so the zone is visible.
    private func trimHandle(_ clip: Clip, leading: Bool, width: CGFloat) -> some View {
        let id = TrimHandleID(clipID: clip.id, leading: leading)
        let active = dragState.clipID == clip.id && dragState.mode == (leading ? .trimLeading : .trimTrailing)
        let lit = active || hoveredHandle == id
        return Rectangle()
            .fill(Color.white.opacity(lit ? 0.22 : 0.001))
            .frame(width: TimelineClipInteraction.handleWidth(for: width))
            .overlay(alignment: leading ? .leading : .trailing) {
                RoundedRectangle(cornerRadius: 1)
                    .fill(.white)
                    .frame(width: 2, height: laneHeight * 0.45)
                    .padding(.horizontal, 1)
                    .opacity(lit ? 1 : 0)
            }
    }

    private func clipPointer(_ clip: Clip) -> PointerStyle {
        if tool == .blade {
            return clip.source.capabilities.contains(.cut)
                ? .image(Image(systemName: "scissors"), hotSpot: .center) : .image(Image(systemName: "nosign"), hotSpot: .center)
        }
        if let handle = hoveredRetimeHandle, handle.clipID == clip.id {
            return .frameResize(position: handle.leading ? .leading : .trailing)
        }
        if let handle = hoveredHandle, handle.clipID == clip.id {
            return .frameResize(position: handle.leading ? .leading : .trailing)
        }
        if hoveredVolumeClipID == clip.id || (dragState.clipID == clip.id && dragState.mode == .volume) {
            return .rowResize
        }
        return clip.source.capabilities.contains(.drag)
            ? (dragState.clipID == clip.id ? .grabActive : .grabIdle) : .default
    }

    /// A single gesture chooses an edge or body at mouse-down. A fixed canvas
    /// coordinate space keeps the trailing edge from drifting as its width changes.
    private func clipGesture(_ clip: Clip, on track: Track, width: CGFloat, waveformTop: CGFloat?) -> some Gesture {
        DragGesture(minimumDistance: 2, coordinateSpace: .named("timelineCanvas"))
            .updating($clipDragActive) { _, active, _ in active = true }
            .onChanged { value in
                guard !dragState.cancelled else { return }
                if dragState.clipID == nil {
                    let tracks = visibleTracks
                    guard let trackIndex = tracks.firstIndex(where: { $0.id == track.id }) else { return }
                    let localX = value.startLocation.x - clip.start * pixelsPerSecond
                    let localY = value.startLocation.y - rulerHeight - CGFloat(trackIndex) * (laneHeight + 1)
                        - pinnedOffset(track, in: tracks) - 3
                    guard let mode = TimelineClipInteraction.mode(at: localX, y: localY, width: width, capabilities: clip.source.capabilities, tool: tool,
                                                                  showsSpeedOverlay: TimelineClipInteraction.showsSpeedOverlay(for: clip), waveformTop: waveformTop) else { return }
                    dragState = ClipDragState(clip: clip, trackID: track.id, mode: mode, base: timeline)
                    timelineFocused = true
                    if mode == .move {
                        // Grabbing a selected clip drags the whole selection along;
                        // clips that cannot be dragged stay where they are.
                        let selection = visibleSelection
                        let linkedSelection = timeline.linkedClipIDs(selection.contains(clip.id) ? selection : select(clip))
                        let moving = timeline.allClips.filter { linkedSelection.contains($0.id) && $0.source.capabilities.contains(.drag) }
                        dragState.groupIDs = Set(moving.map(\.id))
                        dragState.movedStarts = Dictionary(uniqueKeysWithValues: moving.map { ($0.id, $0.start) })
                    }
                }
                guard dragState.clipID == clip.id, var preview = dragState.base,
                      let clip = preview.clip(id: clip.id) else { return }
                let delta = value.translation.width / pixelsPerSecond
                let natural = naturalDuration(of: clip)
                do {
                    switch dragState.mode {
                    case .trimLeading:
                        try TimelineEditor.trimLeading(&preview, clipID: clip.id, by: snap(clip.start + delta, excluding: clip.id) - clip.start, sourceDuration: natural)
                    case .trimTrailing:
                        try TimelineEditor.trimTrailing(&preview, clipID: clip.id, by: snap(clip.end + delta, excluding: clip.id) - clip.end, sourceDuration: natural)
                    case .retimeLeading:
                        let start = min(clip.end - preview.frameDuration, max(0, snap(clip.start + delta, excluding: clip.id)))
                        try TimelineEditor.retime(&preview, clipID: clip.id, duration: clip.end - start, anchor: .end)
                    case .retimeTrailing:
                        let end = max(clip.start + preview.frameDuration, snap(clip.end + delta, excluding: clip.id))
                        try TimelineEditor.retime(&preview, clipID: clip.id, duration: end - clip.start)
                    case .move:
                        // The group changes lane only when every clip fits its new lane.
                        let rowOffset = Int((value.translation.height / (laneHeight + 1)).rounded())
                        let laneOffset = moveLaneOffset(for: dragState.groupIDs, from: track.id, by: rowOffset)
                        let moveDelta = snap(clip.start + delta, excluding: dragState.groupIDs) - clip.start
                        try TimelineEditor.move(&preview, clipIDs: dragState.groupIDs, by: moveDelta, laneOffset: laneOffset)
                        dragState.rowOffset = laneOffset == 0 ? 0 : rowOffset
                        for id in dragState.groupIDs {
                            if let moved = preview.clip(id: id) { dragState.movedStarts[id] = moved.start }
                        }
                    case .volume:
                        let volume = TimelineClipInteraction.volume(from: clip.volume, translation: value.translation.height)
                        try TimelineEditor.update(&preview, clipID: clip.id) { $0.volume = volume }
                        dragState.previewVolume = volume
                    }
                    dragState.rejection = nil
                    if let updated = preview.clip(id: clip.id) {
                        dragState.draft = preview
                        dragState.previewClip = updated
                        dragState.previewStart = updated.start
                        dragState.previewDuration = updated.duration
                    }
                } catch let error as ModifierEditError {
                    dragState.rejection = error.localizedDescription
                } catch { /* Keep the last valid preview at source bounds or neighbours. */ }
            }
            .onEnded { _ in
                if let rejection = dragState.rejection { editError = rejection }
                guard let (base, draft) = dragState.finish(clipID: clip.id), base.id == timeline.id else { return }
                if let onCommitClipDrag {
                    onCommitClipDrag(base, draft)
                } else if base == timeline {
                    timeline = draft
                } else {
                    editError = String(localized: "The timeline changed while dragging. Try the edit again.")
                }
            }
    }

    /// Converts a drag across visible rows to the same shift across the full track list.
    private func moveLaneOffset(for clipIDs: Set<UUID>, from trackID: UUID, by rows: Int) -> Int {
        guard rows != 0 else { return 0 }
        let timeline = canvasTimeline
        var offset = rows
        if includedTrackTypes != nil {
            let tracks = timeline.tracks
            let visibleIndices = tracks.indices.filter { includesTrack(tracks[$0]) }
            guard let source = visibleIndices.firstIndex(where: { tracks[$0].id == trackID }),
                  visibleIndices.indices.contains(source + rows) else { return 0 }
            offset = visibleIndices[source + rows] - visibleIndices[source]
            for index in tracks.indices where tracks[index].clips.contains(where: { clipIDs.contains($0.id) }) {
                guard let row = visibleIndices.firstIndex(of: index), visibleIndices.indices.contains(row + rows),
                      visibleIndices[row + rows] == index + offset else { return 0 }
            }
        }
        return TimelineEditor.canShiftLanes(timeline, clipIDs: clipIDs, by: offset) ? offset : 0
    }

    private func naturalDuration(of clip: Clip) -> TimeInterval? {
        if linkedSourceBadges[clip.source.id] != nil { return clip.sourceDuration }
        return sourceDurations[clip.source.id] ?? clip.sourceDuration
    }

    private func loadSourceDuration(for clip: Clip) async {
        guard !clip.source.kind.isTimeless, sourceDurations[clip.source.id] == nil, let resolver else { return }
        guard let media = try? await resolver.resolve(clip.source), !Task.isCancelled else { return }
        switch media {
        case .file(let url, let duration, _):
            if let duration, duration > 0 { sourceDurations[clip.source.id] = duration }
            else { sourceDurations[clip.source.id] = await MediaDurationCache.duration(of: url) }
        case .captions(let cues): sourceDurations[clip.source.id] = cues.map(\.end).max()
        }
    }

    private func snap(_ time: TimeInterval, excluding clipID: UUID) -> TimeInterval {
        snap(time, excluding: [clipID])
    }

    private func snap(_ time: TimeInterval, excluding clipIDs: Set<UUID>) -> TimeInterval {
        let timeline = canvasTimeline
        var points = TimelineEditor.snapPoints(timeline, excluding: clipIDs)
        points.append(playhead)
        return timeline.quantized(TimelineEditor.snapped(time, to: points, tolerance: snapTolerancePixels / pixelsPerSecond))
    }

    private func split(_ clip: Clip, at time: TimeInterval) {
        performEdit {
            if let right = try TimelineEditor.split(&timeline, clipID: clip.id, at: time) {
                selectedClipIDs = [right]
            }
        }
    }

    /// Removes the clips in one edit so a single undo brings them all back.
    private func delete(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        if let onDeleteClips {
            onDeleteClips(ids)
        } else {
            TimelineEditor.remove(&timeline, clipIDs: ids)
        }
        selectedClipIDs.subtract(ids)
    }

    private func deleteSelection() {
        if let selectedTransitionID, isTransitionVisible(selectedTransitionID) {
            TimelineEditor.removeTransition(&timeline, id: selectedTransitionID)
        } else { delete(visibleSelection) }
    }

    /// Selects every clip on the visible lanes. Selection never mutates the timeline,
    /// so there is nothing to undo.
    private func selectAllClips() {
        let ids = Set(visibleTracks.lazy.flatMap(\.clips).map(\.id))
        guard !ids.isEmpty else { return }
        timelineFocused = true
        selectedClipIDs = ids
        primaryClipID = nil
    }

    /// Command or shift held: clicks and marquees add to the selection.
    private static var isAdditiveSelection: Bool {
        !NSEvent.modifierFlags.intersection([.command, .shift]).isEmpty
    }

    /// Option held: a click takes the clip alone, leaving the clips linked to
    /// it out of the selection.
    private static var isLinkOverride: Bool {
        NSEvent.modifierFlags.contains(.option)
    }

    // MARK: - Marquee selection

    /// A press on empty lane space. A click sets the playhead (and scrubs
    /// while the pointer stays put); once it travels past the threshold it
    /// sweeps a selection rectangle instead and the playhead stops moving.
    private func marqueeGesture(scrubs: Bool) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .named("timelineCanvas"))
            .onChanged { value in
                if marquee == nil {
                    let additive = Self.isAdditiveSelection
                    marquee = MarqueeSelection(origin: value.startLocation, current: value.location, base: additive ? visibleSelection : [])
                    if additive { timelineFocused = true } else { deselect() }
                }
                guard var current = marquee else { return }
                current.current = value.location
                if !current.isActive,
                   max(abs(value.translation.width), abs(value.translation.height)) >= TimelineClipInteraction.marqueeThreshold {
                    current.isActive = true
                }
                if current.isActive {
                    selectedClipIDs = visibleClipIDs(from: timeline.editLinkedClipIDs(current.base.union(clipIDs(in: current.rect))))
                    primaryClipID = nil
                } else if scrubs, current.base.isEmpty {
                    playhead = timeline.quantized(max(0, value.location.x / pixelsPerSecond))
                }
                marquee = current
            }
            .onEnded { _ in marquee = nil }
    }

    /// The clips a rectangle in canvas coordinates touches.
    private func clipIDs(in rect: CGRect) -> Set<UUID> {
        var visibleTimeline = timeline
        visibleTimeline.tracks = visibleTracks
        guard let lanes = TimelineClipInteraction.laneRange(
            minY: rect.minY, maxY: rect.maxY, rulerHeight: rulerHeight, laneHeight: laneHeight, laneCount: visibleTimeline.tracks.count
        ) else { return [] }
        let range = max(0, rect.minX / pixelsPerSecond)...max(0, rect.maxX / pixelsPerSecond)
        return TimelineEditor.clipIDs(visibleTimeline, intersecting: range, trackIndices: lanes)
    }

    @ViewBuilder
    private var marqueeOverlay: some View {
        if let marquee, marquee.isActive {
            let rect = marquee.rect
            Rectangle()
                .fill(Color.blue.opacity(0.18))
                .overlay(Rectangle().strokeBorder(Color.blue.opacity(0.8), lineWidth: 1))
                .frame(width: max(1, rect.width), height: max(1, rect.height))
                .offset(x: rect.minX, y: rect.minY)
                .allowsHitTesting(false)
                .accessibilityIdentifier("timeline.marquee")
        }
    }

    private func loadThumbnail(for source: ClipSource) async {
        // A drag preview of a linked movie must read the current version.
        if linkedSourceBadges[source.id] != nil { thumbnails[source.id] = nil }
        guard thumbnails[source.id] == nil, let resolver, source.kind != .audio, source.kind != .captions, source.kind != .zoom else { return }
        if let image = await resolver.thumbnail(for: source, at: 0.5) {
            thumbnails[source.id] = image
        }
    }

    // MARK: - Playhead

    private func playheadLine(height: CGFloat) -> some View {
        Color.clear
            .frame(width: 14, height: rulerHeight)
            .contentShape(Rectangle())
            .overlay(alignment: .top) {
                Rectangle().fill(Color.red).frame(width: 1.5, height: height).allowsHitTesting(false)
            }
            .overlay(alignment: .top) {
                Triangle().fill(Color.red).frame(width: 10, height: 7).offset(y: -1)
            }
            .offset(x: CGFloat(playhead * pixelsPerSecond) - 7)
            .gesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .named("timelineCanvas"))
                    .onChanged { value in
                        deselect()
                        playhead = timeline.quantized(max(0, value.location.x / pixelsPerSecond))
                    }
            )
    }
}

/// The skimmer observes pointer changes independently of the track rows.
private struct TimelineHoverIndicator: View {
    let viewport: TimelineViewportState
    let playhead: TimeInterval
    let fps: Int
    let pixelsPerSecond: Double
    let height: CGFloat

    var body: some View {
        if let time = viewport.hoverTime, time != playhead {
            let x = time * pixelsPerSecond
            Rectangle()
                .fill(Color.gray.opacity(0.7))
                .frame(width: 1, height: height)
                .offset(x: x)
                .allowsHitTesting(false)
            Text(Timecode.string(seconds: time, fps: fps))
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(.white)
                .padding(.horizontal, 4)
                .padding(.vertical, 1)
                .background(Color.gray, in: RoundedRectangle(cornerRadius: 3))
                .offset(x: x + 4, y: 2)
                .allowsHitTesting(false)
        }
    }
}

private struct TimelineVerticalViewport: Equatable {
    let offset: CGFloat
    let window: TimelineRowWindow
}

/// The visible slice of the lanes: how far they are scrolled and how wide
/// the scroll view is.
struct TimelineViewport: Equatable {
    var offsetX: CGFloat = 0
    var width: CGFloat = 0

    /// The horizontal scroll offset that keeps `playhead` at the same screen
    /// x after the zoom changes from `previous` to `current` pixels per
    /// second. If the playhead is not visible the viewport centre is the
    /// anchor instead. Never negative; the scroll view clamps the far end.
    static func scrollOffset(
        keeping playhead: TimeInterval,
        from previous: Double,
        to current: Double,
        offsetX: CGFloat,
        viewportWidth: CGFloat
    ) -> CGFloat {
        let playheadX = CGFloat(playhead * previous) - offsetX
        let anchorX: CGFloat
        let anchorTime: TimeInterval
        if playheadX >= 0, playheadX <= viewportWidth {
            anchorX = playheadX
            anchorTime = playhead
        } else {
            anchorX = viewportWidth / 2
            anchorTime = Double(offsetX + anchorX) / previous
        }
        return max(0, CGFloat(anchorTime * current) - anchorX)
    }
}

/// Reports the pointer while footage hovers a lane and decodes the payload
/// on release. `DropInfo.location` is in the lane's own coordinates, so the
/// drop time is simply x over the zoom.
private struct FootageLaneDropDelegate: DropDelegate {
    /// The payload, decoded as soon as the drag enters the lane.
    let entered: (FootageDragItem) -> Void
    let hover: (CGPoint?) -> Void
    /// Whether the lane can hold the item; false shows the forbidden cursor.
    let accepts: (FootageDragItem) -> Bool
    let drop: (FootageDragItem, CGPoint) -> Void
    let modifier: ModifierLaneDropDelegate

    func validateDrop(info: DropInfo) -> Bool {
        info.hasItemsConforming(to: [.rxFootage, .videoModifier])
    }

    func dropEntered(info: DropInfo) {
        if info.hasItemsConforming(to: [.videoModifier]) { modifier.dropEntered(info: info); return }
        hover(info.location)
        if let item = FootageDragSession.shared.item {
            entered(item)
            return
        }
        guard let provider = info.itemProviders(for: [.rxFootage]).first else { return }
        let entered = entered
        Task { @MainActor in
            if let item = await provider.footageItem() { entered(item) }
        }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        if info.hasItemsConforming(to: [.videoModifier]) { return modifier.dropUpdated(info: info) }
        hover(info.location)
        if let item = FootageDragSession.shared.item, !accepts(item) {
            return DropProposal(operation: .forbidden)
        }
        return DropProposal(operation: .copy)
    }

    func dropExited(info: DropInfo) {
        if info.hasItemsConforming(to: [.videoModifier]) { modifier.dropExited(info: info); return }
        hover(nil)
    }

    func performDrop(info: DropInfo) -> Bool {
        if info.hasItemsConforming(to: [.videoModifier]) { return modifier.performDrop(info: info) }
        let location = info.location
        if let item = FootageDragSession.shared.item {
            FootageDragSession.shared.end()
            drop(item, location)
            return true
        }
        guard let provider = info.itemProviders(for: [.rxFootage]).first else {
            hover(nil)
            return false
        }
        let drop = drop
        Task { @MainActor in
            guard let item = await provider.footageItem() else { return }
            drop(item, location)
        }
        return true
    }
}

private extension NSItemProvider {
    func footageItem() async -> FootageDragItem? {
        await withCheckedContinuation { continuation in
            _ = loadTransferable(type: FootageDragItem.self) { result in
                continuation.resume(returning: try? result.get())
            }
        }
    }
}

private struct TrimHandleID: Hashable {
    let clipID: UUID
    let leading: Bool
}

struct ClipDragState {
    typealias Mode = TimelineClipInteraction.Mode
    /// The clip under the pointer.
    var clipID: UUID?
    var trackID: UUID?
    var mode: Mode = .move
    private(set) var base: Timeline?
    var draft: Timeline?
    private(set) var cancelled = false
    var previewStart: TimeInterval = 0
    var previewDuration: TimeInterval = 0
    var previewClip: Clip?
    /// The volume a `.volume` drag currently previews.
    var previewVolume: Float?
    var rejection: String?
    /// Every clip moving with the grabbed one (the selection), for `.move`.
    var groupIDs: Set<UUID> = []
    /// Where each moving clip currently previews.
    var movedStarts: [UUID: TimeInterval] = [:]
    /// The shift on screen, where hidden lanes take up no space.
    var rowOffset: Int = 0

    init() {}

    init(clip: Clip, trackID: UUID, mode: Mode, base: Timeline) {
        self.clipID = clip.id
        self.trackID = trackID
        self.mode = mode
        self.base = base
        self.previewStart = clip.start
        self.previewDuration = clip.duration
    }

    /// A remote reorder must not move the lane under the pointer while the
    /// draft still targets the original lane. Release reveals the live rows.
    func canvasTimeline(current: Timeline) -> Timeline {
        guard let base, base.id == current.id else { return current }
        return base
    }

    mutating func cancel() {
        self = ClipDragState()
        // Do not begin a new drag if the mouse moves before it is released.
        cancelled = true
    }

    mutating func finish(clipID: UUID) -> (Timeline, Timeline)? {
        defer { self = ClipDragState() }
        guard self.clipID == clipID, rejection == nil, let base, let draft, base != draft else { return nil }
        return (base, draft)
    }
}

/// A selection rectangle swept from `origin` to `current` in canvas
/// coordinates. `base` is the selection to keep when the sweep is additive.
private struct MarqueeSelection {
    var origin: CGPoint
    var current: CGPoint
    var base: Set<UUID>
    /// False until the pointer has travelled past the click threshold.
    var isActive = false

    var rect: CGRect {
        CGRect(
            x: min(origin.x, current.x), y: min(origin.y, current.y),
            width: abs(current.x - origin.x), height: abs(current.y - origin.y)
        )
    }
}

nonisolated private struct Triangle: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: rect.minX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
        p.closeSubpath()
        return p
    }
}

/// How a lane presents itself in its header: the symbol the Add Track menu
/// uses, and the colour its clips are drawn in.
extension TrackKind {
    var symbolName: String {
        switch self {
        case .video: return "film"
        case .audio: return "waveform"
        case .caption: return "captions.bubble"
        case .overlay: return "square.3.layers.3d"
        case .zoom: return "plus.magnifyingglass"
        }
    }

    var tint: Color {
        switch self {
        case .video: return SourceKind.video.clipColor
        case .audio: return SourceKind.audio.clipColor
        case .caption: return SourceKind.captions.clipColor
        case .overlay: return SourceKind.remotion.clipColor
        case .zoom: return SourceKind.zoom.clipColor
        }
    }
}

/// The host-supplied part of a clip's context menu: the caption alignment
/// item and any app-specific items.
///
/// A separate view so the host closures run in this body, which SwiftUI
/// evaluates when the menu is resolved, instead of in the clip's
/// `.contextMenu` builder, which runs on every timeline render.
private struct ClipHostMenuSection: View {
    let clip: Clip
    let timeline: Timeline
    let alignment: ((Clip, Timeline) -> ClipAlignment?)?
    let clipMenuItems: ((Clip, Timeline) -> [ClipMenuItem])?
    let align: (UUID) -> Void

    var body: some View {
        if let alignment = alignment?(clip, timeline) {
            Button(alignment.title) {
                guard let target = alignment.targetClipID else { return }
                align(target)
            }
            .disabled(alignment.targetClipID == nil)
        }
        let hostItems = clipMenuItems?(clip, timeline) ?? []
        if !hostItems.isEmpty {
            Divider()
            ForEach(hostItems) { item in
                Button(action: item.action) {
                    if let symbol = item.systemImage {
                        Label(item.title, systemImage: symbol)
                    } else {
                        Text(item.title)
                    }
                }
                .disabled(!item.isEnabled)
            }
            Divider()
        }
    }
}
