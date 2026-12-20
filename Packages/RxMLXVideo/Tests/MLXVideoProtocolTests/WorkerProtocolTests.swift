import Foundation
import Testing
@testable import MLXVideoProtocol

struct WorkerProtocolTests {
    @Test(arguments: [
        MLXVideoEvent.stage(.encodingPrompt),
        .step(index: 3, total: 30),
        .preview(path: "/tmp/job/preview-0.rgb", width: 832, height: 480),
        .frames(path: "/tmp/job/frames.rgb", count: 33, width: 832, height: 480, fps: 16),
        .memory(activeBytes: 12_000_000_000, peakBytes: 21_500_000_000),
        .failed(message: "Out of memory"),
        .finished,
    ])
    func eventsRoundTripAsSingleLines(event: MLXVideoEvent) throws {
        let line = event.line()
        #expect(line.last == 0x0A)
        #expect(line.dropLast().contains(0x0A) == false)
        let decoded = try JSONDecoder().decode(MLXVideoEvent.self, from: line.dropLast())
        #expect(decoded == event)
    }

    @Test func pathsAreNotEscaped() {
        let line = String(decoding: MLXVideoEvent.preview(path: "/a/b.rgb", width: 1, height: 1).line(), as: UTF8.self)
        #expect(line.contains("\"/a/b.rgb\""))
    }

    @Test func unknownEventTypeIsRejected() {
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(MLXVideoEvent.self, from: Data(#"{"type":"teleport"}"#.utf8))
        }
    }

    @Test func lineBufferKeepsPartialTails() {
        var buffer = JSONLineBuffer()
        #expect(buffer.append(Data("{\"a\":1}\n{\"b\"".utf8)).map { String(decoding: $0, as: UTF8.self) } == ["{\"a\":1}"])
        #expect(buffer.append(Data(":2}\n\n".utf8)).map { String(decoding: $0, as: UTF8.self) } == ["{\"b\":2}"])
        #expect(buffer.append(Data()).isEmpty)
    }

    @Test func lineBufferHandlesByteAtATimeInput() {
        var buffer = JSONLineBuffer()
        var lines: [Data] = []
        for byte in MLXVideoEvent.step(index: 1, total: 2).line() + MLXVideoEvent.finished.line() {
            lines += buffer.append(Data([byte]))
        }
        let events = try? lines.map { try JSONDecoder().decode(MLXVideoEvent.self, from: $0) }
        #expect(events == [.step(index: 1, total: 2), .finished])
    }

    @Test func requestRoundTrips() throws {
        let request = MLXVideoRequest(jobID: "j", modelName: "t2v-1.3B", modelDirectory: "/m", prompt: "a cat",
                                      negativePrompt: MLXVideoRequest.defaultNegativePrompt, width: 832, height: 480,
                                      frames: 33, steps: 30, seed: .max, outputDirectory: "/o", parentPID: 42)
        let decoded = try JSONDecoder().decode(MLXVideoRequest.self, from: JSONEncoder().encode(request))
        #expect(decoded == request)
        #expect(decoded.guidance == 5 && decoded.shift == 5 && decoded.disableCache)
    }

    @Test func commandsAreStableStrings() {
        #expect(MLXVideoCommand.cancel.rawValue == "cancel")
        #expect(MLXVideoCommand(rawValue: "disablePreviews") == .disablePreviews)
        #expect(MLXVideoWorkerInfo.cancelledExitCode == 75)
    }
}
