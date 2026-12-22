import FilmCoreProtocol
import FilmMotionRuntime
import MotionCore
import AVFoundation
import MotionSwiftUI
import SkiaKit
import SwiftUI
import VideoEditorCore
import VideoEditorUI

/// The sequence (and footage) viewer's picture, drawn by MotionSwift from the generated film. The timeline's
/// `TimelinePlayerController` stays the clock and plays file audio through AVFoundation; this
/// view follows its time and play state, and MotionSwift adds only sound from nested Remotion
/// compositions. Edits recompile the film after a short pause and hot-reload it in place.
struct MotionSequenceStage: View {
    let timeline: Timeline
    let document: ProjectDocument
    @Bindable var controller: TimelinePlayerController
    /// Resolves the film's media; the document's resolver when nil.
    var resolver: (any MediaResolver)? = nil
    /// Active sequence language (BCP-47). Empty means original.
    var language: String = ""
    var sequenceID: UUID?
    @State private var player = MotionPlayer(configuration: .init(scale: 1, backend: .gpu))
    @State private var processor: MotionSequenceProcessor?
    @State private var loadError: String?
    @State private var compiling = false
    @State private var reloadToken = 0
    @State private var generation = 0

    private var error: String? { loadError ?? player.renderError }

    private struct LoadKey: Hashable {
        let sequenceID: UUID?
        let timeline: Timeline
        let language: String
        let token: Int
        let sourceRevision: Int?
    }

