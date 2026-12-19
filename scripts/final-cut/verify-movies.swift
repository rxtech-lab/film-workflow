// Run on macOS 26+ with Swift 6.2+. No FFmpeg or source project required.
// swift scripts/final-cut/verify-movies.swift <folder containing one fixture pair>
import AVFoundation
import CoreImage
import Foundation

struct Failure: LocalizedError {
    let errorDescription: String?
    init(_ reason: String) { errorDescription = reason }
}

func check(_ condition: Bool, _ message: @autoclosure () -> String) throws {
    if !condition { throw Failure(message()) }
}

func decode(_ asset: AVAsset, _ track: AVAssetTrack, settings: [String: Any],
            inspect: (CMReadySampleBuffer<CMSampleBuffer.DynamicContent>) throws -> Void) async throws {
    let reader = try AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
    try check(reader.canAdd(output), "Unable to decode the test movie on this Mac")
    let provider = reader.outputProvider(for: output)
    try reader.start()
    defer { if reader.status == .reading { reader.cancelReading() } }
    while let sample = try await provider.next() { try inspect(sample) }
    try check(reader.status == .completed, reader.error?.localizedDescription ?? "Incomplete decode")
}

// The white square and 1 kHz tone should occupy exactly the same three frames.
func flashes(_ frame: Int) -> Bool { (15...17).contains(frame % 30) }

func titleOpacity(_ frame: Int) -> Double {
    min(1, Double(frame) / 24, Double(119 - frame) / 24)
}

func verifyAudio(_ asset: AVAsset, _ track: AVAssetTrack) async throws {
    let formats = try await track.load(.formatDescriptions)
    guard let stream = formats.first?.audioStreamBasicDescription,
          stream.mFormatID == kAudioFormatMPEG4AAC, stream.mSampleRate == 48_000, stream.mChannelsPerFrame == 2
    else { throw Failure("Expected 48 kHz stereo AAC") }

    // AVFoundation accounts for implicit AAC priming. Measure presented PCM and
    // its timestamps instead of assuming an encoded packet count or offset.
    var pcm = Data()
    try await decode(asset, track, settings: [
        AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMIsFloatKey: true,
        AVLinearPCMBitDepthKey: 32, AVLinearPCMIsNonInterleaved: false
    ]) { sample in
        guard case .dataBuffer(let data) = sample.content, data.count == sample.sampleCount * 8 else {
            throw Failure("Invalid PCM samples")
        }
        try check(sample.presentationTimeStamp == CMTime(value: Int64(pcm.count / 8), timescale: 48_000),
                  "Gap or overlap in audio at sample \(pcm.count / 8)")
        pcm.append(contentsOf: data)
    }
    try check(pcm.count == 192_000 * 8, "Expected 192000 decoded stereo samples, found \(pcm.count / 8)")
    var maxOnsetError = 0
    try pcm.withUnsafeBytes { bytes in
        let audio = bytes.bindMemory(to: Float.self)
        for channel in 0..<2 {
            // Sample 2 of the original sine is the first above 0.1. Check each
            // onset separately so a whole-cycle delay can't hide in the RMS.
            for flash in stride(from: 15, through: 105, by: 30) {
                let start = flash * 1600
                guard let onset = ((start - 1600)..<(start + 1600)).first(where: {
                    abs(audio[2 * $0 + channel]) > 0.1
                }) else { throw Failure("Missing tone on channel \(channel + 1) at frame \(flash)") }
                let error = onset - (start + 2)
                try check(abs(error) <= 4, "Tone at frame \(flash) shifted by \(error) samples on channel \(channel + 1)")
                maxOnsetError = max(maxOnsetError, abs(error))
            }
            for frame in 0..<120 {
                // Compare the signal to the input sine wave in every frame.
                // A muted channel, shifted tone, wrong frequency or extra beep fails.
                var error = 0.0
                for i in (frame * 1600)..<((frame + 1) * 1600) {
                    let expected = flashes(frame) ? 0.5 * sin(.pi * Double(i) / 24) : 0
                    let delta = Double(audio[2 * i + channel]) - expected
                    error += delta * delta
                }
                try check(sqrt(error / 1600) < 0.04, "Audio mismatch on channel \(channel + 1), frame \(frame)")
            }
        }
    }
    print("PASS  192000 stereo sample frames, 1 kHz tones aligned to flashes at frames 15, 45, 75 and 105"
          + " (max onset error \(maxOnsetError) samples)")
}

