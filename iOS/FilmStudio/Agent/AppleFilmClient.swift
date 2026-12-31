import Foundation
import FoundationModels
import RxAgentSDK
import Synchronization

/// Runs the film tools with Apple's on-device model. The SDK's own
/// Foundation Models client is text only, so it can't edit a timeline.
nonisolated struct AppleFilmClient: AgentClient {
    let id = AgentClientID.foundationModels
    let displayName = "Apple Intelligence"
    var provider: AgentProvider { .foundationModels }
    let capabilities: AgentCapabilities = []
    private let turns = Mutexed<[UUID: Task<Void, Never>]>([:])

    static var unavailableReason: String? {
        switch SystemLanguageModel.default.availability {
        case .available: nil
        case .unavailable(.deviceNotEligible): String(localized: "This device doesn’t support Apple Intelligence.")
        case .unavailable(.appleIntelligenceNotEnabled): String(localized: "Turn on Apple Intelligence in Settings to use it here.")
        case .unavailable(.modelNotReady): String(localized: "Apple Intelligence is still downloading its model. Try again shortly.")
        case .unavailable: String(localized: "Apple Intelligence isn’t available right now.")
        }
    }

    func isAvailable() async -> Bool { Self.unavailableReason == nil }

    func send(_ request: AgentSendRequest) -> AsyncStream<AgentEvent> {
        AsyncStream { output in
            let turn = AppleTurn(output: output)
            let task = Task {
                await run(request, turn: turn)
                turns.withLock { $0[request.turnID] = nil }
                output.finish()
            }
            turns.withLock { $0[request.turnID] = task }
            output.onTermination = { reason in
                guard case .cancelled = reason else { return }
                turn.cancel()
                task.cancel()
            }
        }
    }

    func cancel(turn: UUID) async {
        let task = turns.withLock { $0.removeValue(forKey: turn) }
        task?.cancel()
        await task?.value
    }

    private func run(_ request: AgentSendRequest, turn: AppleTurn) async {
        let output = turn.output
        output.yield(.turnStarted(turnID: request.turnID))
        if let reason = Self.unavailableReason {
            output.yield(.failed(.agentReported(reason)))
            return
        }
        output.yield(.messageStarted(role: .assistant, id: nil))
        do {
            // The window is shared by instructions, tools, history and the reply.
            let budget = SystemLanguageModel.default.contextSize / 2
            let tools = try request.localTools.filter { request.permitsTool(named: $0.name) }.map {
                try AppleFilmTool($0, context: request.toolContext, turn: turn, resultLimit: budget)
            }
            let history = Self.history(request.history, limit: budget)
            do {
                try await respond(request, history: history, tools: tools, turn: turn)
            } catch where Self.isTooLong(error) && !history.isEmpty && !turn.hasStarted {
                // Nothing has been edited or shown yet, so older messages can go.
                try await respond(request, history: "", tools: tools, turn: turn)
            }
            turn.closeText()
            output.yield(.messageEnded(id: nil, usage: nil))
            output.yield(.turnEnded(TurnResult()))
        } catch {
            turn.closeText()
            if Task.isCancelled || error is CancellationError { output.yield(.failed(.cancelled)) }
            else if Self.isTooLong(error) {
                output.yield(.failed(.agentReported("This is too long for the on-device model. Start a new chat or choose a Flowcy model.")))
            } else { output.yield(.failed(.agentReported(error.localizedDescription))) }
        }
    }

    private func respond(_ request: AgentSendRequest, history: String, tools: [AppleFilmTool], turn: AppleTurn) async throws {
        let session = LanguageModelSession(tools: tools, instructions: request.contextText)
        let prompt = history.isEmpty ? request.prompt : "Earlier messages:\n\(history)\n\nCurrent request: \(request.prompt)"
        for try await partial in session.streamResponse(to: prompt) {
            try Task.checkCancellation()
            turn.write(partial.content)
        }
    }

    static func history(_ messages: [AgentMessage], limit: Int) -> String {
        let text = messages.compactMap { message -> String? in
            let text = message.plainText.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : "\(message.role == .user ? "User" : "Assistant"): \(text)"
        }.joined(separator: "\n")
        return text.count > limit ? "…" + text.suffix(limit) : text
    }

    private static func isTooLong(_ error: any Error) -> Bool {
        if #available(iOS 27.0, *), case LanguageModelError.contextSizeExceeded = error { return true }
        if case LanguageModelSession.GenerationError.exceededContextWindowSize = error { return true }
        return false
    }
}

