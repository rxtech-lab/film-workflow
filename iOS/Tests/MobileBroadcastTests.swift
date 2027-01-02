import XCTest
import AVFoundation
import SwiftData
import SwiftUI
@testable import FilmStudio

@MainActor
final class MobileBroadcastTests: XCTestCase {
    func testWebRTCOutputSheet() async throws {
        _ = try ProjectDocument.films()
        let film = try ProjectDocument.create(UUID().uuidString, format: .landscape, mode: .streaming)
        let package = film.storage.packageURL
        addTeardownBlock { @MainActor in
            try film.container.erase()
            try FileManager.default.removeItem(at: package)
        }
        let desk = BroadcastDesk(document: film)
        desk.show.output.mode = .stream
        desk.show.output.destination = .webRTC
        desk.save()
        let reopened = BroadcastDesk(document: try ProjectDocument.open(package))
        XCTAssertEqual(reopened.show.output.destination, .webRTC)
        XCTAssertTrue(reopened.show.output.whipURL.isEmpty)
        XCTAssertFalse(reopened.outputs.isActive)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        window.isHidden = false
        defer { window.isHidden = true }
        let host = UIHostingController(rootView: MobileOutputSheet(desk: reopened))
        window.rootViewController?.present(host, animated: false)
        try await Task.sleep(for: .milliseconds(500))
        let view = try XCTUnwrap(host.view)
        let image = UIGraphicsImageRenderer(bounds: view.bounds).image { _ in
            view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
        }
        let shot = XCTAttachment(image: image)
        shot.name = "WHIP-Mobile"
        shot.lifetime = .keepAlways
        add(shot)
    }

