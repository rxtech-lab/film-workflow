import FoundationModels
import RxAgentSDK
import SwiftData
import XCTest
import VideoEditorCore
@testable import FilmStudio

@MainActor
final class FilmAgentTests: XCTestCase {
    private func makeSession() throws -> EditingSession {
        _ = try ProjectDocument.films()
        let film = try ProjectDocument.create(UUID().uuidString, format: .landscape)
        let package = film.storage.packageURL
        let sequence = try XCTUnwrap(film.context.fetch(FetchDescriptor<SequenceProject>()).first)
        let session = EditingSession(film: film, sequence: sequence)
        addTeardownBlock { @MainActor in
            session.player.unload()
            try film.container.erase()
            try FileManager.default.removeItem(at: package)
        }
        return session
    }

    private func makeDefaults() throws -> UserDefaults {
        let name = UUID().uuidString
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        return try XCTUnwrap(UserDefaults(suiteName: name))
    }

    private func call(_ name: String, _ input: [String: JSONValue] = [:], _ session: EditingSession) async throws -> AgentToolResult {
        let tool = try XCTUnwrap(FilmTools.all(for: session).first { $0.name == name })
        return await tool.call(.object(input), context: AgentToolContext(threadID: AgentThreadID(), workingDirectory: .temporaryDirectory))
    }

