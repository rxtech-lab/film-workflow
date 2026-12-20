import AVFoundation
import SwiftUI

extension StoryboardTiming {
    // Match MotionSequenceComposer's sampling offset at exact frame boundaries.
    static func sampleTime(frame: Int, fps: Int, trim: Double) -> CMTime {
        CMTime(seconds: trim + Double(frame) / Double(fps) + 1e-9, preferredTimescale: 60000)
    }
}

@MainActor @Observable
final class StoryboardPreviewSession {
    var frame = 0
    var detail: UUID?
    var returnFrame = 0
    var playing = false
    let player = AVPlayer()
    private var installed: UUID?
    private var clock: Task<Void, Never>?

    func pause() {
        clock?.cancel()
        clock = nil
        player.pause()
        playing = false
    }

    func seek(_ position: Int, board: StoryboardBoard, assets: [ImportedAsset]) {
        pause()
        frame = min(max(0, position), max(0, board.timing.total - 1))
        sync(board: board, assets: assets)
    }

    func play(board: StoryboardBoard, assets: [ImportedAsset]) {
        let schedule = board.timing
        guard let span = schedule.at(frame) else { return }
        let end = detail == nil ? schedule.total : span.end
        if frame == end - 1 { frame = detail == nil ? 0 : span.start }
        pause()
        playing = true
        sync(board: board, assets: assets)
        let origin = frame
        let start = CACurrentMediaTime()
        var current = schedule.at(frame)?.id
        clock = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let next = origin + Int((CACurrentMediaTime() - start) * Double(board.fps))
                frame = min(next, end - 1)
                if next >= end { pause(); return }
                if schedule.at(frame)?.id != current {
                    current = schedule.at(frame)?.id
                    sync(board: board, assets: assets)
                }
                try? await Task.sleep(for: .milliseconds(8))
            }
        }
    }

    private func sync(board: StoryboardBoard, assets: [ImportedAsset]) {
        guard let span = board.timing.at(frame), let scene = board.scenes.first(where: { $0.id == span.id }),
              let asset = assets.first(where: { $0.id == scene.selected?.asset }), asset.kindEnum == .video,
              let url = asset.resolveURL() else {
            installed = nil
            player.replaceCurrentItem(with: nil)
            return
        }
        if installed != asset.id {
            installed = asset.id
            player.replaceCurrentItem(with: AVPlayerItem(url: url))
        }
        player.isMuted = !scene.source.audio
        let time = StoryboardTiming.sampleTime(frame: frame - span.start, fps: board.fps, trim: scene.source.trim)
        player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero)
        if playing { player.play() }
    }
}

private struct BoardMovie: NSViewRepresentable {
    let player: AVPlayer
    let fill: Bool
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        view.wantsLayer = true
        view.layer = AVPlayerLayer(player: player)
        return view
    }
    func updateNSView(_ view: NSView, context: Context) {
        (view.layer as? AVPlayerLayer)?.videoGravity = fill ? .resizeAspectFill : .resizeAspect
    }
}

struct BoardStage: View {
    var scene: StoryboardScene
    var board: StoryboardBoard
    var asset: ImportedAsset?
    let session: StoryboardPreviewSession
    @State private var pausedFrame: CGImage?
    @State private var still: NSImage?

