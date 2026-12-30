import CoreGraphics
import Foundation
import FoundationModels
import ImageIO
import UniformTypeIdentifiers

/// An engine and one of its models, as picked in a Generate popover.
/// An empty model means whatever that engine defaults to.
nonisolated struct AIChoice: Codable, Hashable, Sendable {
    var backend: String
    var model: String

    init(_ backend: AgentBackend, model: String = "") {
        self.backend = backend.rawValue
        self.model = model
    }

    var engine: AgentBackend? { AgentBackend(rawValue: backend) }
}

/// The last model picked for each kind of work, shared by every film.
enum AIChoiceMemory: String {
    case text = "publish.ai.text"
    case image = "publish.ai.image"

    var last: AIChoice? {
        get { UserDefaults.standard.data(forKey: rawValue).flatMap { try? JSONDecoder().decode(AIChoice.self, from: $0) } }
        nonmutating set { UserDefaults.standard.set(newValue.flatMap { try? JSONEncoder().encode($0) }, forKey: rawValue) }
    }
}

/// One question, one answer, from any of the engines the app knows.
///
/// Not an agent turn: nothing here can touch a film. The AI director has tools
/// for that and lives in its own window.
enum PublishAI {
    /// In the order the picker lists them.
    static let textBackends: [AgentBackend] = [.subscription, .claudeCode, .codex, .openAICompatible, .appleIntelligence]

    enum Failure: LocalizedError {
        case unavailable(String)
        case unreadable
        case noImage(String?)

        var errorDescription: String? {
            switch self {
            case .unavailable(let name): return String(localized: "\(name) isn’t set up. Pick another model.")
            case .unreadable: return String(localized: "The model’s answer could not be used. Try again or pick another model.")
            case .noImage(let reply):
                guard let reply, !reply.isEmpty else { return String(localized: "No image came back. Try again or change the prompt.") }
                return String(localized: "No image came back. The model said: \(String(reply.prefix(300)))")
            }
        }
    }

    static func label(for choice: AIChoice) -> String {
        guard let engine = choice.engine else { return choice.model }
        guard !choice.model.isEmpty else { return engine.engineLabel }
        return "\(engine.engineLabel) · \(AgentModelCatalog.shared.displayName(for: choice.model, backend: engine))"
    }

    /// Whether the engine can look at pictures. The on-device model reads text only.
    static func seesImages(_ choice: AIChoice) -> Bool { choice.engine != .appleIntelligence }

    // MARK: - Text

    static func complete(_ choice: AIChoice, instructions: String, prompt: String, images: [URL] = []) async throws -> String {
        guard let engine = choice.engine else { throw Failure.unavailable(choice.backend) }
        // The keychain is slow to read, so only when something in it is needed.
        let needsConfig = engine == .openAICompatible || (choice.model.isEmpty && engine != .appleIntelligence)
        let config = needsConfig ? await Task.detached(priority: .userInitiated) { try? AppConfig.loadFromKeychain() }.value : nil
        let model = choice.model.isEmpty ? engine.model(config: config) : choice.model
        let reply: String
        switch engine {
        case .claudeCode, .codex:
            guard let executable = AgentBackendAvailability.shared.executablePath(for: engine) else { throw Failure.unavailable(engine.engineLabel) }
            reply = try await CLICompletion(isClaude: engine == .claudeCode, executable: executable, model: model)
                .run(instructions: instructions, prompt: prompt, images: images)
        case .subscription, .openAICompatible:
            let messages = [
                OpenAIRichMessage(role: "system", content: instructions),
                OpenAIRichMessage(role: "user", parts: [.text(prompt)] + images.compactMap(dataURL).map { .imageURL($0) }),
            ]
            if engine == .subscription {
                reply = try await OpenAIClient.chatWithToolsViaSubscription(messages: messages, tools: [], model: model).content ?? ""
            } else {
                guard let config, config.hasOpenAICompatibleChat else { throw Failure.unavailable(engine.engineLabel) }
                reply = try await OpenAIClient.chatWithTools(messages: messages, tools: [], endpoint: config.openAIEndpoint,
                                                            apiKey: config.openAIKey, model: model).content ?? ""
            }
        case .appleIntelligence:
            guard AgentBackendAvailability.shared.isAppleIntelligenceAvailable else { throw Failure.unavailable(engine.engineLabel) }
            // The window is a few thousand tokens for the question and the answer together.
            let session = LanguageModelSession(instructions: String(instructions.prefix(2_000)))
            reply = try await session.respond(to: String(prompt.prefix(5_000))).content
        default:
            throw Failure.unavailable(engine.engineLabel)
        }
        try Task.checkCancellation()
        let trimmed = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw Failure.unreadable }
        return trimmed
    }

    /// An answer in JSON. Asks once more when the first one cannot be read.
    static func object(_ choice: AIChoice, instructions: String, prompt: String, shape: String, images: [URL] = []) async throws -> [String: Any] {
        let contract = instructions + "\n\nReply with one JSON object and nothing else, in this shape:\n" + shape
        for _ in 0..<2 {
            let reply = try await complete(choice, instructions: contract, prompt: prompt, images: images)
            if let object = OpenAICaptionEngine.parseJSONObject(reply) { return object }
        }
        throw Failure.unreadable
    }

    private static func dataURL(_ url: URL) -> String? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return "data:\(url.pathExtension.lowercased() == "png" ? "image/png" : "image/jpeg");base64,\(data.base64EncodedString())"
    }

    // MARK: - Pictures

    /// A 16:9 picture from Flowcy's image models or Codex's own image tool.
    static func image(_ choice: AIChoice, prompt: String, reference: URL? = nil) async throws -> CGImage {
        let data: Data
        switch choice.engine {
        case .codex:
            guard let executable = AgentBackendAvailability.shared.executablePath(for: .codex) else { throw Failure.unavailable("Codex") }
            data = try await CodexImageTool.generate(executable: executable, prompt: prompt, reference: reference)
        case .subscription:
            let model = try await BackendImageClient.resolvedModel(preferred: choice.model)
            data = try await BackendImageClient.storyboard(prompt: prompt, model: model, width: 1280, height: 720).imageData
        default:
            throw Failure.unavailable(choice.engine?.engineLabel ?? choice.backend)
        }
        try Task.checkCancellation()
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw Failure.noImage(nil) }
        return image
    }
}