nonisolated final class Mutexed<Value: Sendable>: Sendable {
    private let mutex: Mutex<Value>
    init(_ value: Value) { mutex = Mutex(value) }
    func withLock<Result: Sendable>(_ body: (inout Value) -> Result) -> Result {
        mutex.withLock { body(&$0) }
    }
}

/// Orders streamed text and tool calls, which arrive on different tasks.
nonisolated final class AppleTurn: Sendable {
    private struct State {
        var written = "", textOpen = false, calls = 0, cancelled = false, started = false
    }
    static let callLimit = 16
    let output: AsyncStream<AgentEvent>.Continuation
    private let state = Mutexed(State())

    init(output: AsyncStream<AgentEvent>.Continuation) { self.output = output }

    var hasStarted: Bool { state.withLock { $0.started } }
    func cancel() { state.withLock { $0.cancelled = true } }

    /// The model streams the reply so far, not the newest piece.
    func write(_ snapshot: String) {
        state.withLock {
            if !snapshot.hasPrefix($0.written) {
                close(&$0)
                $0.written = ""
            }
            let added = String(snapshot.dropFirst($0.written.count))
            guard !added.isEmpty else { return }
            if !$0.textOpen { output.yield(.blockStarted(.text)) }
            output.yield(.textDelta(added))
            $0.textOpen = true
            $0.started = true
            $0.written = snapshot
        }
    }

    func closeText() { state.withLock { close(&$0) } }

    private func close(_ state: inout State) {
        guard state.textOpen else { return }
        output.yield(.blockEnded(.text))
        state.textOpen = false
    }

    /// Returns false once the turn is stopped, so a late call can't edit the film.
    func begin(_ id: String, _ name: String, _ input: [String: JSONValue]) throws -> Bool {
        let (cancelled, allowed) = state.withLock { state in
            guard !state.cancelled else { return (true, false) }
            close(&state)
            state.started = true
            state.calls += 1
            output.yield(.toolCallStarted(id: id, name: name))
            output.yield(.toolCallInput(id: id, input: input))
            return (false, state.calls <= Self.callLimit)
        }
        if cancelled { throw CancellationError() }
        return allowed
    }
}

nonisolated struct AppleFilmTool: FoundationModels.Tool {
    private let tool: AnyAgentTool
    private let context: AgentToolContext
    private let turn: AppleTurn
    private let resultLimit: Int
    let parameters: GenerationSchema
    var name: String { tool.name }
    var description: String { tool.description }

    init(_ tool: AnyAgentTool, context: AgentToolContext, turn: AppleTurn, resultLimit: Int) throws {
        self.tool = tool
        self.context = context
        self.turn = turn
        self.resultLimit = resultLimit
        parameters = try GenerationSchema(root: Self.schema(tool.inputSchema, name: tool.name), dependencies: [])
    }

    func call(arguments: GeneratedContent) async throws -> String {
        try Task.checkCancellation()
        let input = try JSONDecoder().decode(JSONValue.self, from: Data(arguments.jsonString.utf8))
        var fields: [String: JSONValue] = [:]
        if case .object(let value) = input { fields = value }
        let id = UUID().uuidString
        var result = AgentToolResult.error("Too many tool calls. Tell the user what is done and what is left.")
        if try turn.begin(id, name, fields) { result = await tool.call(input, context: context) }
        turn.output.yield(.toolCallResult(id: id, content: result.content, isError: result.isError))
        let text = result.isError ? "Error: \(result.content)" : result.content
        return text.count > resultLimit ? text.prefix(resultLimit) + "\n…(truncated)" : text
    }

    /// The film tools' JSON Schema, in the form guided generation needs.
    static func schema(_ json: JSONValue, name: String) throws -> DynamicGenerationSchema {
        switch json["type"]?.stringValue {
        case "object":
            var fields: [String: JSONValue] = [:]
            if case .object(let value)? = json["properties"] { fields = value }
            var required: [String] = []
            if case .array(let value)? = json["required"] { required = value.compactMap(\.stringValue) }
            return DynamicGenerationSchema(name: name, properties: try fields.sorted { $0.key < $1.key }.map { key, value in
                .init(name: key, description: value["description"]?.stringValue,
                      schema: try schema(value, name: "\(name)_\(key)"), isOptional: !required.contains(key))
            })
        case "string":
            if case .array(let values)? = json["enum"] {
                return DynamicGenerationSchema(name: name, anyOf: values.compactMap(\.stringValue))
            }
            return DynamicGenerationSchema(type: String.self)
        case "number": return DynamicGenerationSchema(type: Double.self)
        case "boolean": return DynamicGenerationSchema(type: Bool.self)
        default: throw FilmError("Unsupported tool parameter \(name).")
        }
    }
}