    var body: some View {
        Color.black.overlay {
            GeometryReader { proxy in
                let source = scene.source
                let fill = source.framing != .fit
                Group {
                    if let asset, let url = asset.resolveURL(), FileManager.default.isReadableFile(atPath: url.path) {
                        if asset.kindEnum == .image, let image = still {
                            Image(nsImage: image).resizable().aspectRatio(contentMode: fill ? .fill : .fit)
                        } else {
                            if !session.playing, let pausedFrame {
                                Image(decorative: pausedFrame, scale: 1).resizable().aspectRatio(contentMode: fill ? .fill : .fit)
                            } else { BoardMovie(player: session.player, fill: fill) }
                        }
                    } else {
                        VStack(spacing: 12) {
                            Image(systemName: scene.method.symbol).font(.largeTitle)
                            Text(scene.title).font(.title2.bold())
                            Text(scene.action).foregroundStyle(.secondary).lineLimit(4)
                            Text(scene.selected == nil ? "Animatic · Awaiting footage" : "Missing footage · Choose a replacement")
                                .font(.caption).foregroundStyle(.orange)
                        }.padding().multilineTextAlignment(.center)
                    }
                }
                .frame(width: proxy.size.width, height: proxy.size.height)
                .scaleEffect(source.framing == .crop ? source.zoom : 1)
                .offset(x: source.framing == .crop ? proxy.size.width * source.offset : 0)
                .clipped()
            }
        }.aspectRatio(Double(board.width) / Double(board.height), contentMode: .fit)
        .task(id: asset?.id) {
            still = asset?.kindEnum == .image ? asset?.resolveURL().flatMap { NSImage(contentsOf: $0) } : nil
        }
        .task(id: session.playing ? nil : FrameKey(frame: session.frame, id: asset?.id, trim: scene.source.trim)) {
            pausedFrame = nil
            guard !session.playing, let asset, asset.kindEnum == .video, let url = asset.resolveURL(),
                  let span = board.timing.at(session.frame) else { return }
            let time = StoryboardTiming.sampleTime(frame: session.frame - span.start, fps: board.fps, trim: scene.source.trim)
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            generator.appliesPreferredTrackTransform = true
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            let pixel = try? await generator.image(at: time)
            if !Task.isCancelled { pausedFrame = pixel?.image }
        }
    }

    private struct FrameKey: Equatable {
        var frame: Int
        var id: UUID?
        var trim: Double
    }
}

struct BoardModelPicker: View {
    var title: String
    var capability: String
    var catalog: [PickableModel]
    @Binding var model: String
    var body: some View {
        let choices = catalog.filter { $0.capability == capability }
        Picker(title, selection: $model) {
            Text("Default").tag("")
            if !model.isEmpty && !choices.contains(where: { $0.id == model }) { Text(model + " (unavailable)").tag(model) }
            ForEach(choices) { Text($0.displayName).tag($0.id) }
        }
    }
}

struct BoardRefinePopover: View {
    let scene: StoryboardScene
    var asset: ImportedAsset?
    var storage: ProjectStorage
    var catalog: [PickableModel]
    var existing: StoryboardRefinement?
    var submit: (StoryboardRefinement) -> Void
    @Environment(\.dismiss) var dismiss
    @State private var draft: StoryboardRefinement

    init(scene: StoryboardScene, asset: ImportedAsset?, storage: ProjectStorage,
         catalog: [PickableModel], existing: StoryboardRefinement?, submit: @escaping (StoryboardRefinement) -> Void) {
        self.scene = scene
        self.asset = asset
        self.storage = storage
        self.catalog = catalog
        self.existing = existing
        self.submit = submit
        _draft = State(initialValue: existing ?? StoryboardRefinement(sceneID: scene.id))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                BoardThumbnail(asset: asset).frame(width: 78, height: 48).clipShape(.rect(cornerRadius: 6))
                VStack(alignment: .leading) {
                    Text(scene.title).font(.headline)
                    Text(scene.selected?.label ?? "No approved version").foregroundStyle(.secondary)
                }
            }
            TextField("What should change?", text: $draft.note, axis: .vertical)
                .lineLimit(4...8).textFieldStyle(.roundedBorder)
            BoardImages(storage: storage, paths: $draft.images)
            Picker("Method", selection: $draft.method) {
                Text("Keep \(scene.method.rawValue)").tag(StoryboardMethod?.none)
                ForEach(StoryboardMethod.allCases, id: \.self) { Text($0.rawValue).tag(Optional($0)) }
            }
            if (draft.method ?? scene.method) == .generate {
                BoardModelPicker(title: "Image model", capability: "image", catalog: catalog,
                                 model: Binding(get: { draft.imageModel ?? scene.sources[.generate]?.imageModel ?? "" }, set: { draft.imageModel = $0 }))
                BoardModelPicker(title: "Video model", capability: "video", catalog: catalog,
                                 model: Binding(get: { draft.videoModel ?? scene.sources[.generate]?.videoModel ?? "" }, set: { draft.videoModel = $0 }))
            }
            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button(existing == nil ? "Add to Queue" : "Update Queue") {
                    draft.id = UUID()
                    submit(draft)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(draft.note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }.padding(18).frame(width: 375).background(Color(nsColor: .windowBackgroundColor))
    }
}