// MARK: - Command-line engines

/// `claude` or `codex` as a plain question-and-answer endpoint, with pictures.
///
/// `CLICaptionEngine` does the same for caption batches. This one differs in
/// attaching images, which Claude Code can only see by reading a file.
nonisolated struct CLICompletion: Sendable {
    let isClaude: Bool
    let executable: String
    let model: String

    private final class Lines: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []
        func append(_ line: String) { lock.withLock { lines.append(line) } }
        var text: String { lock.withLock { lines.joined(separator: "\n") } }
    }

    func run(instructions: String, prompt: String, images: [URL]) async throws -> String {
        // An empty folder of its own: a coding agent reads the folder it starts
        // in, and nothing on this Mac is part of the question.
        let folder = FileStorage.temporaryFileURL(extension: "")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var attached: [URL] = []
        for (index, image) in images.enumerated() {
            let copy = folder.appendingPathComponent("image-\(index + 1).\(image.pathExtension)")
            try FileManager.default.copyItem(at: image, to: copy)
            attached.append(copy)
        }
        var environment = ProcessInfo.processInfo.environment
        environment.removeValue(forKey: "FILM_WORKFLOW_MCP_TOKEN")

        if isClaude {
            let config = folder.appendingPathComponent("mcp.json")
            try Data(#"{"mcpServers":{}}"#.utf8).write(to: config)
            var arguments = ["-p", "--output-format", "text", "--strict-mcp-config", "--mcp-config", config.path,
                             "--append-system-prompt", instructions,
                             "--disallowedTools", "Bash,Edit,Write,NotebookEdit,WebFetch,WebSearch,Task",
                             "--allowedTools", attached.isEmpty ? "" : "Read(/\(folder.path)/**)"]
            if !model.isEmpty { arguments += ["--model", model] }
            let look = attached.isEmpty ? "" : "\n\nLook at these pictures with the Read tool first, in order:\n"
                + attached.map(\.path).joined(separator: "\n")
            let output = Lines()
            _ = try await CaptionCLIProcess.run(tool: "Claude Code", executable: executable, arguments: arguments, environment: environment,
                                                workingDirectory: folder, stdin: prompt + look, onLine: { output.append($0) })
            return output.text
        }
        let answer = folder.appendingPathComponent("answer.txt")
        var arguments = ["exec"]
        for image in attached { arguments += ["--image", image.path] }
        arguments += ["--json", "--skip-git-repo-check", "--sandbox", "read-only", "--output-last-message", answer.path, "--cd", folder.path]
        if !model.isEmpty { arguments += ["--model", model] }
        _ = try await CaptionCLIProcess.run(tool: "Codex", executable: executable, arguments: arguments, environment: environment,
                                            workingDirectory: folder, stdin: instructions + "\n\n" + prompt, onLine: { _ in })
        return (try? String(contentsOf: answer, encoding: .utf8)) ?? ""
    }
}

