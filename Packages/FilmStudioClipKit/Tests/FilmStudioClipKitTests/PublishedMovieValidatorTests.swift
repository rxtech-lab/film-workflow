import AVFoundation
import FilmStudioClipKit
import Testing

struct PublishedMovieValidatorTests {
    @Test func rejectsMissingAndCorruptMovies() async throws {
        let url = temporaryMovie("mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        await #expect(throws: Error.self) { try await PublishedMovieValidator.inspect(url) }
        try Data("truncated".utf8).write(to: url)
        await #expect(throws: Error.self) { try await PublishedMovieValidator.inspect(url) }
    }

    @Test func verifiesDecodedProResAlpha() async throws {
        let url = temporaryMovie("mov")
        defer { try? FileManager.default.removeItem(at: url) }
        try await writeMovie(to: url, codec: .proRes4444, alpha: 128)
        let movie = try await PublishedMovieValidator.inspect(url)
        #expect(movie == MovieMetadata(
            width: 128, height: 96, frameDuration: CMTime(value: 1, timescale: 30),
            duration: CMTime(value: 4, timescale: 30), hasAlpha: true,
            audioChannels: 0, audioSampleRate: 0, codec: "ap4h"
        ))
    }

    @Test func opaqueProResIsNotProofOfTransparency() async throws {
        let url = temporaryMovie("mov")
        defer { try? FileManager.default.removeItem(at: url) }
        try await writeMovie(to: url, codec: .proRes4444)
        let movie = try await PublishedMovieValidator.inspect(url)
        #expect(!movie.hasAlpha)
    }

    @Test func retainsRationalTimingThroughCatalogRoundTrip() async throws {
        let url = temporaryMovie("mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        let step = CMTime(value: 1001, timescale: 30000)
        try await writeMovie(to: url, codec: .h264, step: step)
        let movie = try await PublishedMovieValidator.inspect(url)
        let decoded = try JSONDecoder().decode(MovieMetadata.self, from: JSONEncoder().encode(movie))
        #expect(decoded.codec == "avc1")
        #expect(!decoded.hasAlpha)
        #expect(decoded.frameDuration == step)
        #expect(decoded.duration == CMTime(value: 4004, timescale: 30000))
        #expect(decoded == movie)
    }

    @Test func rejectsMissingFrameInPlayableMovie() async throws {
        let url = temporaryMovie("mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        try await writeMovie(to: url, codec: .h264, frames: [0, 1, 3])
        await #expect(throws: Error.self) { try await PublishedMovieValidator.inspect(url) }
    }

    @Test(arguments: [24_000, 48_000])
    func checksDecodedAudioAgainstOneSecondOfPicture(samples: Int) async throws {
        let video = temporaryMovie("mp4"), audio = temporaryMovie("m4a"), result = temporaryMovie("mp4")
        defer { for url in [video, audio, result] { try? FileManager.default.removeItem(at: url) } }
        try await writeMovie(to: video, codec: .h264, step: CMTime(value: 1, timescale: 4))
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples)))
        buffer.frameLength = buffer.frameCapacity
        let channels = try #require(buffer.floatChannelData)
        for channel in 0..<2 { channels[channel].initialize(repeating: 0, count: samples) }
        let file = try AVAudioFile(forWriting: audio, settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2
        ])
        try file.write(from: buffer)
        file.close()

        // Match the passthrough mux used by MotionSwiftAudioMix.
        let composition = AVMutableComposition()
        for (url, type) in [(video, AVMediaType.video), (audio, .audio)] {
            let asset = AVURLAsset(url: url)
            let range = CMTimeRange(start: .zero, duration: try await asset.load(.duration))
            let source = try #require(try await asset.loadTracks(withMediaType: type).first)
            let target = try #require(composition.addMutableTrack(withMediaType: type, preferredTrackID: kCMPersistentTrackID_Invalid))
            try target.insertTimeRange(range, of: source, at: .zero)
        }
        let session = try #require(AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough))
        try await session.export(to: result, as: .mp4)
        if samples == 48_000 {
            let movie = try await PublishedMovieValidator.inspect(result)
            #expect(movie.audioSampleRate == 48_000)
            #expect(movie.audioChannels == 2)
            #expect(movie.duration == CMTime(value: 1, timescale: 1))
        } else {
            await #expect(throws: Error.self) { try await PublishedMovieValidator.inspect(result) }
        }
    }

    private func temporaryMovie(_ ext: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension(ext)
    }

    private func writeMovie(
        to url: URL, codec: AVVideoCodecType, alpha: UInt8 = 255,
        step: CMTime = CMTime(value: 1, timescale: 30), frames: [Int32] = [0, 1, 2, 3]
    ) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: codec == .h264 ? .mp4 : .mov)
        writer.movieTimeScale = step.timescale
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: codec, AVVideoWidthKey: 128, AVVideoHeightKey: 96
        ])
        input.mediaTimeScale = step.timescale
        let attributes = CVPixelBufferCreationAttributes(
            pixelFormatType: CVPixelFormatType(rawValue: kCVPixelFormatType_32BGRA),
            size: CVImageSize(width: 128, height: 96)
        )
        let receiver = writer.inputPixelBufferReceiver(for: input, pixelBufferAttributes: attributes)
        try writer.start()
        writer.startSession(atSourceTime: .zero)
        var buffer = try CVMutablePixelBuffer(attributes)
        buffer.accessUnsafeMutableRawPlaneBytes { planes in
            _ = planes[0].bytes.initializeMemory(as: UInt8.self, repeating: alpha)
        }
        let white = CVReadOnlyPixelBuffer(buffer)
        for index in frames {
            try await receiver.append(white, with: CMTimeMultiply(step, multiplier: index))
        }
        receiver.finish()
        writer.endSession(atSourceTime: CMTimeMultiply(step, multiplier: 4))
        await writer.finishWriting()
        if let error = writer.error { throw error }
    }
}
