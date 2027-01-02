@preconcurrency import AVFoundation
import Foundation
import Testing
import os
@testable import film_workflow

struct BroadcastOutputTests {
    @Test func whipValidatesAndKeepsPublishingURLsPrivate() throws {
        var settings = BroadcastOutputSettings()
        settings.destination = .webRTC
        settings.mode = .stream
        for url in ["", "http://server/live", "rtmps://server/live", "https://user:pass@server",
                    "https://server/whip#secret", "https://server:0/live", "https://server/whip%00"] {
            settings.whipURL = url
            #expect(throws: BroadcastOutputError.self) { try settings.validate(key: "") }
        }
        settings.whipURL = "  https://server.example/secret/whip?signature=private  "
        try settings.validate(key: "")
        try settings.validate(key: "publish.token")
        for invalid in ["Bearer token", "token\r\nAuthorization: other", String(repeating: "a", count: 4097)] {
            #expect(throws: BroadcastOutputError.self) { try settings.validate(key: invalid) }
        }
        let json = try JSONEncoder().encode(settings)
        #expect(!String(decoding: json, as: UTF8.self).contains("secret"))
        #expect(!settings.keyAccount.contains("secret"))
        let restored = try JSONDecoder().decode(BroadcastOutputSettings.self, from: json)
        #expect(restored.destination == .webRTC)
        #expect(restored.whipURL.isEmpty)
        #expect(restored.keyAccount == settings.keyAccount)
        #expect(settings.applyingSelection(to: restored).whipURL.isEmpty)
        settings.mode = .record
        settings.recordingFolder = .temporaryDirectory
        settings.whipURL = ""
        try settings.validate(key: "")
    }

    @Test func validatesOnlySelectedOutputs() throws {
        var settings = BroadcastOutputSettings()
        settings.mode = .record
        settings.recordingFolder = FileManager.default.temporaryDirectory
        settings.destination = .custom
        settings.customURL = "invalid"
        try settings.validate(key: "")

        settings.mode = .stream
        settings.recordingFolder = URL(fileURLWithPath: "/\(UUID())/missing")
        settings.customURL = "rtmp://127.0.0.1:19359/live"
        try settings.validate(key: "test")
        #expect(throws: BroadcastOutputError.self) { try settings.validate(key: "") }

        settings.mode = .both
        #expect(throws: BroadcastOutputError.self) { try settings.validate(key: "test") }
    }

    @Test func keychainAccountsFollowProjectAndDestination() throws {
        var settings = BroadcastOutputSettings()
        let youtube = settings.keyAccount
        #expect(settings.ingestURL.hasPrefix("rtmps://"))
        #expect(BroadcastOutputSettings().keyAccount != youtube)
        settings.destination = .twitch
        #expect(settings.ingestURL.hasPrefix("rtmps://"))
        #expect(settings.keyAccount != youtube)

        settings.destination = .custom
        settings.customURL = "rtmps://one.example/live"
        let account = settings.keyAccount
        let reopened = try JSONDecoder().decode(BroadcastOutputSettings.self, from: JSONEncoder().encode(settings))
        #expect(reopened.keyAccount == account)
        settings.customURL = "rtmps://two.example/live"
        #expect(settings.keyAccount != account)
    }

    @Test func hiddenCustomURLDoesNotPersistSecrets() throws {
        let saved = BroadcastOutputSettings()
        var draft = saved
        draft.customURL = "rtmps://example.org/live?key=private"
        draft.destination = .custom
        #expect(throws: BroadcastOutputError.self) { try draft.validate(key: "test") }
        draft.mode = .record
        #expect(draft.applyingSelection(to: saved).customURL == saved.customURL)
        draft.mode = .stream
        draft.destination = .youtube
        #expect(draft.applyingSelection(to: saved).customURL == saved.customURL)
    }

    @Test func validatesIngestAndSeparateKey() throws {
        let destination = try RTMPDestination(url: "rtmps://example.org/live/test/", key: "key")
        #expect(destination.app == "live/test")
        #expect(destination.port == 443)
        #expect(destination.tls)
        for address in ["https://example.org/live", "rtmp://example.org", "rtmp://example.org:0/app",
                        "rtmp://user:pass@example.org/app", "rtmp://example.org/live#token",
                        "rtmps://example.org/live?secret=key", "rtmp://example.org/app%00"] {
            #expect(throws: BroadcastOutputError.self) { try RTMPDestination(url: address, key: "test") }
        }
        for key in ["", "trailing ", "key\0suffix", String(repeating: "a", count: 4097)] {
            #expect(throws: BroadcastOutputError.self) { try RTMPDestination(url: "rtmp://example.org/live", key: key) }
        }
    }

    @Test func parsesInterleavedChunksAndExtendedTimestamps() throws {
        let body = Data(repeating: 42, count: 300)
        let video = RTMPWire.message(body, type: 9, channel: 6, stream: 1, time: 0x01000000, chunkSize: 128)
        let command = AMF0.encode([.string("_result"), .number(4), .null, .number(7)])
        let reply = RTMPWire.message(command, type: 20, channel: 3)
        var reader = RTMPReader()
        var types = [UInt8]()
        let interleaved = video.prefix(144) + reply + video.dropFirst(144)
        for byte in interleaved {
            reader.append(Data([byte]))
            if let message = try reader.next() {
                types.append(message.type)
                if message.type == 20 {
                    let parsed = try #require(AMF0.reply(message.payload))
                    #expect(parsed.transaction == 4)
                    #expect(parsed.stream == 7)
                } else {
                    #expect(message.payload == body)
                }
            }
        }
        #expect(types == [20, 9])
        reader.append(RTMPWire.message(Data(count: 4), type: 1, channel: 2))
        #expect(throws: BroadcastOutputError.self) { try reader.next() }
    }

    @Test func stalledOutputHasBoundedBacklogAndDoesNotBlockSibling() throws {
        var pixel: CVPixelBuffer?
        CVPixelBufferCreate(nil, 8, 8, kCVPixelFormatType_32BGRA, nil, &pixel)
        let audio = try #require(AVAudioPCMBuffer(pcmFormat: BroadcastFrame.format, frameCapacity: 1))
        let frame = BroadcastFrame(video: try #require(pixel), audio: audio, time: .zero)
        let feed = BroadcastOutputFeed()
        let stalled = DispatchQueue(label: "broadcast.test.stalled")
        let active = DispatchQueue(label: "broadcast.test.active")
        let counts = OSAllocatedUnfairLock(initialState: (stalled: 0, active: 0, overflow: 0))
        stalled.suspend()
        feed.setNetwork(BroadcastFrameSink(queue: stalled, capacity: 2, overflow: {
            counts.withLock { $0.overflow += 1 }
        }) { _, _ in counts.withLock { $0.stalled += 1 } })
        feed.setFile(BroadcastFrameSink(queue: active, capacity: 8, overflow: {}) { _, _ in
            counts.withLock { $0.active += 1 }
        })
        for _ in 0..<8 { feed.submit(frame) }
        active.sync {}
        let before = counts.withLock { $0 }
        stalled.resume()
        stalled.sync {}
        #expect(before.stalled == 0)
        #expect(before.overflow == 1)
        #expect(before.active == 8)
        #expect(counts.withLock { $0.stalled } == 2)
    }
}