    func testAudienceTableSheet() async throws {
        let table = LiveAppTable(name: "Round standings", columns: [
            .init(id: "team", label: "Team", kind: .choice, options: ["Harbor", "Canyon", "Glacier"]),
            .init(id: "points", label: "Points", kind: .number),
            .init(id: "note", label: "Host note", kind: .text)
        ], rankBy: "points")
        let app = LiveApp(id: "11111111-2222-3333", code: "abcd2345", url: "https://cut.flowcy.dev/live/abcd2345",
                          title: "Summit Cup", status: .open, fields: [], table: table)
        let loaded = expectation(description: "Read private entries through the operator account")
        let api = LiveAppAPI(send: { method, path, _ in
            XCTAssertEqual(method, "GET")
            XCTAssertEqual(path, "apps/11111111-2222-3333/table/0")
            loaded.fulfill()
            return Data(#"""
                {"total":4,"rows":[
                  {"team":"Glacier","points":98,"note":"Ready for the final"},
                  {"team":"Harbor","points":91,"note":"Second attempt"},
                  {"team":"Canyon","points":87.5,"note":""},
                  {"team":"Glacier","points":74,"note":"Two rounds left"}
                ]}
                """#.utf8)
        }, fetch: { _ in XCTFail("Unexpected public request"); return Data() })
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: LiveAppTableSheet(app: app, table: table, api: api))
        window.rootViewController = UIViewController()
        window.isHidden = false
        defer { window.isHidden = true }
        host.modalPresentationStyle = .formSheet
        window.rootViewController?.present(host, animated: false)
        await fulfillment(of: [loaded], timeout: 5)
        try await Task.sleep(for: .milliseconds(500))
        let view = try XCTUnwrap(host.view)
        let image = UIGraphicsImageRenderer(bounds: view.bounds).image { _ in
            view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
        }
        let shot = XCTAttachment(image: image)
        shot.name = "AudienceTable"
        shot.lifetime = .keepAlways
        add(shot)
    }

    func testStreamingProjectAndSourceRoundTrip() throws {
        _ = try ProjectDocument.films()
        let film = try ProjectDocument.create(UUID().uuidString, format: .landscape, mode: .streaming)
        let package = film.storage.packageURL
        addTeardownBlock { @MainActor in
            try film.container.erase()
            try FileManager.default.removeItem(at: package)
        }
        let desk = BroadcastDesk(document: film)
        XCTAssertNil(desk.loadFailure)
        desk.putSource(.init(name: "Guest", kind: .webRTC, locator: "https://example.org/guest/whep"))
        desk.putSource(.init(name: "USB", kind: .uvc, locator: "external-id"))
        desk.save()
        let reopened = try ProjectDocument.open(package)
        XCTAssertEqual(reopened.mode, .streaming)
        let restored = BroadcastDesk(document: reopened)
        XCTAssertFalse(restored.running)
        XCTAssertTrue(restored.director.paused)
        XCTAssertTrue(restored.director.grants.isEmpty)
        XCTAssertEqual(restored.edited.sources, desk.edited.sources)
        XCTAssertFalse(restored.outputs.isActive)
        XCTAssertEqual(restored.director.agent?.isEnabled, false)
        restored.director.agent?.isEnabled = true
        restored.director.set(.generate, true)
        restored.save()
        let saved = BroadcastDesk(document: reopened)
        XCTAssertEqual(saved.director.agent?.isEnabled, true)
        XCTAssertEqual(saved.show.director?.updatesStreamDirectly, false)
        XCTAssertNotNil(saved.director.grants[.generate])
        XCTAssertTrue(saved.director.paused)
        XCTAssertNil(saved.director.ticket(.generate))
    }

    func testRecordingProgramToLocalMovie() async throws {
        let output = BroadcastOutputs()
        var settings = BroadcastOutputSettings()
        settings.mode = .record
        settings.recordingFolder = .temporaryDirectory
        try output.start(settings: settings, key: "")
        let file = try XCTUnwrap(output.recordingURL)
        defer { try? FileManager.default.removeItem(at: file) }
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, BroadcastFrame.width, BroadcastFrame.height, kCVPixelFormatType_32BGRA, nil, &buffer)
        let image = try XCTUnwrap(buffer)
        for tick in 0..<18 {
            output.feed.submit(BroadcastFrame(video: image, audio: BroadcastSamples.mix(tick: tick, tracks: []),
                                              time: CMTime(value: Int64(tick), timescale: 30)))
            try await Task.sleep(for: .milliseconds(34))
        }
        await output.stopAll()
        XCTAssertNil(output.recordingError)
        let movie = AVURLAsset(url: file)
        let video = try await movie.loadTracks(withMediaType: .video)
        let audio = try await movie.loadTracks(withMediaType: .audio)
        XCTAssertEqual(video.count, 1)
        XCTAssertEqual(audio.count, 1)
    }

    func testOnDeviceDirectorIfAvailable() async throws {
        if let reason = DirectorAgent.unavailable { throw XCTSkip(reason) }
        let agent = DirectorAgent()
        agent.isEnabled = true
        let cue = try await agent.interpret(.init(
            phrases: ["Please switch the live scene to Studio now."], earlier: [],
            scenes: ["Studio", "Beach"], graphics: []
        ), for: UUID())
        XCTAssertEqual(cue, .change("Studio"))
    }

    func testCommandsRespectRevocationAndOnlyReadyScenes() async {
        let director = BroadcastDirector(match: { _, _ in XCTFail("Unexpected topic matcher"); return nil },
                                         agent: DirectorAgent())
        let scene = BroadcastScene(name: "Studio")
        var cuts = [UUID]()
        let actions = BroadcastDirector.Actions(readyScenes: [scene],
            change: { cuts.append($0); return true },
            generate: { _, _ in throw CancellationError() }, stage: { _ in }, ready: { _ in false },
            preview: { _ in false })
        director.resume()
        director.receive("Take Studio", actions: actions)
        XCTAssertTrue(cuts.isEmpty)
        director.set(.change, true)
        director.receive("Take Missing", actions: actions)
        XCTAssertTrue(cuts.isEmpty)
        director.receive("Take Studio", actions: actions)
        XCTAssertEqual(cuts, [scene.id])
        let ticket = director.ticket(.change)
        director.set(.change, false)
        director.set(.change, true)
        XCTAssertFalse(director.valid(ticket))
        director.pause()
        director.receive("Take Studio", actions: actions)
        XCTAssertEqual(cuts.count, 1)
    }

    private func eventually(_ what: String, _ condition: () -> Bool) async throws {
        for _ in 0..<200 where !condition() { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(condition(), what)
    }

    /// Bright pixels in a part of the picture, given in fractions of it.
    private func light(_ image: CGImage?, in area: CGRect) throws -> Int {
        let image = try XCTUnwrap(image), width = 160, height = 90
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let context = try XCTUnwrap(CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        var count = 0
        for y in Int(area.minY * 90)..<Int(area.maxY * 90) {
            for x in Int(area.minX * 160)..<Int(area.maxX * 160) where pixels[(y * width + x) * 4] > 90 { count += 1 }
        }
        return count
    }

    func testRotatedGraphicPlacementKeepsThePaintedCornersInPreview() {
        var title = BroadcastSource(name: "Title", kind: .image, locator: "title.png")
        title.frame = CGRect(x: 0, y: 0, width: 0.32, height: 0.2)
        for angle in [0.0, -36.0, 90.0, 145.0] {
            title.angle = angle
            let placed = title.positioned(x: 1, y: 0)
            XCTAssertEqual(placed.frame.size, title.frame.size)
            let width = CGFloat(BroadcastFrame.width), height = CGFloat(BroadcastFrame.height)
            let pixels = placed.frame.applying(CGAffineTransform(scaleX: width, y: height))
            let transform = CGAffineTransform(translationX: pixels.midX, y: pixels.midY)
                .rotated(by: angle * .pi / 180).translatedBy(x: -pixels.midX, y: -pixels.midY)
            let bounds = pixels.applying(transform)
            XCTAssertLessThanOrEqual(bounds.maxX, width * 0.95 + 0.001)
            XCTAssertEqual(bounds.minY, height * 0.05, accuracy: 0.001)
        }
    }

    func testGraphicsAreDrawnLiveEditedAndCombined() async throws {
        _ = try ProjectDocument.films()
        let film = try ProjectDocument.create(UUID().uuidString, format: .landscape, mode: .streaming)
        let package = film.storage.packageURL
        addTeardownBlock { @MainActor in
            try film.container.erase()
            try FileManager.default.removeItem(at: package)
        }
        let votes = Votes()
        let desk = BroadcastDesk(document: film, apps: votes.api)
        desk.open()
        desk.putSource(try await BroadcastGraphics.prepare(".", animated: false, in: film))
        desk.start()
        try await eventually("preview") { desk.ready(desk.edited) && desk.programImage != nil }
        desk.take()
        XCTAssertTrue(desk.canStart)

        // Drawn by MotionSwift on the device, without a movie.
        let title = try await BroadcastGraphics.prepare("Maya", animated: false, in: film)
        XCTAssertEqual(title.kind, .motion)
        desk.stage(title, select: true)
        var top = try XCTUnwrap(desk.show.staged.first)
        top.frame = CGRect(x: 0, y: 0, width: 1, height: 0.4)
        desk.setLayer(top)
        let band = CGRect(x: 0, y: 0, width: 1, height: 0.4)
        try await eventually("title ready") { desk.canTake }
        XCTAssertTrue(desk.liveOverlays.isEmpty)
        desk.take()
        XCTAssertEqual(desk.liveOverlays, [top])
        try await eventually("drawn") { ((try? light(desk.programImage, in: band)) ?? 0) > 5 }

        // An edit waits for the operator.
        let file = BroadcastGraphics.folder(of: top, in: film).appending(path: "src/Composition.tsx")
        try String(contentsOf: file, encoding: .utf8).replacingOccurrences(of: "\"Maya\"", with: "\"Maya Chen\"")
            .write(to: file, atomically: true, encoding: .utf8)
        try desk.reloadGraphic(top)
        let edited = try XCTUnwrap(desk.show.staged.first)
        XCTAssertEqual(desk.previewedGraphics, [edited])
        XCTAssertEqual(desk.liveOverlays, [top])

        // A vote adds its results and QR code, and they combine with the title.
        let vote = try XCTUnwrap(LiveAppDraft.vote("Which map?", options: ["Harbor", "Canyon"]))
        let graphics = try await desk.publish(vote)
        XCTAssertEqual(desk.show.staged.count, 3)
        XCTAssertEqual(desk.announced?.code, "abcd2345")
        try await eventually("polled") { desk.audience.results["abcd2345"]?.total == 4 }
        desk.combine(Set(graphics), named: "Vote")
        let group = try XCTUnwrap(desk.show.staged.last)
        XCTAssertEqual(group.kind, .group)
        XCTAssertEqual(group.parts.count, 2)
        try await eventually("group ready") { desk.canTake }
        XCTAssertEqual(desk.liveOverlays, [top])
        desk.take()
        XCTAssertEqual(desk.liveOverlays, [edited, group])
        try await eventually("results drawn") { ((try? light(desk.programImage, in: CGRect(x: 0, y: 0, width: 1, height: 1))) ?? 0) > 200 }
        desk.stop()
    }

    private struct Votes {
        var api: LiveAppAPI {
            let app = LiveApp(id: "11111111-2222-3333", code: "abcd2345", url: "https://cut.flowcy.dev/live/abcd2345", title: "Which map?",
                              status: .open, fields: LiveAppDraft.vote("Which map?", options: ["Harbor", "Canyon"])!.fields)
            return LiveAppAPI(send: { _, _, _ in try JSONEncoder().encode(["app": app]) }, fetch: { _ in
                var data = app.empty
                data.total = 4
                data.fields[0].options[1] = .init(id: "option2", label: "Canyon", count: 4, share: 1)
                return try JSONEncoder().encode(data)
            })
        }
    }
}
