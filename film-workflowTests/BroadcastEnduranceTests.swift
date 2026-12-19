@preconcurrency import AVFoundation
import Foundation
import Testing
@testable import film_workflow

/// Opt-in local stress test. The harness uses synthetic host-timed inputs,
/// the desk's real compositor, file writer and RTMP client, and a loopback
/// FFmpeg receiver. No camera, screen access, stream credentials or TCC needed.
/// See scripts/broadcast/README.md for setup and cue analysis.
@MainActor
struct BroadcastEnduranceTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["BROADCAST_PROBE"] != nil))
    func simultaneousOutputs() async throws {
        try await BroadcastProbe.run()
    }
}

@MainActor
enum BroadcastProbe {
    static func run() async throws {
        let env = ProcessInfo.processInfo.environment
        let folder = URL(fileURLWithPath: env["BROADCAST_PROBE"]!, isDirectory: true)
        let duration = Int(env["BROADCAST_SECONDS"] ?? "") ?? 1800
        let endpoint = "rtmp://127.0.0.1:19361/live"
        // The numbered stripe carries a 16-bit frame index.
        guard (10...2184).contains(duration) else {
            throw RecordingError.message("Choose a probe length between 10 and 2184 seconds.")
        }
        func receiver(_ name: String) throws -> Process {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: env["FFMPEG"] ?? "/opt/homebrew/bin/ffmpeg")
            process.arguments = ["-nostdin", "-loglevel", "error", "-listen", "1", "-i", endpoint + "/test",
                                 "-c", "copy", "-flush_packets", "1", "-f", "flv", folder.appendingPathComponent(name).path]
            try process.run()
            return process
        }

        var settings = BroadcastOutputSettings()
        settings.destination = .custom
        settings.mode = .both
        settings.customURL = endpoint
        settings.recordingFolder = folder
        let outputs = BroadcastOutputs()
        let feed = outputs.feed
        var preview = [Int]()
        var overlay = [UInt8]()
        let render = BroadcastRenderer(onFrame: { feed.submit($0) }, onPreview: { frame, _ in
            // The numbered cue in the top stripe also detects stale monitor frames.
            var row = [UInt8](repeating: 0, count: 1280)
            if let stripe = frame.cropping(to: CGRect(x: 0, y: 20, width: 1280, height: 1)),
               let graphic = frame.cropping(to: CGRect(x: 0, y: 620, width: 1280, height: 1)),
               let context = CGContext(data: &row, width: 1280, height: 1, bitsPerComponent: 8, bytesPerRow: 1280,
                                       space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0) {
                context.draw(stripe, in: CGRect(x: 0, y: 0, width: 1280, height: 1))
                let id = (0..<16).reduce(0) { $0 | (row[$1 * 40 + 20] > 128 ? 1 << $1 : 0) }
                preview.append(id)
                context.draw(graphic, in: CGRect(x: 0, y: 0, width: 1280, height: 1))
                overlay.append(row[400])
            }
        })
        let game = BroadcastSource(name: "Game", kind: .window, locator: "game")
        let webcam = BroadcastSource(name: "Webcam", kind: .camera, locator: "cam",
                                     frame: CGRect(x: 0.75, y: 0, width: 0.25, height: 0.25))
        let mic = BroadcastSource(name: "Microphone", kind: .microphone, locator: "mic")
        let sound = BroadcastSource(name: "Game audio", kind: .gameAudio, locator: "sound")
        let name = BroadcastSource(name: "Overlay", kind: .animation, locator: "cue.mov",
                                   frame: CGRect(x: 0, y: 0.75, width: 0.5, height: 0.25), exit: .fade)
        let items = [game, webcam, mic, sound, name]
        let inputs = items.map { BroadcastInput(key: BroadcastInputKey($0), clock: render.clock, changed: {}) }
        let table = Dictionary(uniqueKeysWithValues: inputs.map { ($0.key, $0) })
        try await inputs[4].prepare(at: folder)
        var a = BroadcastScene(name: "A", sources: [game, webcam, mic, sound])
        var b = a.duplicate(named: "B")
        b.sources[1].frame.origin.y = 0.75
        var server = try receiver("first.flv")
        defer { if server.isRunning { server.interrupt() } }
        try await Task.sleep(for: .milliseconds(250))
        guard server.isRunning else { throw RecordingError.message("Receiver failed to start.") }
        try outputs.start(settings: settings, key: "test")
        let begin = ContinuousClock.now
        render.clock.reset()
        let host = CMClockGetTime(CMClockGetHostTimeClock())
        // Avoid rounding the first host timestamp to just before clock.reset().
        let origin = host - CMTime(seconds: render.clock.time(for: host)!, preferredTimescale: 1_000_000_000)
            + CMTime(value: 500, timescale: 1_000_000_000)
        let cut = duration / 2
        let halfOutage = min(15, duration / 6)
        let count = duration * 30
        for tick in 0..<count {
            try await Task.sleep(until: begin.advanced(by: .seconds(Double(tick) / 30)), clock: .continuous)
            try autoreleasepool {
                let pts = origin + CMTime(value: Int64(tick), timescale: 30)
                inputs[0].video(try picture(tick, at: pts, camera: false))
                inputs[1].video(try picture(tick, at: pts, camera: true))
                let click = try tone(tick, at: pts)
                inputs[2].audio(click)
                inputs[3].audio(click)
                if tick % 90 == 0 {
                    a.sources.append(name)
                    b.sources.append(name)
                } else if tick % 90 == 60 {
                    a.sources.removeLast()
                    b.sources.removeLast()
                }
                render.update(program: tick < cut * 30 ? a : b, preview: a, inputs: table)
                render.draw(tick: tick)
            }
            if tick == (cut - halfOutage) * 30 { server.interrupt() }
            if tick == (cut + halfOutage) * 30 { server = try receiver("second.flv") }
            if tick % 300 == 0 {
                print("Broadcast probe", tick / 30, outputs.streamStatus, outputs.recordingStatus, preview.count)
            }
            if let error = outputs.recordingError ?? outputs.streamError { throw RecordingError.message(error) }
        }
        await outputs.stopAll()
        let monitor = zip(preview, overlay).map { "\($0),\($1)" }.joined(separator: "\n")
        try monitor.write(to: folder.appendingPathComponent("preview.csv"), atomically: true, encoding: .utf8)
        guard preview.count >= count * 95 / 100, preview.last ?? 0 >= count - 3,
              zip(preview, preview.dropFirst()).allSatisfy({ $0 < $1 }),
              ["first.flv", "second.flv"].allSatisfy({ file in
                  let url = folder.appendingPathComponent(file)
                  return ((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) > 0
              }),
              inputs.allSatisfy({ $0.problem == nil }),
              outputs.recordingError == nil, outputs.streamError == nil else {
            throw RecordingError.message("Missing input, stale preview, too many preview drops or output failure.")
        }
    }