    private func waitUntilIdle(_ agent: Agent, seconds: Int) async throws {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while agent.phase.isBusy, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(30)) }
        XCTAssertFalse(agent.phase.isBusy)
    }

    func testOnlyFlowcyAndAppleEnginesExist() throws {
        let defaults = try makeDefaults()
        let film = FilmAgent(session: try makeSession(), defaults: defaults)
        XCTAssertEqual(film.agent.clients.map(\.id), ["flowcy", .foundationModels])
        XCTAssertEqual(film.engine, .apple)
        XCTAssertNil(film.agent.model)
        film.useFlowcy("some/model")
        XCTAssertEqual(film.agent.activeClientID, "flowcy")
        XCTAssertEqual(film.agent.model, "some/model")
        XCTAssertFalse(film.ready, "Flowcy needs an account")
        // Signed out must not quietly move the conversation to another engine.
        XCTAssertEqual(film.engine, .flowcy)
        XCTAssertEqual(FilmAgent(session: try makeSession(), defaults: defaults).engine, .flowcy)
        film.useApple()
        XCTAssertEqual(film.agent.activeClientID, .foundationModels)
        XCTAssertNil(film.agent.model)
    }

    func testFlowcyUsesCloudInEveryBuild() {
        XCTAssertEqual(BackendConfig.flowcyBaseURL.absoluteString, "https://flowcy.dev")
    }

    func testToolsEditTheTimeline() async throws {
        let session = try makeSession()
        var result = try await call("add_caption", ["text": .string("Hello"), "start": .number(1), "duration": .number(4)], session)
        XCTAssertFalse(result.isError, result.content)
        let first = try XCTUnwrap(session.timeline.allClips.first)
        let id = FilmTools.shortID(first.id.uuidString)
        XCTAssertEqual(first.start, 1)

        result = try await call("split_clip", ["clip": .string(id), "time": .number(3)], session)
        XCTAssertFalse(result.isError, result.content)
        XCTAssertEqual(session.timeline.allClips.count, 2)
        // Both halves share a name, so a name alone is ambiguous.
        result = try await call("remove_clip", ["clip": .string("Hello")], session)
        XCTAssertTrue(result.isError)

        result = try await call("remove_clip", ["clip": .string(id), "close_gap": .bool(true)], session)
        XCTAssertFalse(result.isError, result.content)
        XCTAssertEqual(session.timeline.allClips.count, 1)
        result = try await call("undo", [:], session)
        XCTAssertFalse(result.isError, result.content)
        XCTAssertEqual(session.timeline.allClips.count, 2)

        result = try await call("update_clip", ["clip": .string(id), "start": .number(0), "duration": .number(1),
                                                "opacity": .number(0.5), "enabled": .bool(false)], session)
        XCTAssertFalse(result.isError, result.content)
        let edited = try XCTUnwrap(session.timeline.clip(id: first.id))
        XCTAssertEqual(edited.start, 0, accuracy: 0.01)
        XCTAssertEqual(edited.duration, 1, accuracy: 0.05)
        XCTAssertEqual(edited.opacity, 0.5)
        XCTAssertFalse(edited.isEnabled)
        result = try await call("view_timeline", [:], session)
        XCTAssertTrue(result.content.contains(id) && result.content.contains("disabled"), result.content)

        // The caption project itself is library media and can be reused at a chosen time.
        result = try await call("view_library", [:], session)
        XCTAssertTrue(result.content.contains("Hello"), result.content)
        result = try await call("add_clip", ["media": .string("Hello"), "start": .number(10)], session)
        XCTAssertFalse(result.isError, result.content)
        XCTAssertEqual(session.selected?.start, 10)
    }

    func testTrimKeepsTheRequestedDuration() async throws {
        let session = try makeSession()
        _ = try await call("add_caption", ["text": .string("Trim"), "start": .number(0), "duration": .number(6)], session)
        let clip = try XCTUnwrap(session.timeline.allClips.first)
        let result = try await call("update_clip", ["clip": .string("Trim"), "trim_start": .number(1), "duration": .number(3)], session)
        XCTAssertFalse(result.isError, result.content)
        XCTAssertEqual(try XCTUnwrap(session.timeline.clip(id: clip.id)).duration, 3, accuracy: 0.05)
    }

    func testBadToolInputLeavesTheTimelineAlone() async throws {
        let session = try makeSession()
        _ = try await call("add_caption", ["text": .string("Keep"), "start": .number(0), "duration": .number(3)], session)
        let before = session.timeline
        let bad: [(String, [String: JSONValue])] = [
            ("add_caption", ["text": .string(" "), "start": .number(0), "duration": .number(3)]),
            ("add_caption", ["text": .string("A"), "start": .number(-1), "duration": .number(3)]),
            ("add_caption", ["text": .string("A"), "start": .number(0), "duration": .number(900)]),
            ("update_clip", ["clip": .string("nope"), "start": .number(1)]),
            ("update_clip", ["clip": .string("Keep"), "opacity": .number(4)]),
            ("update_clip", ["clip": .string("Keep"), "volume": .number(1)]),
            ("update_clip", ["clip": .string("Keep"), "start": .string("two")]),
            ("split_clip", ["clip": .string("Keep"), "time": .number(9)]),
            ("add_clip", ["media": .string("missing")]),
        ]
        for (name, input) in bad {
            let result = try await call(name, input, session)
            XCTAssertTrue(result.isError, "\(name) \(input)")
            XCTAssertFalse(result.content.contains("Error Domain") || result.content.contains("TimelineEditError"), result.content)
        }
        XCTAssertEqual(session.timeline, before)
    }

    func testFlowcyTurnCallsTools() async throws {
        let session = try makeSession()
        let bodies = Mutexed<[Data]>([])
        let film = FilmAgent(session: session, defaults: try makeDefaults()) { body in
            let round = bodies.withLock { $0.append(body); return $0.count }
            let message = round == 1
                ? #"{"role":"assistant","content":null,"tool_calls":[{"id":"c1","type":"function","function":{"name":"add_caption","arguments":"{\"text\":\"Opening\",\"start\":0,\"duration\":2}"}}]}"#
                : #"{"role":"assistant","content":"Added the title."}"#
            return Data(#"{"choices":[{"index":0,"finish_reason":"stop","message":\#(message)}]}"#.utf8)
        }
        film.useFlowcy("flowcy/test")
        film.agent.send("Add a title")
        try await waitUntilIdle(film.agent, seconds: 10)
        XCTAssertNil(film.agent.lastError)
        XCTAssertEqual(session.timeline.allClips.map(\.source.displayName), ["Opening"])
        XCTAssertEqual(film.agent.thread.messages.last?.plainText, "Added the title.")
        let sent = bodies.withLock { $0 }
        XCTAssertEqual(sent.count, 2)
        let first = try XCTUnwrap(JSONSerialization.jsonObject(with: sent[0]) as? [String: Any])
        XCTAssertEqual(first["model"] as? String, "flowcy/test")
        XCTAssertEqual((first["tools"] as? [Any])?.count, FilmTools.all(for: session).count)
    }

    func testFlowcyErrorIsReadable() async throws {
        let film = FilmAgent(session: try makeSession(), defaults: try makeDefaults()) { _ in throw FilmError("Needs a plan.") }
        film.useFlowcy("flowcy/test")
        film.agent.send("Hi")
        try await waitUntilIdle(film.agent, seconds: 10)
        XCTAssertEqual(film.agent.lastError?.description.hasSuffix("Needs a plan."), true)
    }

    func testEveryToolHasAnAppleSchema() throws {
        let (_, output) = AsyncStream<AgentEvent>.makeStream()
        let context = AgentToolContext(threadID: AgentThreadID(), workingDirectory: .temporaryDirectory)
        for tool in FilmTools.all(for: try makeSession()) {
            XCTAssertNoThrow(try AppleFilmTool(tool, context: context, turn: AppleTurn(output: output), resultLimit: 100), tool.name)
        }
    }

    func testAppleTurnOrdersTextAndStopsEditsAfterCancel() async throws {
        let (events, output) = AsyncStream<AgentEvent>.makeStream()
        let turn = AppleTurn(output: output)
        turn.write("Let me")
        turn.write("Let me look")
        XCTAssertTrue(try turn.begin("1", "view_timeline", [:]))
        turn.write("Done")
        turn.closeText()
        turn.cancel()
        XCTAssertThrowsError(try turn.begin("2", "remove_clip", [:]))
        output.finish()
        var log: [String] = []
        for await event in events {
            switch event {
            case .blockStarted: log.append("open")
            case .blockEnded: log.append("close")
            case .textDelta(let text): log.append(text)
            case .toolCallStarted(_, let name): log.append(name)
            default: break
            }
        }
        XCTAssertEqual(log, ["open", "Let me", " look", "close", "view_timeline", "open", "Done", "close"])
    }

    /// Runs the real on-device model, where this simulator's Mac provides it.
    func testAppleModelEditsTheTimeline() async throws {
        try XCTSkipUnless(SystemLanguageModel.default.isAvailable, AppleFilmClient.unavailableReason ?? "")
        let session = try makeSession()
        let film = FilmAgent(session: session, defaults: try makeDefaults())
        film.agent.send("Add a caption that says Sunrise. It starts at 0 seconds and lasts 3 seconds.")
        try await waitUntilIdle(film.agent, seconds: 50)
        let transcript = film.agent.thread.messages.map { message in
            let calls = message.toolCalls.map { "\($0.name) \($0.input) -> \($0.result ?? "")" }
            return "\(message.role): \(message.plainText) \(calls)"
        }.joined(separator: "\n")
        let attachment = XCTAttachment(string: transcript)
        attachment.lifetime = .keepAlways
        add(attachment)
        XCTAssertNil(film.agent.lastError)
        XCTAssertTrue(session.timeline.allClips.contains { $0.source.displayName.contains("Sunrise") }, transcript)
    }
}
