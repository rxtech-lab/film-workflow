#if os(macOS)
import AppKit
import Foundation
import RxAgentSDK

/// Read only RxCode's installed index. Never move its library, download missing
/// weights, or treat a media, embedding or classification model as a chat model.
nonisolated struct RxCodeChatModel: Equatable, Identifiable, Sendable {
    let id: String
    let title: String
    let weights: URL
    let runtime: URL
    let isMLX: Bool

    private struct Index: Decodable {
        struct Entry: Decodable {
            struct Metadata: Decodable { let pipelineTag: String? }
            let repoID: String
            let files: [String]
            let format, alias, quantization: String?
            let huggingFaceMetadata: Metadata?
            let expectedFileSizes: [String: Int64]?
        }
        struct Settings: Decodable { let mlxDisabled: Bool? }
        let installed: [Entry]
        let settings: Settings?
    }

    static func installed(in support: URL) -> [Self] {
        let fm = FileManager.default
        let base = support.appending(path: "RxCode")
        let shared = support.appending(path: "RxLab/Models/RxCode")
        let root = (fm.fileExists(atPath: shared.appending(path: "models.json").path)
                    ? shared : base.appending(path: "LocalModels")).resolvingSymlinksInPath()
        guard let data = try? Data(contentsOf: root.appending(path: "models.json")),
              let index = try? JSONDecoder().decode(Index.self, from: data) else { return [] }

        let llamaRoot = base.appending(path: "llama.cpp")
        let versions = (try? fm.contentsOfDirectory(atPath: llamaRoot.path)) ?? []
        let llama = versions.sorted { $0.localizedStandardCompare($1) == .orderedDescending }.lazy.compactMap { version -> URL? in
            let dir = llamaRoot.appending(component: version)
            return [dir, dir.appending(component: "llama-" + version)]
                .map { $0.appending(component: "llama-server") }
                .first { fm.isExecutableFile(atPath: $0.path) }
        }.first
        let mlx = base.appending(path: "mlx/venv/bin/mlx_lm.server")
        var seen = Set<String>()
        return index.installed.compactMap { entry in
            let tag = entry.huggingFaceMetadata?.pipelineTag ?? "text-generation"
            guard ["text-generation", "conversational", "text2text-generation"].contains(tag),
                  HubModelPackage.validRepo(entry.repoID), let first = entry.files.first else { return nil }
            let folder = root.appending(component: entry.repoID.replacingOccurrences(of: "/", with: "__"))
                .resolvingSymlinksInPath()
            guard folder.path.hasPrefix(root.path + "/") else { return nil }
            let isMLX = entry.format == "mlx"
            let runtime: URL
            if isMLX {
                guard index.settings?.mlxDisabled != true, fm.isExecutableFile(atPath: mlx.path),
                      entry.files.contains("config.json"), entry.files.contains(where: { $0.hasSuffix(".safetensors") })
                else { return nil }
                runtime = mlx
            } else {
                guard entry.format == nil || entry.format == "gguf", first.hasSuffix(".gguf"), let llama else { return nil }
                runtime = llama
            }
            for path in entry.files {
                let file = folder.appending(path: path).resolvingSymlinksInPath().standardizedFileURL
                guard file.path.hasPrefix(folder.path + "/"),
                      let values = try? file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                      values.isRegularFile == true, let size = values.fileSize,
                      entry.expectedFileSizes?[path].map({ $0 == size }) ?? true else { return nil }
            }
            let id = isMLX ? entry.repoID : entry.repoID + "/" + first
            guard seen.insert(id).inserted else { return nil }
            let name = entry.repoID.split(separator: "/").last.map(String.init) ?? entry.repoID
            let alias = entry.alias?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let title = alias.isEmpty ? [name, entry.quantization].compactMap { $0 }.joined(separator: " · ") : alias
            return Self(id: id, title: title, weights: isMLX ? folder : folder.appending(path: first),
                        runtime: runtime, isMLX: isMLX)
        }
    }

    static func client(models: [Self], id: AgentClientID) -> OpenAIChatClient? {
        guard let first = models.first else { return nil }
        let options = models.map { RxAgentSDK.AgentModelOption(id: $0.id, displayName: $0.title) }
        return OpenAIChatClient(id: id, displayName: "RxCode Local", configuration: .hosted(
            model: first.id, modelOptions: options
        ) { body in
            guard var json = try JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let model = models.first(where: { $0.id == json["model"] as? String }) else {
                throw CaptionAIError.backendUnavailable(.rxCodeLocal, "Select an installed RxCode model.")
            }
            if model.isMLX { json["model"] = "default_model" }
            let request = try JSONSerialization.data(withJSONObject: json)
            return try await RxCodeModelServer.shared.complete(model: model, body: request)
        }, capabilities: .openAICompatibleDefaults.subtracting([.attachments]))
    }
}