    static func picture(_ tick: Int, at pts: CMTime, camera: Bool) throws -> CMSampleBuffer {
        var pixel: CVPixelBuffer?
        CVPixelBufferCreate(nil, 640, 360, kCVPixelFormatType_32BGRA, nil, &pixel)
        guard let pixel else { throw RecordingError.message("Cannot allocate test picture.") }
        CVPixelBufferLockBaseAddress(pixel, [])
        let bytes = CVPixelBufferGetBaseAddress(pixel)!
        let stride = CVPixelBufferGetBytesPerRow(pixel)
        // A flash each second with the simulated camera always one frame late.
        let flash = tick % 30 == (camera ? 1 : 0)
        memset(bytes, flash ? 255 : 32, stride * 360)
        for y in 0..<360 {
            let row = bytes.advanced(by: y * stride).assumingMemoryBound(to: UInt32.self)
            for x in 0..<640 {
                if !camera && y < 20 && x < 320 {
                    row[x] = (tick & (1 << (x / 20))) != 0 ? 0xffffffff : 0xff000000
                } else if y > 100 && y < 240 && abs((tick * 6) % 640 - x) < 35 {
                    row[x] = 0xff209ad0
                } else { row[x] |= 0xff000000 }
            }
        }
        CVPixelBufferUnlockBaseAddress(pixel, [])
        var format: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pixel, formatDescriptionOut: &format)
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 30), presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard let format, CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pixel,
            formatDescription: format, sampleTiming: &timing, sampleBufferOut: &sample) == noErr, let sample else {
            throw RecordingError.message("Cannot create test frame.")
        }
        return sample
    }

    static func tone(_ tick: Int, at pts: CMTime) throws -> CMSampleBuffer {
        let pcm = AVAudioPCMBuffer(pcmFormat: BroadcastFrame.format, frameCapacity: 1600)!
        pcm.frameLength = 1600
        for i in 0..<1600 {
            let level = tick % 30 == 0 ? Float(sin(Double(i) * .pi / 24)) * 0.4 : 0
            pcm.floatChannelData![0][i] = level
            pcm.floatChannelData![1][i] = level
        }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48000), presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreate(allocator: nil, dataBuffer: nil, dataReady: false, makeDataReadyCallback: nil,
            refcon: nil, formatDescription: pcm.format.formatDescription, sampleCount: 1600, sampleTimingEntryCount: 1,
            sampleTimingArray: &timing, sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sample) == noErr,
            let sample, CMSampleBufferSetDataBufferFromAudioBufferList(sample, blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil, flags: 0, bufferList: pcm.audioBufferList) == noErr,
            CMSampleBufferSetDataReady(sample) == noErr else { throw RecordingError.message("Cannot create test click.") }
        return sample
    }
}
