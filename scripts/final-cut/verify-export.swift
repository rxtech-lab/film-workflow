// macOS 26+. In a 720p30 SDR project, place Lower third over Picture & sound,
// both starting at project frame zero. Export all four seconds in stereo.
// swift scripts/final-cut/verify-export.swift <export.mov>
import AVFoundation
import Foundation

struct Failure: LocalizedError {
    let errorDescription: String?
    init(_ reason: String) { errorDescription = reason }
}

func decode(_ asset: AVAsset, _ track: AVAssetTrack, settings: [String: Any],
            inspect: (CMReadySampleBuffer<CMSampleBuffer.DynamicContent>) throws -> Void) async throws {
    let reader = try AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
    guard reader.canAdd(output) else { throw Failure("Cannot decode \(track.mediaType.rawValue)") }
    let provider = reader.outputProvider(for: output)
    try reader.start()
    defer { if reader.status == .reading { reader.cancelReading() } }
    while let sample = try await provider.next() { try inspect(sample) }
    guard reader.status == .completed else { throw Failure(reader.error?.localizedDescription ?? "Incomplete decode") }
}

func flashes(_ frame: Int) -> Bool { (15...17).contains(frame % 30) }

func verifyAudio(_ asset: AVAsset, _ track: AVAssetTrack) async throws {
    guard let format = try await track.load(.formatDescriptions).first?.audioStreamBasicDescription,
          format.mChannelsPerFrame == 2, format.mSampleRate == 48_000 else {
        throw Failure("Expected a 48 kHz stereo mix")
    }
    var pcm = Data()
    try await decode(asset, track, settings: [
        AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMIsFloatKey: true,
        AVLinearPCMBitDepthKey: 32, AVLinearPCMIsNonInterleaved: false
    ]) { sample in
        guard case .dataBuffer(let data) = sample.content, data.count == sample.sampleCount * 8,
              sample.presentationTimeStamp == CMTime(value: Int64(pcm.count / 8), timescale: 48_000) else {
            throw Failure("Invalid PCM or discontinuity at sample \(pcm.count / 8)")
        }
        pcm.append(contentsOf: data)
    }
    guard pcm.count == 192_000 * 8 else { throw Failure("Expected 192000 stereo samples, got \(pcm.count / 8)") }
    try pcm.withUnsafeBytes { bytes in
        let samples = bytes.bindMemory(to: Float.self)
        for channel in 0...1 {
            var offsets = [Int]()
            for flash in stride(from: 15, through: 105, by: 30) {
                let start = flash * 1600
                guard let onset = ((start - 4800)..<(start + 4800)).first(where: {
                    abs(samples[2 * $0 + channel]) > 0.1
                }) else { throw Failure("No tone near frame \(flash), channel \(channel + 1)") }
                // Sample two is the first sine value above 0.1. Allow 1 ms for codec ringing.
                let offset = onset - start - 2
                guard abs(offset) <= 48 else {
                    throw Failure("Tone at frame \(flash) shifted by \(offset) samples, channel \(channel + 1)")
                }
                offsets.append(offset)
            }
            // Measure the 1 kHz component independently of phase. Subtract its
            // power from total power to catch other tones and unexpected noise.
            for frame in 0..<120 {
                var power = 0.0, sine = 0.0, cosine = 0.0
                for i in 0..<1600 {
                    let sample = Double(samples[2 * (frame * 1600 + i) + channel])
                    let angle = .pi * Double(i) / 24
                    power += sample * sample
                    sine += sample * sin(angle)
                    cosine += sample * cos(angle)
                }
                let amplitude = hypot(sine, cosine) / 800
                let residual = sqrt(max(0, power / 1600 - amplitude * amplitude / 2))
                let expected = flashes(frame) ? 0.5 : 0
                guard abs(amplitude - expected) < 0.055, residual < 0.05 else {
                    throw Failure("Frame \(frame), channel \(channel + 1) has 1 kHz amplitude \(amplitude), residual RMS \(residual)")
                }
            }
            print("PASS  48 kHz channel \(channel + 1), four 1 kHz cues, onset errors in samples \(offsets)")
        }
    }
}

// Editors may composite SDR in encoded RGB or in linear light. Require one
// consistent calculation for every swatch and every frame, including fades.
enum Blend: String, CaseIterable {
    case encoded, rec709, gamma22, gamma24

    func reference(_ foreground: Double, _ background: Double, _ alpha: Double) -> Int {
        func linear(_ value: Double) -> Double {
            let v = value / 255
            switch self {
            case .encoded: return v
            case .rec709: return v < 0.081 ? v / 4.5 : pow((v + 0.099) / 1.099, 1 / 0.45)
            case .gamma22: return pow(v, 2.2)
            case .gamma24: return pow(v, 2.4)
            }
        }
        let v = linear(foreground) * alpha + linear(background) * (1 - alpha)
        let encoded: Double = switch self {
        case .encoded: v
        case .rec709: v < 0.018 ? v * 4.5 : 1.099 * pow(v, 0.45) - 0.099
        case .gamma22: pow(v, 1 / 2.2)
        case .gamma24: pow(v, 1 / 2.4)
        }
        return Int((encoded * 255).rounded())
    }
}

