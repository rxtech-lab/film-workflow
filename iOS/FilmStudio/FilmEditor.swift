import AVFoundation
import SwiftData
import SwiftUI
import VideoEditorCore

struct FilmEditor: View {
    let film: ProjectDocument
    @Environment(\.dismiss) private var dismiss
    @Query(sort: \SequenceProject.createdAt) private var sequences: [SequenceProject]
    @State private var selected: UUID?
    @State private var creating = false

    private var current: SequenceProject? { sequences.first { $0.id == selected } ?? sequences.first }

    var body: some View {
        NavigationStack {
            Group {
                if let current {
                    Workspace(film: film, sequence: current).id(current.id)
                } else {
                    ContentUnavailableView {
                        Label("No sequences", systemImage: "film")
                    } actions: {
                        Button("New Sequence") { creating = true }
                    }
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Films", systemImage: "chevron.backward") { dismiss() }
                }
                ToolbarItem(placement: .principal) {
                    Menu {
                        ForEach(sequences) { sequence in
                            Button(sequence.name, systemImage: sequence.id == current?.id ? "checkmark" : "film") {
                                selected = sequence.id
                            }
                        }
                        Divider()
                        Button("New Sequence", systemImage: "plus") { creating = true }
                    } label: {
                        VStack(spacing: 0) {
                            Text(film.name).font(.headline)
                            HStack(spacing: 4) {
                                Text(current?.name ?? "Sequences")
                                Image(systemName: "chevron.down")
                            }.font(.caption).foregroundStyle(.secondary)
                        }.lineLimit(1).foregroundStyle(.primary)
                    }
                }
            }
            .sheet(isPresented: $creating) {
                NameSheet(title: "New Sequence") { name, format in
                    let sequence = format.sequence(name: name)
                    film.context.insert(sequence)
                    do { try film.context.save(); selected = sequence.id }
                    catch { film.context.rollback(); throw error }
                }
            }
        }
    }
}

private enum Panel: String, Identifiable {
    case media, clip, caption, export, agent
    var id: Self { self }
}

private struct Workspace: View {
    @State private var session: EditingSession
    @State private var panel: Panel?
    @State private var agent: FilmAgent?
    @State private var deleting = false
    @State private var partiallyOpen = false
    @State private var windowCenter: CGPoint?
    @Environment(\.scenePhase) private var phase

    init(film: ProjectDocument, sequence: SequenceProject) {
        _session = State(initialValue: EditingSession(film: film, sequence: sequence))
    }

    var body: some View {
        @Bindable var session = session
        GeometryReader { geo in
            let foldedAcross = partiallyOpen && geo.size.width > geo.size.height
            let short = foldedAcross || (geo.size.height < 365 && geo.size.width > 570)
            let wide = geo.size.width >= 640 && !short && !partiallyOpen
            let frame = geo.frame(in: .global)
            // The Duo's side toolbar shifts the content center away from the physical fold.
            let splitX = (windowCenter?.x ?? frame.midX) - frame.minX
            let splitY = (windowCenter?.y ?? frame.midY) - frame.minY
            HStack(spacing: 0) {
                if wide {
                    VStack(alignment: .leading, spacing: 16) {
                        Text("Library").font(.title2.bold()).padding(.horizontal)
                        MediaLibrary(session: session)
                    }
                    .padding(.top).frame(width: min(320, geo.size.width * 0.34))
                    Divider()
                }
                if short {
                    Monitor(session: session)
                        .frame(width: foldedAcross ? min(frame.width * 0.6, max(frame.width * 0.4, splitX)) : frame.width * 0.45)
                }
                VStack(spacing: 0) {
                    if !short {
                        Monitor(session: session)
                            .frame(height: partiallyOpen ? min(frame.height * 0.6, max(frame.height * 0.4, splitY)) : frame.height * (wide ? 0.57 : 0.5))
                    }
                    Divider()
                    controls(wide: wide)
                    Divider()
                    if session.timeline.isEmpty {
                        Button { panel = .media } label: {
                            Label("Add clips to timeline", systemImage: "plus.circle.dashed")
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .background(.quaternary, in: .rect(cornerRadius: 16))
                        }.padding()
                    } else {
                        Tracks(session: session) { panel = .clip }
                    }
                }
            }
        }
        .background {
            Color.clear
                .onGeometryChange(for: CGPoint.self) { proxy in
                    let bounds = proxy.frame(in: .global)
                    return CGPoint(x: bounds.midX, y: bounds.midY)
                } action: { windowCenter = $0 }
                .ignoresSafeArea()
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Assistant", systemImage: "sparkles") {
                    // Kept for this sequence, so closing the sheet doesn't end a chat.
                    if agent == nil { agent = FilmAgent(session: session) }
                    panel = .agent
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button("Export", systemImage: "square.and.arrow.up") { panel = .export }
                    .disabled(session.timeline.isEmpty)
            }
        }
        .sheet(item: $panel) { panel in
            switch panel {
            case .media:
                NavigationStack {
                    MediaLibrary(session: session) { self.panel = nil }
                        .navigationTitle("Library").navigationBarTitleDisplayMode(.inline)
                        .toolbar { Button("Done") { self.panel = nil } }
                }
            case .clip:
                if let clip = session.selected { ClipSheet(session: session, clip: clip) }
            case .caption: CaptionSheet(session: session)
            case .export: ExportSheet(session: session)
            case .agent: if let agent { FilmAgentSheet(film: agent) }
            }
        }
        .confirmationDialog("Remove the selected clip from this timeline?", isPresented: $deleting, titleVisibility: .visible) {
            Button("Remove Clip", role: .destructive) { remove(ripple: false) }
            Button("Remove and Close Gap", role: .destructive) { remove(ripple: true) }
        }
        .filmAlert($session.error)
        .modifier(HingeObserver(partiallyOpen: $partiallyOpen))
        .onAppear { session.reload() }
        .onDisappear {
            agent?.agent.stop()
            session.player.unload()
        }
        .onChange(of: panel) { _, _ in session.player.pause() }
        .onChange(of: phase) { _, next in if next != .active { session.player.pause() } }
        .sensoryFeedback(.selection, trigger: session.selection)
    }

    private func remove(ripple: Bool) {
        guard let id = session.selection else { return }
        do { try session.remove(id, closingGap: ripple) }
        catch { session.error = error.localizedDescription }
    }

    private func controls(wide: Bool) -> some View {
        HStack(spacing: 0) {
            if !wide { Button("Library", systemImage: "photo.stack") { panel = .media } }
            Button("Caption", systemImage: "captions.bubble") { panel = .caption }
            Spacer(minLength: 0)
            Button("Undo", systemImage: "arrow.uturn.backward") { session.history(back: true) }.disabled(session.undo.isEmpty)
            Button("Redo", systemImage: "arrow.uturn.forward") { session.history(back: false) }.disabled(session.redo.isEmpty)
            Spacer(minLength: 0)
            Button("Edit Clip", systemImage: "slider.horizontal.3") { panel = .clip }.disabled(session.selected == nil)
            Button("Split", systemImage: "scissors") { session.split() }
                .disabled(!canSplit)
            Button("Remove", systemImage: "trash") { deleting = true }.disabled(session.selected == nil)
        }
        .labelStyle(.iconOnly).buttonStyle(TouchButton()).padding(.horizontal, 4)
    }

    private var canSplit: Bool {
        guard let clip = session.selected, clip.source.capabilities.contains(.cut) else { return false }
        let time = session.player.currentTime
        return time >= clip.start + session.timeline.frameDuration && time <= clip.end - session.timeline.frameDuration
    }
}

