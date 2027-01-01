import AVFoundation
import CoreImage
import Testing
@testable import film_workflow

@MainActor
struct BroadcastMediaTests {
    @Test("Portrait clips retain the same rotation as a phone player")
    func portraitVideo() {
        let size = CGSize(width: 1920, height: 1080)
        let clockwise = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: size.height, ty: 0)
        let transform = BroadcastMovie.imageTransform(clockwise, size: size)
        #expect(CGRect(origin: .zero, size: size).applying(transform) == CGRect(x: 0, y: 0, width: 1080, height: 1920))
        // Top left of the original lands at the top right, in Core Image coordinates.
        #expect(CGPoint(x: 0, y: size.height).applying(transform) == CGPoint(x: 1080, y: 1920))
        #expect(BroadcastMovie.imageTransform(.identity, size: size) == .identity)
    }

    @Test("Host timestamp rounding and high-rate input do not skip 30 fps pictures")
    func pictureCadence() {
        let samples = BroadcastSamples()
        let frames = (0..<180).map { _ in CIImage(color: .blue) }
        for (index, frame) in frames.enumerated() {
            samples.append(frame, at: Double(index) / 60 + 0.000_000_001)
            if index >= 6, index.isMultiple(of: 2) {
                let target = index - 6
                #expect(samples.image(at: Double(target) / 60) === frames[target])
            }
        }
        #expect(samples.image(at: 10) === frames.last)
    }

    @Test("Delayed camera playback releases the capture device's buffers")
    func boundedCameraPool() throws {
        let clock = RecordingClock()
        let source = BroadcastSource(name: "Camera", kind: .camera, locator: "test")
        let input = BroadcastInput(key: BroadcastInputKey(source), clock: clock, changed: {})
        let attributes: [String: Any] = [
            kCVPixelBufferWidthKey as String: 16, kCVPixelBufferHeightKey as String: 16,
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ]
        let limit = [kCVPixelBufferPoolAllocationThresholdKey: 3] as CFDictionary
        var pool: CVPixelBufferPool?
        CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool)
        let camera = try #require(pool)
        let start = CMClockGetTime(CMClockGetHostTimeClock())
        for tick in 0..<12 {
            try autoreleasepool {
                var buffer: CVPixelBuffer?
                CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, camera, limit, &buffer)
                let pixel = try #require(buffer)
                CVPixelBufferLockBaseAddress(pixel, [])
                let bytes = try #require(CVPixelBufferGetBaseAddress(pixel))
                memset(bytes, tick == 8 ? 255 : 0, CVPixelBufferGetBytesPerRow(pixel) * 16)
                CVPixelBufferUnlockBaseAddress(pixel, [])
                var description: CMVideoFormatDescription?
                CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pixel, formatDescriptionOut: &description)
                let duration = CMTime(value: 1, timescale: 30)
                var timing = CMSampleTimingInfo(duration: duration, presentationTimeStamp: start + CMTime(value: Int64(tick), timescale: 30),
                                              decodeTimeStamp: .invalid)
                var result: CMSampleBuffer?
                CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pixel, formatDescription: try #require(description),
                                                         sampleTiming: &timing, sampleBufferOut: &result)
                input.video(try #require(result))
            }
        }
        let due = try #require(clock.time(for: start + CMTime(value: 8, timescale: 30)))
        let frame = try #require(input.samples.image(at: due))
        var rgba = [UInt8](repeating: 0, count: 4)
        CIContext().render(frame, toBitmap: &rgba, rowBytes: 4, bounds: CGRect(x: 5, y: 5, width: 1, height: 1),
                           format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
        #expect(rgba == [255, 255, 255, 255])
    }

    @Test("Preview edits stay off air and a disconnected webcam reveals the game")
    func independentPictures() throws {
        let clock = RecordingClock()
        let game = BroadcastSource(name: "Game", kind: .window, locator: "test")
        var camera = BroadcastSource(name: "Camera", kind: .camera, locator: "test")
        camera.entry = .fade
        camera.transitionDuration = 1
        let source = BroadcastInput(key: BroadcastInputKey(game), clock: clock, changed: {})
        let webcam = BroadcastInput(key: BroadcastInputKey(camera), clock: clock, changed: {})
        let inputs = [source.key: source, webcam.key: webcam]
        let time = CMClockGetTime(CMClockGetHostTimeClock())
        source.video(try BroadcastProbe.picture(1, at: time, camera: false))
        webcam.video(try BroadcastProbe.picture(1, at: time, camera: true))
        let before = BroadcastScene(name: "Show", sources: [game, camera])
        var edit = before
        let preview = BroadcastPicture()
        let program = BroadcastPicture()
        let context = CIContext()
        func brightness(_ image: CIImage, y: CGFloat = 300) -> UInt8 {
            var pixel: UInt32 = 0
            context.render(image, toBitmap: &pixel, rowBytes: 4,
                           bounds: CGRect(x: 500, y: y, width: 1, height: 1),
                           format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
            return UInt8(truncatingIfNeeded: pixel)
        }
        // The preview finishes its fade before the take starts its own.
        #expect(brightness(preview.compose(edit, inputs: inputs, time: 1)) < 60)
        #expect(brightness(preview.compose(edit, inputs: inputs, time: 2)) > 230)
        #expect(brightness(program.compose(before, inputs: inputs, time: 2)) < 60)
        edit.sources[1].endFrame = BroadcastSource.lowerThird
        #expect(brightness(preview.compose(edit, inputs: inputs, time: 3)) > 230)
        // The inset ends at y=50…194 in Core Image coordinates. Check the
        // revealed game and the moved camera, so dropping the layer fails.
        let moved = preview.compose(edit, inputs: inputs, time: 5)
        #expect(brightness(moved) < 60)
        #expect(brightness(moved, y: 160) > 230)
        #expect(brightness(program.compose(before, inputs: inputs, time: 5)) > 230)
        // Only the starting point changes. Replay the movement in Preview
        // while keeping the original entry fade and the program intact.
        edit.sources[1].frame = CGRect(x: 0, y: 0, width: 0.75, height: 0.75)
        #expect(brightness(preview.compose(edit, inputs: inputs, time: 5.1)) > 230)
        #expect(brightness(preview.compose(edit, inputs: inputs, time: 7)) < 60)
        #expect(brightness(program.compose(before, inputs: inputs, time: 5.1)) > 230)
        webcam.fail("Disconnected")
        webcam.video(try BroadcastProbe.picture(1, at: time, camera: true))
        #expect(webcam.problem == "Disconnected")
        #expect(brightness(program.compose(before, inputs: inputs, time: 6)) < 60)
        #expect(source.problem == nil)

        let replacement = BroadcastInput(key: webcam.key, clock: clock, changed: {})
        let reconnected = [source.key: source, replacement.key: replacement]
        let first = time + CMTime(value: 7, timescale: 1)
        let due = try #require(clock.time(for: first))
        replacement.video(try BroadcastProbe.picture(1, at: first, camera: true))
        #expect(!replacement.isReady(at: due - 0.1))
        #expect(brightness(program.compose(before, inputs: reconnected, time: due - 0.1)) < 60)
        #expect(replacement.isReady(at: due))
        #expect(brightness(program.compose(before, inputs: reconnected, time: due)) < 60)
        #expect(brightness(program.compose(before, inputs: reconnected, time: due + 1)) > 230)
    }

    @Test func opacityAndClockwiseRotationAreCompositedAroundTheCenter() throws {
        let image = CIImage(color: .white).cropped(to: CGRect(x: 0, y: 0, width: 200, height: 100))
        var source = BroadcastSource(name: "Card", kind: .image, locator: "card")
        source.frame = CGRect(x: 0.25, y: 0.4, width: 0.5, height: 0.2)
        source.layerOpacity = 0.4
        source.angle = 90
        let output = try #require(BroadcastCompositor.layer(image, source: source, elapsed: 1, movement: 0, exiting: nil))
        #expect(abs(output.extent.width - 144) < 0.01 && abs(output.extent.height - 640) < 0.01)
        #expect(abs(output.extent.midX - 640) < 0.01 && abs(output.extent.midY - 360) < 0.01)
        var pixel = [UInt8](repeating: 0, count: 4)
        CIContext().render(output, toBitmap: &pixel, rowBytes: 4, bounds: CGRect(x: 640, y: 360, width: 1, height: 1),
                           format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
        #expect(abs(Int(pixel[3]) - 102) <= 1)
        source.layerOpacity = 0
        #expect(BroadcastCompositor.layer(image, source: source, elapsed: 1, movement: 0, exiting: nil) == nil)
    }

    @Test("Mixing is aligned to the cue and respects per-source volume")
    func audioMix() throws {
        let microphone = BroadcastSamples()
        let game = BroadcastSamples()
        let click = try BroadcastProbe.tone(0, at: .zero)
        #expect(microphone.append(click, at: 1))
        #expect(game.append(click, at: 1))
        let channels = [(microphone, 1.0), (game, 0.5)]
        for tick in 29...31 {
            let mixed = BroadcastSamples.mix(tick: tick, tracks: channels)
            for channel in 0..<2 {
                let expected: Float = tick == 30 ? 0.6 : 0
                #expect(abs(mixed.floatChannelData![channel][12] - expected) < 0.001)
            }
        }
    }
}
