import AVFoundation
import Foundation

/// Describes a completed, single-video, constant-frame-rate Film Studio export.
public struct MovieMetadata: Codable, Equatable, Sendable {
    public let width: Int
    public let height: Int
    public let hasAlpha: Bool
    public let audioChannels: Int
    public let audioSampleRate: Int
    public let codec: String

    // Preserve the original rational timing through the catalog, including NTSC rates.
    private let frameTime: Time
    private let movieTime: Time
    public var frameDuration: CMTime { frameTime.time }
    public var duration: CMTime { movieTime.time }

    private struct Time: Codable, Equatable, Sendable {
        let value: CMTimeValue
        let timescale: CMTimeScale
        var time: CMTime { CMTime(value: value, timescale: timescale) }

        init(_ time: CMTime) {
            value = time.value
            timescale = time.timescale
        }

        static func == (lhs: Time, rhs: Time) -> Bool { lhs.time == rhs.time }
    }

    public init(width: Int, height: Int, frameDuration: CMTime, duration: CMTime, hasAlpha: Bool,
                audioChannels: Int, audioSampleRate: Int, codec: String) {
        self.width = width
        self.height = height
        self.frameTime = Time(frameDuration)
        self.movieTime = Time(duration)
        self.hasAlpha = hasAlpha
        self.audioChannels = audioChannels
        self.audioSampleRate = audioSampleRate
        self.codec = codec
    }
}

/// Decode the short validation clips before publishing. A readable header alone does
/// not establish that the samples exist or that an alpha-capable codec retained alpha.
public enum PublishedMovieValidator {
    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ reason: String) { errorDescription = reason }
    }

    public static func inspect(_ url: URL) async throws -> MovieMetadata {
        try Task.checkCancellation()
        guard url.isFileURL, FileManager.default.isReadableFile(atPath: url.path),
              try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw Failure("The movie is missing or unreadable. Check its folder and try again.")
        }
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let videos = try await asset.loadTracks(withMediaType: .video)
        let audios = try await asset.loadTracks(withMediaType: .audio)
        guard videos.count == 1, let video = videos.first, audios.count <= 1,
              try await asset.load(.isPlayable) else {
            throw Failure("Expected one playable video track and at most one audio track.")
        }

        let (formats, range, step) = try await video.load(.formatDescriptions, .timeRange, .minFrameDuration)
        guard formats.count == 1, let format = formats.first,
              format.dimensions.width > 0, format.dimensions.height > 0,
              range.start == .zero, range.duration.isNumeric, range.duration > .zero,
              step.isNumeric, step > .zero, range.duration == (try await asset.load(.duration)) else {
            throw Failure("The movie has invalid dimensions or incomplete timing.")
        }
        let codec: AVVideoCodecType
        switch CMFormatDescriptionGetMediaSubType(format) {
        case kCMVideoCodecType_H264: codec = .h264
        case kCMVideoCodecType_AppleProRes4444: codec = .proRes4444
        default: throw Failure("Publish an H.264 or Apple ProRes 4444 movie.")
        }

        var nextTime = CMTime.zero
        var hasAlpha = false
        let settings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        try await decode(asset, video, settings) { sample in
            guard case .pixelBuffer(let pixels) = sample.content,
                  pixels.size.width == format.dimensions.width, pixels.size.height == format.dimensions.height,
                  sample.presentationTimeStamp == nextTime else {
                throw Failure("The movie has a missing frame or inconsistent frame timing.")
            }
            if codec == .proRes4444, !hasAlpha {
                hasAlpha = containsTransparency(pixels)
            }
            nextTime = nextTime + step
        }
        guard nextTime == range.duration else {
            throw Failure("The decoded frame count does not match the movie duration.")
        }
        let audio = try await inspectAudio(asset, audios.first, duration: nextTime)
        return MovieMetadata(
            width: Int(format.dimensions.width), height: Int(format.dimensions.height),
            frameDuration: step, duration: nextTime, hasAlpha: hasAlpha,
            audioChannels: audio.channels, audioSampleRate: audio.rate, codec: codec.rawValue
        )
    }

    private static func containsTransparency(_ pixels: CVReadOnlyPixelBuffer) -> Bool {
        pixels.accessUnsafeRawPlaneBytes { planes in
            guard let (plane, bytes) = planes.first else { return false }
            for y in 0..<plane.size.height {
                let row = y * plane.bytesPerRow
                for x in 0..<plane.size.width where bytes[row + 4 * x + 3] < 255 {
                    return true
                }
            }
            return false
        }
    }

    private static func inspectAudio(_ asset: AVAsset, _ audio: AVAssetTrack?, duration: CMTime) async throws
        -> (channels: Int, rate: Int) {
        guard let audio else { return (0, 0) }
        let formats = try await audio.load(.formatDescriptions)
        guard formats.count == 1, let stream = formats.first?.audioStreamBasicDescription,
              let rate = Int32(exactly: stream.mSampleRate), rate > 0, stream.mChannelsPerFrame > 0 else {
            throw Failure("The audio track has an invalid format.")
        }
        // A muxed AAC track's timeRange can exclude encoder priming twice. Check
        // the actual decoded PCM timestamps and sample count against picture.
        var samples: Int64 = 0
        try await decode(asset, audio, [AVFormatIDKey: kAudioFormatLinearPCM]) { sample in
            guard case .dataBuffer = sample.content, sample.totalSampleSize > 0,
                  sample.presentationTimeStamp == CMTime(value: samples, timescale: rate) else {
                throw Failure("The movie has unreadable or discontinuous audio.")
            }
            samples += Int64(sample.sampleCount)
        }
        guard samples == duration.convertScale(rate, method: .roundHalfAwayFromZero).value else {
            throw Failure("The decoded audio length does not match the picture.")
        }
        return (Int(stream.mChannelsPerFrame), Int(rate))
    }

    private static func decode(
        _ asset: AVAsset, _ track: AVAssetTrack, _ settings: [String: Any],
        inspect: (CMReadySampleBuffer<CMSampleBuffer.DynamicContent>) throws -> Void
    ) async throws {
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw Failure("The movie cannot be decoded on this Mac.") }
        let provider = reader.outputProvider(for: output)
        try reader.start()
        defer { if reader.status == .reading { reader.cancelReading() } }
        while let sample = try await provider.next() {
            try Task.checkCancellation()
            try inspect(sample)
        }
        guard reader.status == .completed else {
            throw reader.error ?? Failure("The movie did not decode completely.")
        }
    }
}