struct TouchButton: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.frame(maxWidth: .infinity, minHeight: 46).contentShape(Rectangle())
            .opacity(enabled ? (configuration.isPressed ? 0.5 : 1) : 0.3)
    }
}

private struct Monitor: View {
    let session: EditingSession
    private var player: TimelinePlayerController { session.player }

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                Color.black
                PlayerSurface(player: player.player)
                if session.timeline.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "movieclapper").font(.largeTitle)
                        Text("\(session.sequence.width) × \(session.sequence.height) · \(session.sequence.fps) fps").font(.caption)
                    }.foregroundStyle(.white.opacity(0.65))
                } else if player.isLoading {
                    ProgressView().tint(.white)
                } else if player.lastError != nil || !player.placeholders.isEmpty {
                    Text(player.lastError ?? "Missing media. Include the original files or render on Mac.")
                        .font(.caption).foregroundStyle(.white).padding(8).background(.black.opacity(0.8))
                }
            }.clipShape(.rect(cornerRadius: 12))
            HStack(spacing: 8) {
                Text(timeLabel(player.currentTime)).monospacedDigit().font(.caption)
                Slider(value: Binding(get: { min(player.currentTime, session.timeline.duration) },
                                      set: { player.pause(); player.seek(to: $0) }),
                       in: 0...max(0.01, session.timeline.duration))
                    .accessibilityLabel("Playhead")
                Text(timeLabel(session.timeline.duration)).monospacedDigit().font(.caption).foregroundStyle(.secondary)
            }
            HStack(spacing: 0) {
                Button("Previous Frame", systemImage: "backward.frame.fill") { player.step(frames: -1) }
                Button(player.isPlaying ? String(localized: "Pause") : String(localized: "Play"), systemImage: player.isPlaying ? "pause.fill" : "play.fill") {
                    player.togglePlay()
                }.font(.title2)
                Button("Next Frame", systemImage: "forward.frame.fill") { player.step(frames: 1) }
            }
            .buttonStyle(TouchButton()).labelStyle(.iconOnly).frame(maxWidth: 220)
            .sensoryFeedback(.impact(weight: .light), trigger: player.isPlaying)
        }
        .padding(.horizontal, 14).padding(.top, 10)
        .disabled(session.timeline.isEmpty)
    }
}

private struct PlayerSurface: UIViewRepresentable {
    class Surface: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
    }
    let player: AVPlayer
    func makeUIView(context: Context) -> Surface { Surface() }
    func updateUIView(_ view: Surface, context: Context) {
        (view.layer as? AVPlayerLayer)?.player = player
    }
}

/// Keep the viewer and edit controls on separate halves when resting the Duo at an angle.
private struct HingeObserver: ViewModifier {
    @Binding var partiallyOpen: Bool

    func body(content: Content) -> some View {
        #if compiler(>=6.4)
        if #available(iOS 27.1, *) {
            content.onHingeChange { _, context in
                partiallyOpen = context.hinge?.status == .partiallyOpen
            }
        } else {
            content
        }
        #else
        content
        #endif
    }
}
