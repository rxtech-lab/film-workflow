import XCTest
import AVFoundation
import SwiftData
@testable import FilmStudio

@MainActor
final class MobileBroadcastTests: XCTestCase {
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
        XCTAssertFalse(restored.director.updatesStreamDirectly)
        restored.director.agent?.isEnabled = true
        restored.director.set(.show, true)
        restored.director.updatesStreamDirectly = true
        restored.save()
        let saved = BroadcastDesk(document: reopened)
        XCTAssertEqual(saved.director.agent?.isEnabled, true)
        XCTAssertTrue(saved.director.updatesStreamDirectly)
        XCTAssertNotNil(saved.director.grants[.show])
        XCTAssertTrue(saved.director.paused)
        XCTAssertNil(saved.director.ticket(.show))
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
        let actions = BroadcastDirector.Actions(readyScenes: [scene], create: { _ in false },
            change: { cuts.append($0); return true },
            generate: { _, _ in throw CancellationError() }, stage: { _ in }, ready: { _ in false },
            display: { _, _ in false })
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
}
