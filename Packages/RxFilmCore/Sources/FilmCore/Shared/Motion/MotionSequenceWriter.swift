import AVFoundation
import FilmMotionRuntime
import Foundation
import MotionCore
import MotionRender
import SkiaKit
import VideoEditorCore

/// A document-free encoder for a compiled timeline. Writes to a unique
/// sibling work directory, then moves the completed file into place.
extension MotionSequenceEngine {
    static func export(_ compiled: Compiled, timeline: Timeline, to url: URL,
                       options: TimelineExporter.Options, progress: @escaping @Sendable (Double) -> Void) async throws {
        try Task.checkCancellation()
        let output = options.outputSize(for: timeline.size)
        // Audio-only films still evaluate frames for their voices; draw them tiny.
        let scale = output.map { min(4, max(0.05, $0.width / max(1, timeline.size.width))) } ?? 0.05
        let codec: MotionSwiftMovieWriter.Codec = options.video == .hevc ? .hevc : .h264
        compiled.film.processor.register()
        defer { compiled.film.processor.unregister() }
        let cancellation = CancellationFlag()
        do {
            try await withTaskCancellationHandler {
                try await MotionSwiftEngine.run(on: MotionSwiftEngine.renderQueue) {
                    // Nested projects resolve staticFile() through StaticFileRoot, not the
                    // process-wide public folder.
                    try write(compiled, to: url, scale: scale, codec: codec, audioOnly: options.isAudioOnly,
                              includeAudio: options.audio != nil, cancellation: cancellation, progress: progress)
                }
            } onCancel: { cancellation.cancel() }
        } catch {
            if error is CancellationError || Task.isCancelled { throw TimelineExportError.cancelled }
            throw error
        }
        progress(1)
    }

    nonisolated static func write(_ compiled: Compiled, to url: URL, scale: Double, codec: MotionSwiftMovieWriter.Codec,
                                          audioOnly: Bool, includeAudio: Bool, cancellation: CancellationFlag,
                                          progress: @escaping @Sendable (Double) -> Void) throws {
        let fm = FileManager.default
        let composition = compiled.composition
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let work = url.deletingLastPathComponent().appendingPathComponent(".motionswift-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }

        var size = try Renderer.pixelSize(width: composition.width, height: composition.height, scale: scale)
        if !audioOnly {
            // Encoders want even dimensions; nudge the scale so both edges land on one.
            size = (max(2, size.width / 2 * 2), max(2, size.height / 2 * 2))
        }
        let picture = work.appendingPathComponent("picture." + (url.pathExtension == "m4a" ? "mov" : url.pathExtension))
        let writer = audioOnly ? nil : try MotionSwiftMovieWriter(output: picture, width: size.width, height: size.height,
                                                                  fps: composition.fps, codec: codec, cancellation: cancellation)
        let audio = MotionSwiftAudioMix(directory: work, fps: composition.fps)
        let frames = Array(0..<composition.durationInFrames)
        let renderScale = Double(size.width) / Double(composition.width)
        let options = PipelineOptions(workers: MotionSwiftEngine.workerCount(frames: frames.count), backend: .gpu,
                                      scale: audioOnly ? scale : renderScale, sharedVideoFrames: !audioOnly)
        do {
            try FramePipeline.run(bundle: compiled.bundle, composition: composition, frames: frames, props: "{}", options: options) { frame in
                try cancellation.check()
                if let writer {
                    if let video = frame.videoFrame { try writer.append(video.pixelBuffer) } else { try writer.append(rgba: frame.pixels) }
                }
                if includeAudio { audio.append(frame.media) }
                let done = frame.index + 1
                if done == frames.count || done.isMultiple(of: 5) { progress(Double(done) / Double(frames.count) * 0.95) }
            }
            try writer?.finish()
        } catch {
            writer?.cancel()
            throw error
        }
        try cancellation.check()
        let duration = CMTime(value: CMTimeValue(frames.count) * 1000, timescale: CMTimeScale((composition.fps * 1000).rounded()))
        let mix = includeAudio ? try audio.render(cancellation: cancellation) : nil
        try cancellation.check()
        if audioOnly {
            guard let mix else { throw TimelineExportError.nothingToExport }
            try fm.moveItem(at: mix, to: url)
            return
        }
        if let mix { try MotionSwiftAudioMix.mux(video: picture, audio: mix, duration: duration, cancellation: cancellation) }
        try cancellation.check()
        try fm.moveItem(at: picture, to: url)
    }
}
