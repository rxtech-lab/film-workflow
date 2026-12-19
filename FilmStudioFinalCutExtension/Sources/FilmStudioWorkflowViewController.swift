import AppKit
import AVFoundation
import FilmStudioClipKit
import SwiftUI

@objc(FilmStudioWorkflowViewController)
final class FilmStudioWorkflowViewController: NSViewController {
    override func loadView() {
        preferredContentSize = NSSize(width: 390, height: 444)
        view = NSHostingView(rootView: WorkflowPanel())
    }
}

/// A minimal two-asset transport test. All media is owned by the publishing app.
private struct WorkflowPanel: View {
    @State private var runs: [ValidationRun] = []
    @State private var selection: UUID?
    @State private var error: String?
    @State private var unreadableCount = 0
    private var run: ValidationRun? { runs.first { $0.id == selection } ?? runs.first }

    var body: some View {
        VStack(spacing: 14) {
            HStack {
                Label("Film Studio", systemImage: "film.stack").font(.headline)
                Spacer()
                if let run {
                    Menu("Version \(run.revision)") {
                        ForEach(runs) { item in
                            Button("Version \(item.revision)") { selection = item.id }
                        }
                    }
                    .fixedSize()
                }
                Button(action: reload) { Image(systemName: "arrow.clockwise") }
                    .help("Refresh published clips")
            }
            if unreadableCount > 0 {
                Label("Couldn’t read \(unreadableCount) catalog record(s). Check the catalog and refresh.",
                      systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange)
            }
            if let error {
                ContentUnavailableView("Catalog unavailable", systemImage: "exclamationmark.folder",
                                       description: Text(error))
            } else if let run {
                ScrollView {
                    VStack(spacing: 16) {
                        ForEach(ValidationRun.Clip.allCases, id: \.self) { clip in
                            ClipPreview(run: run, clip: clip)
                        }
                    }
                }
                .id(run.id)
                Text("Drag a clip into the browser or timeline.").foregroundStyle(.secondary)
            } else {
                ContentUnavailableView("No test clips", systemImage: "film",
                                       description: Text("Publish a test pair from Film Studio’s File menu."))
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(white: 0.115))
        .environment(\.colorScheme, .dark)
        .onAppear(perform: reload)
        .onReceive(DistributedNotificationCenter.default().publisher(for: ValidationLibrary.didPublish)) { _ in
            reload()
        }
    }

    private func reload() {
        do {
            let snapshot = try ValidationLibrary.shared().snapshot()
            runs = snapshot.runs
            unreadableCount = snapshot.unreadableCount
            selection = runs.first?.id
            error = nil
        } catch { self.error = error.localizedDescription }
    }
}

private struct ClipPreview: View {
    let run: ValidationRun
    let clip: ValidationRun.Clip
    @State private var metadata: MovieMetadata?
    @State private var player: AVPlayer?
    @State private var playing = false
    @State private var backdrop = Backdrop.grid
    @State private var error: String?
    @State private var attempt = 0

    private enum Backdrop: String, CaseIterable { case grid = "Grid", black = "Black", white = "White", blue = "Blue" }

    var body: some View {
        VStack(spacing: 8) {
            ZStack {
                if let metadata, let player {
                    backdropView
                    PreviewLayer(player: player)
                    FinalCutDragSource(url: run.movie(clip), name: run.name(clip), metadata: metadata) {
                        error = $0.localizedDescription
                    }
                    .help("Drag \(run.name(clip)) to Final Cut Pro")
                } else if error == nil {
                    ProgressView().controlSize(.small)
                }
            }
            .aspectRatio(16 / 9, contentMode: .fit)
            .frame(maxWidth: .infinity)
            .background(Color.black.opacity(0.4))
            .clipShape(RoundedRectangle(cornerRadius: 6))
            HStack {
                Button {
                    if playing { player?.pause() } else { player?.play() }
                    playing.toggle()
                } label: {
                    Image(systemName: playing ? "pause.fill" : "play.fill").frame(width: 16)
                }
                .disabled(player == nil)
                VStack(alignment: .leading, spacing: 2) {
                    Text(clip.rawValue).fontWeight(.medium)
                    Text("\(clip.format)  ·  0:04").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if clip.transparent {
                    Picker("Background", selection: $backdrop) {
                        ForEach(Backdrop.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    .labelsHidden().fixedSize()
                }
            }
            if let error {
                Text(error).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                Button("Check media again") { attempt += 1 }
            }
        }
        .task(id: attempt) {
            stop()
            metadata = nil
            player = nil
            error = nil
            do {
                let value = try await run.inspect(clip)
                try Task.checkCancellation()
                metadata = value
                let preview = AVPlayer(url: run.movie(clip))
                player = preview
                if clip.transparent { await preview.seek(to: CMTime(seconds: 1, preferredTimescale: 30)) }
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVPlayerItem.didPlayToEndTimeNotification)) { event in
            guard let item = event.object as? AVPlayerItem, item === player?.currentItem else { return }
            stop()
            player?.seek(to: .zero)
        }
        .onDisappear(perform: stop)
    }

    private func stop() {
        player?.pause()
        playing = false
    }

    @ViewBuilder private var backdropView: some View {
        switch backdrop {
        case .black: Color.black
        case .white: Color.white
        case .blue: Color.blue
        case .grid:
            Canvas { context, size in
                for row in 0...Int(size.height / 10) {
                    for col in 0...Int(size.width / 10) {
                        let shade = (row + col).isMultiple(of: 2) ? 0.25 : 0.34
                        context.fill(Path(CGRect(x: col * 10, y: row * 10, width: 10, height: 10)),
                                     with: .color(Color(white: shade)))
                    }
                }
            }
        }
    }
}

private struct PreviewLayer: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        let layer = AVPlayerLayer(player: player)
        layer.isOpaque = false
        layer.backgroundColor = NSColor.clear.cgColor
        view.layer = layer
        view.wantsLayer = true
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        (view.layer as? AVPlayerLayer)?.player = player
    }
}