func verifyVideo(_ asset: AVAsset, _ track: AVAssetTrack) async throws {
    let slate = [11, 21, 37], white = [255, 255, 255], cyan = [0, 220, 255]
    var worst: [Blend: (error: Int, detail: String)] = [:]
    var frame = 0
    try await decode(asset, track, settings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]) { sample in
        guard case .pixelBuffer(let pixels) = sample.content, frame < 120,
              sample.presentationTimeStamp == CMTime(value: Int64(frame), timescale: 30) else {
            throw Failure("Missing frame or incorrect presentation time at frame \(frame)")
        }
        try pixels.accessUnsafeRawPlaneBytes { planes in
            guard let (plane, bytes) = planes.first, plane.size.width == 1280, plane.size.height == 720 else {
                throw Failure("Expected 1280 × 720 pixels")
            }
            func rgb(_ x: Int, _ y: Int) -> [Int] {
                let i = y * plane.bytesPerRow + x * 4
                return [2, 1, 0].map { Int(bytes[i + $0]) }
            }
            func expect(_ x: Int, _ y: Int, _ expected: [Int], tolerance: Int = 12) throws {
                let color = rgb(x, y)
                guard zip(color, expected).allSatisfy({ abs($0 - $1) <= tolerance }) else {
                    throw Failure("Frame \(frame) at (\(x), \(y)) has RGB \(color), expected \(expected) ±\(tolerance)")
                }
            }
            try expect(32, 32, slate)
            try expect(96, 96, flashes(frame) ? white : slate)
            try expect(Int(68.8 + 9.6 * Double(frame)), 192, flashes(frame) ? white : cyan, tolerance: 28)
            let fade = min(1, Double(frame) / 24, Double(119 - frame) / 24)
            func probe(_ x: Int, _ foreground: [Int], _ opacity: Double) {
                let actual = rgb(x, 416)
                for model in Blend.allCases {
                    let expected = zip(foreground, slate).map { model.reference(Double($0), Double($1), opacity * fade) }
                    let error = zip(actual, expected).map { abs($0 - $1) }.max() ?? 0
                    if error > (worst[model]?.error ?? -1) {
                        worst[model] = (error, "frame \(frame), x=\(x), RGB \(actual), expected \(expected)")
                    }
                }
            }
            probe(96, white, 1)
            probe(160, white, 0.5)
            probe(224, cyan, 1)
            probe(288, cyan, 0.5)
            for x in stride(from: 348, through: 564, by: 36) {
                probe(x, white, (583.5 - Double(x)) / 256)
            }
            if [0, 12, 60, 107, 119].contains(frame) {
                print("Frame \(frame) RGB  white \(rgb(96, 416))  white 50% \(rgb(160, 416))  cyan 50% \(rgb(288, 416))")
            }
            if frame == 60 {
                var solids = 0
                for y in 480..<560 {
                    for x in 110..<540 where rgb(x, y).allSatisfy({ $0 > 230 }) { solids += 1 }
                }
                guard solids > 2000 else { throw Failure("Missing white title text at frame 60") }
            }
        }
        frame += 1
    }
    guard frame == 120, let best = worst.min(by: { $0.value.error < $1.value.error }) else {
        throw Failure("Expected 120 frames, got \(frame)")
    }
    print("PASS  120 frames at 30 fps, moving cursor and flashes at frames 15, 45, 75 and 105")
    guard best.value.error <= 14 else {
        throw Failure("Composite mismatch, closest model \(best.key.rawValue), max error \(best.value.error) at \(best.value.detail)")
    }
    print("PASS  Title, gradient, partial opacity and fades, \(best.key.rawValue) blend, max RGB error \(best.value.error)/255")
}

do {
    guard CommandLine.arguments.count == 2 else {
        throw Failure("Usage: swift scripts/final-cut/verify-export.swift <export.mov>")
    }
    let asset = AVURLAsset(url: URL(fileURLWithPath: CommandLine.arguments[1]))
    let videos = try await asset.loadTracks(withMediaType: .video)
    let audios = try await asset.loadTracks(withMediaType: .audio)
    guard videos.count == 1, audios.count == 1, try await asset.load(.duration) == CMTime(value: 4, timescale: 1) else {
        throw Failure("Expected four seconds with one video and one stereo audio track")
    }
    try await verifyVideo(asset, videos[0])
    try await verifyAudio(asset, audios[0])
} catch {
    FileHandle.standardError.write(Data("FAIL  \(error.localizedDescription)\n".utf8))
    exit(1)
}
