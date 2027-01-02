@preconcurrency import AVFoundation
import Foundation
import XCTest
@preconcurrency import WebRTC
#if os(iOS)
@testable import FilmStudio
#else
@testable import film_workflow
#endif

/// Intercept only this publisher's signaling. The peer connections, encoders
/// and RTP media flow are real, with no streaming service or capture devices.
nonisolated private final class WHIPTestServer: URLProtocol, @unchecked Sendable {
    @MainActor static var answer: ((URLRequest) async throws -> (Int, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        Task { @MainActor in
            do {
                guard let answer = Self.answer else { throw URLError(.cancelled) }
                let (status, data) = try await answer(request)
                let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil,
                    headerFields: ["Content-Type": "application/sdp", "Location": "/session/123"])!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
            } catch {
                client?.urlProtocol(self, didFailWithError: error)
            }
        }
    }
}

@MainActor final class WHIPPublisherTests: XCTestCase {
    private var configuration: URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [WHIPTestServer.self]
        return config
    }

    func testRejectedOfferStopsOnlyTheStream() async throws {
        let config = configuration
        let outputs = BroadcastOutputs(makeWHIP: { WHIPPublisher(destination: $0, configuration: config) })
        defer { outputs.stopStreaming(); WHIPTestServer.answer = nil }
        var settings = BroadcastOutputSettings()
        settings.mode = .both
        settings.destination = .webRTC
        settings.whipURL = "https://media.example/private/whip"
        settings.recordingFolder = .temporaryDirectory
        var requests = 0
        WHIPTestServer.answer = { request in
            requests += 1
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            return (401, Data())
        }
        try outputs.start(settings: settings, key: "")
        XCTAssertEqual(outputs.streamStatus, "Connecting")
        let file = try XCTUnwrap(outputs.recordingURL)
        defer { try? FileManager.default.removeItem(at: file) }
        var pixel: CVPixelBuffer?
        CVPixelBufferCreate(nil, BroadcastFrame.width, BroadcastFrame.height, kCVPixelFormatType_32BGRA, nil, &pixel)
        let image = try XCTUnwrap(pixel)
        for tick in 0..<180 {
            outputs.feed.submit(BroadcastFrame(video: image, audio: BroadcastSamples.mix(tick: tick, tracks: []),
                                               time: CMTime(value: Int64(tick), timescale: 30)))
            try await Task.sleep(for: .milliseconds(34))
            if tick >= 16 && !outputs.isStreaming { break }
        }
        XCTAssertEqual(requests, 1)
        XCTAssertFalse(outputs.isStreaming)
        XCTAssertTrue(outputs.streamError?.contains("401") == true)
        XCTAssertFalse(outputs.streamError?.contains("private") == true)
        XCTAssertTrue(outputs.isRecording)
        await outputs.stopRecording()
        XCTAssertNil(outputs.recordingError)
        let tracks = try await AVURLAsset(url: file).loadTracks(withMediaType: .video)
        XCTAssertEqual(tracks.count, 1)
    }

    func testProgramReachesPeerAndStops() async throws {
        let destination = try WHIPDestination(url: "https://media.example/private/whip", token: "test-token")
        let publisher = WHIPPublisher(destination: destination, configuration: configuration)
        let sink = publisher.makeSink()
        let receiver = WHIPMedia()
        let config = RTCConfiguration()
        config.sdpSemantics = .unifiedPlan
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        let peer = try XCTUnwrap(receiver.factory.peerConnection(with: config, constraints: constraints, delegate: nil))
        defer { publisher.stop(); peer.close(); WHIPTestServer.answer = nil }
        let live = expectation(description: "WebRTC connected")
        let retry = expectation(description: "New offer after a network failure")
        let deleted = expectation(description: "WHIP resource deleted")
        var firstOffer = true
        WHIPTestServer.answer = { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-token")
            if request.httpMethod == "DELETE" {
                XCTAssertEqual(request.url?.absoluteString, "https://media.example/session/123")
                deleted.fulfill()
                return (204, Data())
            }
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/sdp")
            if firstOffer {
                firstOffer = false
                throw URLError(.networkConnectionLost)
            }
            var body = request.httpBody ?? Data()
            if let stream = request.httpBodyStream {
                stream.open()
                defer { stream.close() }
                var bytes = [UInt8](repeating: 0, count: 8192)
                while stream.hasBytesAvailable {
                    let n = stream.read(&bytes, maxLength: bytes.count)
                    guard n > 0 else { break }
                    body.append(contentsOf: bytes.prefix(n))
                }
            }
            let offer = String(decoding: body, as: UTF8.self)
            XCTAssertEqual(offer.components(separatedBy: "a=sendonly").count, 3)
            XCTAssertTrue(offer.contains("a=candidate:"))
            try await peer.setRemoteDescription(RTCSessionDescription(type: .offer, sdp: offer))
            let answer = try await peer.answer(for: constraints)
            try await peer.setLocalDescription(answer)
            let deadline = ContinuousClock.now + .seconds(5)
            while peer.iceGatheringState != .complete && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(30))
            }
            return (201, Data(try XCTUnwrap(peer.localDescription).sdp.utf8))
        }
        publisher.start { state in
            switch state {
            case .reconnecting: retry.fulfill()
            case .live: live.fulfill()
            case .failed(let message): XCTFail(message)
            }
        }
        await fulfillment(of: [retry, live], timeout: 15, enforceOrder: true)
        var pixel: CVPixelBuffer?
        CVPixelBufferCreate(nil, BroadcastFrame.width, BroadcastFrame.height, kCVPixelFormatType_32BGRA, nil, &pixel)
        let image = try XCTUnwrap(pixel)
        let audio = BroadcastSamples.mix(tick: 0, tracks: [])
        for i in 0..<BroadcastFrame.samples {
            for c in 0...1 { audio.floatChannelData![c][i] = Float(sin(Double(i) * .pi / 20)) * 0.5 }
        }
        let playout = try XCTUnwrap(receiver.audio.playout)
        var captured = [Int16]()
        var sample = [Int16](repeating: 0, count: 480)
        var timestamp = AudioTimeStamp()
        timestamp.mFlags = .sampleTimeValid
        var flags = AudioUnitRenderActionFlags()
        for tick in 0..<40 {
            sink.submit(BroadcastFrame(video: image, audio: audio, time: CMTime(value: Int64(tick), timescale: 30)))
            for _ in 0..<(tick % 3 == 0 ? 4 : 3) {
                try await Task.sleep(for: .milliseconds(10))
                sample.withUnsafeMutableBytes { bytes in
                    var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                        mNumberChannels: 1, mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress))
                    _ = playout(&flags, &timestamp, 0, 480, &list)
                }
                timestamp.mSampleTime += 480
                captured.append(contentsOf: sample)
            }
        }
        let tail = captured.suffix(24000)
        let crossings = zip(tail, tail.dropFirst()).filter { $0 < 0 && $1 >= 0 }.count
        // The test tone has 40 samples per cycle at 48 kHz. Check the decoded
        // signal as well as packet counts so silent or partial audio fails.
        XCTAssertEqual(Double(crossings * 2), 1200, accuracy: 120)
        XCTAssertGreaterThan(tail.max() ?? 0, 1000)
        let stats = await peer.statistics().statistics.values.filter { $0.type == "inbound-rtp" }
        for kind in ["audio", "video"] {
            let track = try XCTUnwrap(stats.first { $0.values["kind"] as? String == kind })
            let packets = try XCTUnwrap(track.values["packetsReceived"] as? NSNumber)
            XCTAssertGreaterThan(packets.intValue, 5, kind)
            if kind == "audio" {
                let played = try XCTUnwrap(track.values["totalSamplesReceived"] as? NSNumber)
                let concealed = try XCTUnwrap(track.values["concealedSamples"] as? NSNumber)
                XCTAssertGreaterThan(played.intValue - concealed.intValue, 48_000)
            } else {
                XCTAssertGreaterThan((track.values["framesDecoded"] as? NSNumber)?.intValue ?? 0, 0)
            }
        }
        publisher.stop()
        await fulfillment(of: [deleted], timeout: 4)
    }
}