/// Codex's built-in image tool, which runs on the person's own subscription.
///
/// `codex exec` does not hand images back, so this talks to `codex app-server`:
/// one read-only throwaway thread, one turn, and the picture arrives as an
/// `imageGeneration` item.
nonisolated final class CodexImageTool: @unchecked Sendable {
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private var nextID = 0

    private static let instructions = """
        You generate images for a video editor. For every request, call your image generation tool exactly once with \
        the user's description, then stop. When an image is attached, use it as the starting point. Do not run shell \
        commands, read or edit files, browse, or ask questions.
        """

    static func generate(executable: String, prompt: String, reference: URL?) async throws -> Data {
        let folder = FileStorage.temporaryFileURL(extension: "")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let tool = CodexImageTool()
        return try await withTaskCancellationHandler {
            try await tool.run(executable: executable, folder: folder, prompt: prompt, reference: reference)
        } onCancel: { tool.stop() }
    }

    private func stop() { if process.isRunning { process.terminate() } }

    private func send(_ message: [String: Any]) throws {
        var data = try JSONSerialization.data(withJSONObject: message)
        data.append(0x0A)
        try input.fileHandleForWriting.write(contentsOf: data)
    }

    private func request(_ method: String, _ params: [String: Any]) throws -> Int {
        nextID += 1
        try send(["id": nextID, "method": method, "params": params])
        return nextID
    }

    private func run(executable: String, folder: URL, prompt: String, reference: URL?) async throws -> Data {
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["app-server"]
        process.currentDirectoryURL = folder
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        defer { stop() }

        let hello = try request("initialize", ["clientInfo": ["name": "flowcycut", "title": "FlowcyCut", "version": "1.0"], "capabilities": NSNull()])
        var thread: Int?
        var turnStarted = false
        var lastReply: String?

        for try await line in output.fileHandleForReading.bytes.lines {
            try Task.checkCancellation()
            guard let message = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { continue }
            let method = message["method"] as? String
            let params = message["params"] as? [String: Any] ?? [:]

            // Codex asking for permission. It needs none for this.
            if method != nil, let id = message["id"] {
                try send(["id": id, "result": ["decision": "decline"]])
                continue
            }
            if let id = message["id"] as? Int {
                if let error = message["error"] as? [String: Any] { throw PublishAI.Failure.noImage(error["message"] as? String) }
                if id == hello {
                    try send(["method": "initialized"])
                    thread = try request("thread/start", ["cwd": folder.path, "approvalPolicy": "never", "sandbox": "read-only",
                                                          "ephemeral": true, "developerInstructions": Self.instructions])
                } else if id == thread, !turnStarted,
                          let started = (message["result"] as? [String: Any])?["thread"] as? [String: Any], let threadID = started["id"] as? String {
                    turnStarted = true
                    var content: [[String: Any]] = [["type": "text", "text": prompt, "text_elements": [Any]()]]
                    if let reference { content.append(["type": "localImage", "path": reference.path]) }
                    _ = try request("turn/start", ["threadId": threadID, "input": content])
                }
                continue
            }
            switch method {
            case "item/completed":
                guard let item = params["item"] as? [String: Any] else { continue }
                if item["type"] as? String == "imageGeneration", let image = Self.image(in: item) { return image }
                if item["type"] as? String == "agentMessage" { lastReply = item["text"] as? String ?? lastReply }
            case "error" where params["willRetry"] as? Bool != true:
                throw PublishAI.Failure.noImage((params["error"] as? [String: Any])?["message"] as? String)
            case "turn/completed":
                let error = (params["turn"] as? [String: Any])?["error"] as? [String: Any]
                throw PublishAI.Failure.noImage(error?["message"] as? String ?? lastReply)
            default: continue
            }
        }
        try Task.checkCancellation()
        throw PublishAI.Failure.noImage(lastReply)
    }

    static func image(in item: [String: Any]) -> Data? {
        if let result = item["result"] as? String, !result.isEmpty {
            let payload = result.hasPrefix("data:") ? String(result.split(separator: ",", maxSplits: 1).last ?? "") : result
            if let data = Data(base64Encoded: payload, options: .ignoreUnknownCharacters), !data.isEmpty { return data }
        }
        return (item["savedPath"] as? String).flatMap { FileManager.default.contents(atPath: $0) }
    }
}