// Reference only. Use the decoded pixels in Core Image, disable color-space
// conversions and compare with source-over math on the original swatch values.
// Final Cut Pro's own interpretation must still be checked in its exported edit.
func verifyComposites(_ pixels: CVReadOnlyPixelBuffer, frame: Int) throws {
    let fade = titleOpacity(frame)
    let context = CIContext(options: [.workingColorSpace: NSNull()])
    try pixels.withUnsafeBuffer { buffer in
        let title = CIImage(cvPixelBuffer: buffer, options: [.colorSpace: NSNull()])
        for background in [CIColor.black, .white, .red] {
            let rgb = [background.red, background.green, background.blue].map { Double($0) * 255 }
            let composite = title.composited(over: CIImage(color: background))
            func probe(_ x: Int, _ y: Int, _ color: [Double], opacity: Double) throws {
                let alpha = opacity * fade
                let expected = zip(color, rgb).map { Int(($0 * alpha + $1 * (1 - alpha)).rounded()) } + [255]
                var pixel = [UInt8](repeating: 0, count: 4)
                // Core Image uses a bottom-left origin, unlike the source.
                let bounds = CGRect(x: x, y: 719 - y, width: 1, height: 1)
                context.render(composite, toBitmap: &pixel, rowBytes: 4, bounds: bounds, format: .RGBA8, colorSpace: nil)
                try check(zip(pixel, expected).allSatisfy { abs(Int($0) - $1) <= 7 },
                          "Frame \(frame) at (\(x), \(y)) over \(rgb) has RGBA \(pixel), expected \(expected)")
            }
            try probe(32, 32, [0, 0, 0], opacity: 0)
            try probe(96, 416, [255, 255, 255], opacity: 1)
            try probe(160, 416, [255, 255, 255], opacity: 0.5)
            try probe(288, 416, [0, 220, 255], opacity: 0.5)
            try probe(88, 558, [0, 0, 0], opacity: 0.1)
            for x in stride(from: 336, through: 576, by: 48) {
                try probe(x, 416, [255, 255, 255], opacity: (583.5 - Double(x)) / 256)
            }
        }
    }
    print("PASS  Frame \(frame) Core Image reference composites over black, white and saturated red")
}