    var body: some View {
        ZStack {
            if let frame = player.displayedFrame {
                Image(decorative: frame.image, scale: 1)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .topTrailing) {
            if compiling {
                ProgressView().controlSize(.small).padding(10)
                    .accessibilityLabel("Updating preview")
            }
        }
        .overlay(alignment: .bottomLeading) {
            let notes = MotionSequenceComposer.approximations(timeline)
            if !notes.isEmpty, error == nil {
                Label(notes.joined(separator: " "), systemImage: "info.circle")
                    .font(.caption)
                    .padding(.horizontal, 8).padding(.vertical, 5)
                    .background(.regularMaterial, in: Capsule())
                    .padding(10)
                    .accessibilityIdentifier("sequence.motionStage.approximations")
            }
        }
        .overlay {
            if let error {
                VStack(spacing: 8) {
                    Label("Couldn’t Preview Sequence", systemImage: "exclamationmark.triangle").font(.headline)
                    Text(error).font(.callout).multilineTextAlignment(.center).lineLimit(6)
                    Button("Retry Preview") {
                        if let sequenceID { document.previewInputs.invalidate(sequenceID) }
                        reloadToken += 1
                    }
                }
                .padding()
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
                .padding()
            }
        }
        // A leaf element: a container holding only a decorative image is pruned from the tree.
        .accessibilityElement(children: .ignore)
        // macOS UI automation reads a group's label, not its value.
        .accessibilityLabel(player.displayedFrame.map { "Rendered frame \($0.frame)" } ?? (error ?? "Loading preview"))
        .accessibilityIdentifier("sequence.motionStage")
        .task(id: LoadKey(sequenceID: sequenceID, timeline: timeline, language: language, token: reloadToken,
                          sourceRevision: sequenceID.flatMap { document.session?.previewRevision(for: $0) })) { await load() }
        .modifier(MotionPreviewResolution(player: player, width: timeline.width, height: timeline.height))
        .onChange(of: controller.currentTime) { follow() }
        .onChange(of: controller.isPlaying) { follow(force: true) }
        .onChange(of: document.blender.revision) { reloadToken += 1 }
        .onReceive(NotificationCenter.default.publisher(for: .remotionPreviewChanged)) { note in
            // A nested composition changed on disk; its sources are read when the film is composed.
            guard let folder = note.userInfo?["directory"] as? URL else { return }
            let path = folder.standardizedFileURL.path + "/"
            guard timeline.renderedClips.contains(where: { clip in
                guard clip.source.kind == .remotion, let (_, id) = DocumentMediaResolver.parse(clip.source.id) else { return false }
                return path.hasPrefix(document.storage.remotionProjectDir(id: id).standardizedFileURL.path + "/")
            }) else { return }
            if let sequenceID { document.previewInputs.invalidate(sequenceID) }
            reloadToken += 1
        }
        .onDisappear {
            generation += 1
            compiling = false
            player.pause()
            processor?.unregister()
            processor = nil
        }
    }

    private func load() async {
        generation += 1
        let request = generation
        defer { if generation == request { compiling = false } }
        do {
            if player.composition != nil { try await Task.sleep(for: .milliseconds(250)) }
            try Task.checkCancellation()
            compiling = true
            let compiled: FilmMotionCompiler.Compiled
            if let sequenceID, document.session != nil {
                let snapshot = try await document.previewInputs.snapshot(for: sequenceID, language: language, document: document)
                let sources = MotionSequenceSources(manifest: snapshot.sources, timeline: timeline)
                compiled = try await FilmMotionCompiler.compile(FilmMotionCompiler.localized(timeline, language: language),
                                                               sources: sources, options: .preview)
            } else {
                let resolver = resolver ?? DocumentMediaResolver(document: document, width: timeline.width, height: timeline.height,
                                                                  fps: timeline.fps, language: language)
                compiled = try await MotionSequenceEngine.compile(timeline, document: document, resolver: resolver,
                                                                   options: .preview, language: language)
            }
            try Task.checkCancellation()
            guard request == generation else { return }
            // Stage the new player offscreen. A failed or superseded load must
            // not consume the old player's token or replace its last picture.
            let next = MotionPlayer(configuration: player.configuration)
            next.loops = false
            next.isMuted = true
            compiled.film.processor.register()
            var installed = false
            defer { if !installed { compiled.film.processor.unregister() } }
            await next.load(.bundle(compiled.bundle), compositionID: MotionSequenceComposition.compositionID)
            try Task.checkCancellation()
            if case .failed(let message) = next.status { throw MotionSwiftEngine.Failure(message) }
            let frame = Int((controller.currentTime * compiled.composition.fps).rounded(.down))
            let target = min(max(0, frame), compiled.composition.durationInFrames - 1)
            next.seek(to: target)
            while next.displayedFrame?.frame != target {
                if let error = next.renderError { throw MotionSwiftEngine.Failure(error) }
                try await Task.sleep(for: .milliseconds(16))
            }
            try Task.checkCancellation()
            guard request == generation else { return }
            player.pause()
            let previous = processor
            processor = compiled.film.processor
            player = next
            installed = true
            previous?.unregister()
            loadError = nil
            follow(force: true)
        } catch is CancellationError {
        } catch {
            if request == generation, !Task.isCancelled { loadError = error.localizedDescription }
        }
    }

    private func follow(force: Bool = false) {
        guard let composition = player.composition else { return }
        let fps = composition.fps
        let frame = min(max(0, Int((controller.currentTime * fps).rounded(.down))), composition.durationInFrames - 1)
        player.isMuted = controller.player.isMuted
        if controller.isPlaying && !controller.isBuffering {
            if !player.isPlaying || force {
                player.seek(to: frame)
                player.play()
            } else if abs(player.currentFrame - frame) > 3 {
                player.seek(to: frame)
            }
        } else {
            if player.isPlaying { player.pause() }
            if player.currentFrame != frame || force { player.seek(to: frame) }
        }
    }
}

/// Applies the saved preview setting to the live renderer, preserving its playhead.
struct MotionPreviewResolution: ViewModifier {
    @AppStorage(PreviewResolution.storageKey) private var resolution = PreviewResolution.standard
    let player: MotionPlayer
    let width: Int
    let height: Int

    private struct Request: Equatable {
        let playerID: ObjectIdentifier
        let scale: Double
    }

    func body(content: Content) -> some View {
        let scale = resolution.scale(width: player.composition?.width ?? width, height: player.composition?.height ?? height)
        let request = Request(playerID: ObjectIdentifier(player), scale: scale)
        content.onChange(of: request, initial: true) { _, request in
            var configuration = player.configuration
            configuration.scale = request.scale
            player.update(configuration: configuration)
        }
    }
}
