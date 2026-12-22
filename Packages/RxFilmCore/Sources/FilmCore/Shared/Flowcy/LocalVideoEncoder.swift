import AVFoundation
import CoreVideo
import Foundation

/// Turns the worker's raw RGB frames into an H.264 MP4 with AVFoundation, and
/// checks the result before it is allowed into a film.
nonisolated enum LocalVideoEncoder {
    static func encode(_ frames: LocalRenderFrames, to outputURL: URL) async throws {
        let frameBytes = frames.width * frames.height * 3
        guard frames.count > 0, frameBytes > 0 else { throw LocalVideoGenError.noFrames }
        let handle = try FileHandle(forReadingFrom: frames.url)
        defer { try? handle.close() }
        let fileSize = (try? handle.seekToEnd()) ?? 0
        guard fileSize == UInt64(frameBytes * frames.count) else {
            throw LocalVideoGenError.encodingFailed(String(localized: "The frame file is incomplete."))
        }
        try handle.seek(toOffset: 0)
        try? FileManager.default.removeItem(at: outputURL)

        let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: frames.width,
            AVVideoHeightKey: frames.height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 8_000_000,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                AVVideoExpectedSourceFrameRateKey: frames.fps,
            ] as [String: Any],
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: frames.width,
            kCVPixelBufferHeightKey as String: frames.height,
        ])
        guard writer.canAdd(input) else { throw LocalVideoGenError.encodingFailed("writer input") }
        writer.add(input)
        guard writer.startWriting() else {
            throw LocalVideoGenError.encodingFailed(writer.error?.localizedDescription ?? "startWriting")
        }
        writer.startSession(atSourceTime: .zero)

        do {
            for index in 0..<frames.count {
                try Task.checkCancellation()
                while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
                guard let rgb = try handle.read(upToCount: frameBytes), rgb.count == frameBytes else {
                    throw LocalVideoGenError.encodingFailed(String(localized: "Frame \(index + 1) is missing."))
                }
                guard let pool = adaptor.pixelBufferPool else { throw LocalVideoGenError.encodingFailed("pixel buffer pool") }
                var buffer: CVPixelBuffer?
                CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
                guard let buffer else { throw LocalVideoGenError.encodingFailed("pixel buffer") }
                fill(buffer, rgb: rgb, width: frames.width, height: frames.height)
                let time = CMTime(value: CMTimeValue(index), timescale: CMTimeScale(frames.fps))
                guard adaptor.append(buffer, withPresentationTime: time) else {
                    throw LocalVideoGenError.encodingFailed(writer.error?.localizedDescription ?? "append")
                }
            }
        } catch {
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: outputURL)
            throw error
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: CMTimeValue(frames.count), timescale: CMTimeScale(frames.fps)))
        await writer.finishWriting()
        guard writer.status == .completed else {
            try? FileManager.default.removeItem(at: outputURL)
            throw LocalVideoGenError.encodingFailed(writer.error?.localizedDescription ?? String(localized: "The writer did not complete."))
        }
    }

    private static func fill(_ buffer: CVPixelBuffer, rgb: Data, width: Int, height: Int) {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return }
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        rgb.withUnsafeBytes { (src: UnsafeRawBufferPointer) in
            let s = src.bindMemory(to: UInt8.self)
            for y in 0..<height {
                let row = base.advanced(by: y * stride).assumingMemoryBound(to: UInt8.self)
                let srcRow = y * width * 3
                for x in 0..<width {
                    let i = srcRow + x * 3
                    let o = x * 4
                    row[o] = s[i + 2]
                    row[o + 1] = s[i + 1]
                    row[o + 2] = s[i]
                    row[o + 3] = 255
                }
            }
        }
    }

    // MARK: - Validation

    struct Expectation: Sendable {
        let width: Int
        let height: Int
        let fps: Int
        let frames: Int
    }

    /// Confirms the file is a playable video of the expected shape and that
    /// frames from its start, middle and end decode.
    static func validate(_ url: URL, expecting expected: Expectation) async throws {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        guard let track = tracks.first else { throw LocalVideoGenError.invalidOutput(String(localized: "no video track")) }
        let (size, rate, transform) = try await track.load(.naturalSize, .nominalFrameRate, .preferredTransform)
        let display = size.applying(transform)
        guard Int(abs(display.width).rounded()) == expected.width, Int(abs(display.height).rounded()) == expected.height else {
            throw LocalVideoGenError.invalidOutput(String(localized: "unexpected dimensions \(Int(size.width))×\(Int(size.height))"))
        }
        guard abs(Double(rate) - Double(expected.fps)) < 0.5 else {
            throw LocalVideoGenError.invalidOutput(String(localized: "unexpected frame rate \(rate)"))
        }
        let duration = try await asset.load(.duration).seconds
        let expectedDuration = Double(expected.frames) / Double(expected.fps)
        guard abs(duration - expectedDuration) <= 1.0 / Double(expected.fps) + 0.01 else {
            throw LocalVideoGenError.invalidOutput(String(localized: "unexpected duration \(String(format: "%.2f", duration))s"))
        }

        let generator = AVAssetImageGenerator(asset: asset)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let lastFrame = max(0, expected.frames - 1)
        for frame in [0, lastFrame / 2, lastFrame] {
            let time = CMTime(value: CMTimeValue(frame), timescale: CMTimeScale(expected.fps))
            do {
                _ = try await generator.image(at: time)
            } catch {
                throw LocalVideoGenError.invalidOutput(String(localized: "frame \(frame + 1) does not decode"))
            }
        }
    }
}