func inspectPixels(_ pixels: CVReadOnlyPixelBuffer, frame: Int, title: Bool) throws {
    try pixels.accessUnsafeRawPlaneBytes { planes in
        guard let (plane, bytes) = planes.first, plane.size.width == 1280, plane.size.height == 720 else {
            throw Failure("Expected a 1280 × 720 BGRA frame")
        }
        func rgba(_ x: Int, _ y: Int) -> [Int] {
            let i = y * plane.bytesPerRow + x * 4
            return [2, 1, 0, 3].map { Int(bytes[i + $0]) }
        }
        func expect(_ x: Int, _ y: Int, _ expected: [Int], tolerance: Int = 6) throws {
            let actual = rgba(x, y)
            try check(zip(actual, expected).allSatisfy { abs($0 - $1) <= tolerance },
                      "Frame \(frame) at (\(x), \(y)) has RGBA \(actual), expected \(expected) ±\(tolerance)")
        }
        guard title else {
            try expect(96, 96, flashes(frame) ? [255, 255, 255, 255] : [11, 21, 37, 255], tolerance: 12)
            return
        }

        // A straight alpha fade scales only opacity. Premultiplied RGB with a
        // straight tag darkens white edges when the editor applies alpha again.
        let fade = titleOpacity(frame)
        func scaled(_ value: Double) -> Int { Int((value * fade).rounded()) }
        let full = scaled(255), half = scaled(127.5)
        try check(rgba(32, 32)[3] == 0, "Expected clear background at frame \(frame)")
        if fade == 0 {
            for x in [96, 160, 224, 288, 456] {
                try check(rgba(x, 416)[3] == 0, "Incomplete fade at frame \(frame)")
            }
            return
        }
        try expect(96, 416, [255, 255, 255, full])
        try expect(160, 416, [255, 255, 255, half])
        try expect(224, 416, [0, 220, 255, full])
        try expect(288, 416, [0, 220, 255, half])
        try expect(456, 416, [255, 255, 255, half])
        guard frame == 60 else { return }
        for x in stride(from: 336, through: 576, by: 16) {
            let alpha = 583 - x
            try expect(x, 416, [255, 255, 255, alpha])
        }
        try expect(88, 558, [0, 0, 0, 25], tolerance: 10)
        var edges = 0, solids = 0
        for y in 480..<560 {
            for x in 110..<540 {
                let color = rgba(x, y), alpha = color[3]
                if alpha > 250 { solids += 1 }
                if (32...223).contains(alpha) {
                    try check(color.prefix(3).allSatisfy { $0 > 235 },
                              "White title edge at (\(x), \(y)) has RGBA \(color)")
                    edges += 1
                }
            }
        }
        try check(solids > 2000 && edges > 100, "Missing white title or antialiased edges")
        print("PASS  Frame 60 white 50% \(rgba(160, 416)), cyan 50% \(rgba(288, 416)), shadow \(rgba(88, 558)), \(edges) edge samples")
    }
}

func verify(_ url: URL, title: Bool) async throws {
    let asset = AVURLAsset(url: url)
    let videos = try await asset.loadTracks(withMediaType: .video)
    let audios = try await asset.loadTracks(withMediaType: .audio)
    guard videos.count == 1, let track = videos.first, audios.count == (title ? 0 : 1),
          let format = try await track.load(.formatDescriptions).first,
          CMFormatDescriptionGetMediaSubType(format) == (title ? kCMVideoCodecType_AppleProRes4444 : kCMVideoCodecType_H264),
          try await asset.load(.duration) == CMTime(value: 4, timescale: 1) else {
        throw Failure("Wrong codec, duration or track layout in \(url.lastPathComponent)")
    }
    if title {
        let mode = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_AlphaChannelMode)
        try check(mode as? String == kCMFormatDescriptionAlphaChannelMode_StraightAlpha as String,
                  "Expected a straight alpha channel in the ProRes 4444 movie")
    }
    var frame = 0
    try await decode(asset, track, settings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]) { sample in
        guard case .pixelBuffer(let pixels) = sample.content, frame < 120,
              sample.presentationTimeStamp == CMTime(value: Int64(frame), timescale: 30) else {
            throw Failure("Missing frame or invalid timestamp at frame \(frame)")
        }
        try inspectPixels(pixels, frame: frame, title: title)
        if title, [12, 60, 107].contains(frame) { try verifyComposites(pixels, frame: frame) }
        frame += 1
    }
    try check(frame == 120, "Expected 120 frames, got \(frame)")
    print("PASS  \(url.lastPathComponent) · 1280 × 720 · 120 frames at 30 fps · 4 seconds")
    if let audio = audios.first { try await verifyAudio(asset, audio) }
}

do {
    guard CommandLine.arguments.count == 2 else {
        throw Failure("Usage: swift scripts/final-cut/verify-movies.swift <fixture directory>")
    }
    let folder = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
    let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
    for ext in ["mp4", "mov"] {
        let matches = files.filter { $0.pathExtension.lowercased() == ext }
        guard matches.count == 1, let url = matches.first else { throw Failure("Expected exactly one .\(ext) movie") }
        try await verify(url, title: ext == "mov")
    }
} catch {
    FileHandle.standardError.write(Data("FAIL  \(error.localizedDescription)\n".utf8))
    exit(1)
}