/// Only start inference after Send. Keep one private loopback process warm for
/// successive tool calls, and never stop or reconfigure RxCode's own server.
@MainActor
private final class RxCodeModelServer {
    static let shared = RxCodeModelServer()
    private var running: (model: RxCodeChatModel, process: Process, base: URL)?
    private var idle: Task<Void, Never>?
    private var busy = false
    private let session = URLSession(configuration: .ephemeral)
    private var termination: NSObjectProtocol?

    private init() {
        termination = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.stop() } }
    }

    private func stop() {
        if let process = running?.process, process.isRunning { process.terminate() }
        running = nil
    }

    func complete(model: RxCodeChatModel, body: Data) async throws -> Data {
        guard !busy else { throw CaptionAIError.backendUnavailable(.rxCodeLocal, "The local model is busy.") }
        busy = true
        idle?.cancel()
        defer { busy = false }
        do {
            let base = try await start(model)
            try Task.checkCancellation()
            var request = URLRequest(url: base.appending(path: "v1/chat/completions"), timeoutInterval: 300)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
            let (data, response) = try await session.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                throw CaptionAIError.backendUnavailable(.rxCodeLocal, "The local model rejected this request.")
            }
            idle = Task {
                try? await Task.sleep(for: .seconds(90))
                if !Task.isCancelled { stop() }
            }
            return data
        } catch {
            stop()
            throw error
        }
    }

    private func start(_ model: RxCodeChatModel) async throws -> URL {
        if let running, running.model == model, running.process.isRunning { return running.base }
        stop()
        let port = try Self.port()
        let base = URL(string: "http://127.0.0.1:\(port)")!
        let process = Process()
        process.executableURL = model.runtime
        process.currentDirectoryURL = model.runtime.deletingLastPathComponent()
        process.environment = ["PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory(), "HF_HUB_OFFLINE": "1"]
        var args = ["--host", "127.0.0.1", "--port", String(port), "--model", model.weights.path]
        if !model.isMLX { args += ["--alias", model.id, "--jinja", "--no-webui", "--parallel", "1"] }
        process.arguments = args
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        running = (model, process, base)
        let deadline = Date().addingTimeInterval(180)
        while process.isRunning, Date() < deadline {
            try Task.checkCancellation()
            let probe = URLRequest(url: base.appending(path: "v1/models"), timeoutInterval: 2)
            if let (data, response) = try? await session.data(for: probe),
               (response as? HTTPURLResponse)?.statusCode == 200,
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let entries = json["data"] as? [[String: Any]],
               entries.contains(where: { $0["id"] as? String == (model.isMLX ? model.weights.path : model.id) }),
               process.isRunning { return base }
            try await Task.sleep(for: .milliseconds(300))
        }
        throw CaptionAIError.backendUnavailable(.rxCodeLocal, "Could not start \(model.title) with \(model.runtime.lastPathComponent).")
    }

    private static func port() throws -> UInt16 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw URLError(.cannotConnectToHost) }
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, length) == 0 && getsockname(fd, $0, &length) == 0
            }
        }
        guard bound else { throw URLError(.cannotConnectToHost) }
        return UInt16(bigEndian: address.sin_port)
    }
}
#endif
