import CoreImage
import Foundation
import Testing
@testable import film_workflow

/// Graphics drawn while the show runs, without a movie in between.
@Suite(.serialized)
struct BroadcastMotionTests {
    private static let app = LiveApp(id: "11111111-2222-3333-4444-555555555555", code: "abcd2345",
                                     url: "https://cut.flowcy.dev/live/abcd2345", title: "Next map", status: .open,
                                     fields: LiveAppDraft.vote("Which map next?", options: ["Harbor", "Canyon", "Glacier"])!.fields)

    private func folder(_ source: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try RemotionRuntime.scaffold(at: url, includeComposition: false)
        try source.write(to: url.appending(path: "src/Composition.tsx"), atomically: true, encoding: .utf8)
        return url
    }

    private func pixel(_ image: CIImage, _ x: CGFloat, _ y: CGFloat) -> [UInt8] {
        var pixel = [UInt8](repeating: 0, count: 4)
        // Canvas coordinates count from the top.
        CIContext().render(image, toBitmap: &pixel, rowBytes: 4,
                           bounds: CGRect(x: x, y: image.extent.height - 1 - y, width: 1, height: 1),
                           format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        return pixel
    }

    private func save(_ image: CIImage, _ name: String) throws {
        guard let folder = ProcessInfo.processInfo.environment["RX_BROADCAST_CAPTURE"] else { return }
        try CIContext().writePNGRepresentation(of: image, to: URL(fileURLWithPath: folder).appending(path: name + ".png"),
                                               format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
    }

    @Test func resultsFollowTheVotesAndTheRestStaysTransparent() async throws {
        let url = try folder(BroadcastTemplates.results(Self.app))
        defer { try? FileManager.default.removeItem(at: url) }
        let motion = try await BroadcastMotion(folder: url)
        try await motion.check(live: Self.app.empty)
        let last = Int(motion.duration * 30) - 1
        let empty = try #require(try await motion.pictures([last], live: Self.app.empty).first)
        let full = try #require(try await motion.pictures([last], live: Self.app.sample).first)
        #expect(pixel(empty, 200, 360)[3] == 0 && pixel(full, 200, 360)[3] == 0)
        // The bar of the leading choice reaches further once there are answers.
        let row: CGFloat = 40 + 48 + 34 + 2 * 66 + 38
        #expect(pixel(empty, 900, row) != pixel(full, 900, row))
        try save(full, "results")
    }

    @Test func codeCarriesExactlyTheLink() async throws {
        let url = try folder(BroadcastTemplates.code(Self.app))
        defer { try? FileManager.default.removeItem(at: url) }
        let picture = try #require(try await BroadcastMotion(folder: url).pictures([29]).first)
        try save(picture, "code")
        let black = CIImage(color: .black).cropped(to: picture.extent)
        let detector = CIDetector(ofType: CIDetectorTypeQRCode, context: nil, options: [CIDetectorAccuracy: CIDetectorAccuracyHigh])
        let found = detector?.features(in: picture.composited(over: black)).compactMap { ($0 as? CIQRCodeFeature)?.messageString }
        #expect(found == [Self.app.url])
    }

    /// Every graphic keeps a thread and a JavaScript runtime. A long show stages many.
    @Test func aRemovedGraphicStopsDrawing() async throws {
        let url = try folder(BroadcastTemplates.title("Maya", animated: true))
        defer { try? FileManager.default.removeItem(at: url) }
        weak var motion: BroadcastMotion?
        weak var stage: BroadcastStage?
        do {
            let graphic = try await BroadcastMotion(folder: url)
            try await graphic.warm(live: nil)
            let playing = graphic.stage(live: nil)
            motion = graphic
            stage = playing
            #expect(playing.isReady)
        }
        for _ in 0..<100 where motion != nil || stage != nil { try await Task.sleep(for: .milliseconds(20)) }
        #expect(motion == nil && stage == nil)
    }

    /// A frame has 33 ms. Votes arrive while a graphic is on air, so new numbers count too.
    @Test func drawsFasterThanTheShowRuns() async throws {
        let url = try folder(BroadcastTemplates.results(Self.app))
        defer { try? FileManager.default.removeItem(at: url) }
        let motion = try await BroadcastMotion(folder: url)
        try await motion.warm(live: Self.app.empty)
        let clock = ContinuousClock()
        let frames = try await clock.measure { _ = try await motion.pictures(Array(0..<60), live: Self.app.sample) } / 60
        let stage = motion.stage(live: Self.app.empty)
        var distinct = Set<ObjectIdentifier>()
        let start = clock.now
        // Play at 30 fps while results change, and count the pictures that arrive in time.
        for tick in 0..<60 {
            var data = Self.app.sample
            data.total += tick / 15
            if let image = stage.image(at: 3 + Double(tick) / 30, live: data) { distinct.insert(ObjectIdentifier(image)) }
            try await clock.sleep(until: start + .milliseconds(33 * (tick + 1)))
        }
        #expect(stage.problem == nil && frames < .milliseconds(33), "One frame took \(frames)")
        #expect(distinct.count > 5, "\(distinct.count) of 60 pictures")
    }
}
