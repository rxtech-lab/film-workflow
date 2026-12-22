import Foundation
import Darwin

/// One instance represents one logical host. Credentials are never passed on
/// the process command line, and connection loss never silently replays edits.
public actor FilmRPCClient {
    public typealias ProgressHandler = @Sendable (Double) -> Void
    public nonisolated let notifications: AsyncStream<RPCNotification>
    private let events: AsyncStream<RPCNotification>.Continuation
    private var channel: RPCChannel?
    private var child: Process?
    private var pending: [JSONValue: CheckedContinuation<JSONValue, Error>] = [:]
    private var progress: [JSONValue: ProgressHandler] = [:]
    private var serial = 0
    private var started = false
    private var closed = false
    private var sawClosing = false

    public init() {
        (notifications, events) = AsyncStream.makeStream(of: RPCNotification.self, bufferingPolicy: .bufferingNewest(256))
    }

    deinit {
        events.finish()
        if let channel { Task { await channel.finish() } }
    }

    public func connect(film: URL?, executable: URL, create: Bool = false,
                        initialize: [String: JSONValue] = [:], noAttach: Bool = false,
                        resources: String? = nil) async throws -> JSONValue {
        guard !started else { throw RPCError.invalidParams("Client already used") }
        started = true
        var initialize = initialize
        // Creation options belong to the child launch, not the wire handshake.
        let filmID = create ? initialize.removeValue(forKey: "filmID")?.string : nil
        let mode = create ? initialize.removeValue(forKey: "mode")?.string : nil
        try FilmMethod.named("initialize")?.validate(initialize)
        var attached: FilmLockHolder?
        let connection: RPCChannel
        if !create, !noAttach, let film, let holder = FilmLockHolder.read(package: film),
           let handle = try RPCSocket.attach(film, holder: holder) {
            connection = RPCChannel(input: handle, output: handle)
            attached = holder
        } else {
            let process = Process()
            let input = Pipe()
            let output = Pipe()
            process.executableURL = executable
            var args = ["serve", "--stdio", "--parent-pid", String(getpid())]
            if let film { args += ["--film", film.path] }
            if let resources { args += ["--resources-dir", resources] }
            if noAttach { args.append("--no-attach") }
            if create {
                args.append("--create")
                if let filmID { args += ["--film-id", filmID] }
                if let mode { args += ["--mode", mode] }
            }
            process.arguments = args
            if let mode = initialize["auth"]?["mode"]?.string, mode != "env" {
                var environment = ProcessInfo.processInfo.environment
                environment.removeValue(forKey: "FLOWCY_ACCESS_TOKEN")
                process.environment = environment
            }
            process.standardInput = input
            process.standardOutput = output
            process.standardError = FileHandle.standardError
            try process.run()
            child = process
            connection = RPCChannel(input: output.fileHandleForReading, output: input.fileHandleForWriting)
        }
        do {
            return try await negotiate(connection, params: initialize, attached: attached)
        } catch let error as RPCError where error.code == -32001 && attached == nil && !create && !noAttach {
            // Two hosts may both observe a stale record before either child
            // takes the lock. Only the winner opens the store. The other host
            // may attach once the winner has bound its socket.
            child = nil
            guard let film else { throw error }
            for attempt in 0..<5 {
                if attempt > 0 { try await Task.sleep(for: .milliseconds(50)) }
                guard let holder = FilmLockHolder.read(package: film),
                      let socket = try RPCSocket.attach(film, holder: holder) else { continue }
                return try await negotiate(RPCChannel(input: socket, output: socket), params: initialize, attached: holder)
            }
            throw RPCError.locked(FilmLockHolder.read(package: film))
        }
    }

    /// No edit requests can run until the handshake succeeds. In particular,
    /// a failed startup must never be retried after any edit reached the wire.
    private func negotiate(_ connection: RPCChannel, params: [String: JSONValue],
                           attached: FilmLockHolder?) async throws -> JSONValue {
        do {
            var params = params
            if params["protocolVersion"] == nil { params["protocolVersion"] = .string(FilmProtocol.version) }
            // An attached daemon must never read its original host's credentials
            // on behalf of the client that requested environment authentication.
            let environment = ProcessInfo.processInfo.environment
            if attached != nil, params["flowcyBaseURL"] == nil {
                params["flowcyBaseURL"] = .string(environment["FLOWCY_BASE_URL"] ?? FilmProtocol.defaultFlowcyURL)
            }
            if attached != nil || params["flowcyBaseURL"] != nil, (params["auth"]?["mode"]?.string ?? "env") == "env" {
                var auth: [String: JSONValue] = ["mode": .string("host")]
                if let token = environment["FLOWCY_ACCESS_TOKEN"] {
                    auth["accessToken"] = .string(token)
                }
                params["auth"] = .object(auth)
            }
            let timeout = Task {
                do { try await Task.sleep(for: .seconds(attached == nil ? 60 : 10)) } catch { return }
                await connection.finish()
            }
            defer { timeout.cancel() }
            connection.send(RPCRequest("initialize", id: .int(0), params: params))
            var reader = connection.lines.makeAsyncIterator()
            guard let line = await reader.next() else {
                try Task.checkCancellation()
                throw RPCError.disconnected
            }
            guard let response = try? JSONDecoder().decode(RPCResponse.self, from: line) else {
                throw RPCError(-32700, "Invalid handshake")
            }
            if let error = response.error { throw error }
            guard response.id == .int(0), let reply = response.result,
                  let version = reply["protocolVersion"]?.string, FilmProtocol.isCompatible(version) else {
                throw RPCError.incompatible
            }
            try Task.checkCancellation()
            channel = connection
            Task { [weak self] in
                for await line in connection.lines { await self?.receive(line) }
                await self?.finish()
            }
            return reply
        } catch {
            await connection.finish()
            if let attached, let rpc = error as? RPCError, [-32002, -32000, -32700, -32601].contains(rpc.code) {
                throw RPCError.locked(attached)
            }
            throw error
        }
    }

    public func call(_ method: String, params: [String: JSONValue] = [:],
                     onProgress: ProgressHandler? = nil) async throws -> JSONValue {
        guard let channel, !closed else { throw RPCError.disconnected }
        serial += 1
        let id = JSONValue.int(serial)
        progress[id] = onProgress
        defer { progress[id] = nil }
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                pending[id] = continuation
                channel.send(RPCRequest(method, id: id, params: params))
            }
        } onCancel: {
            Task { await self.cancel(id) }
        }
    }

    private func cancel(_ id: JSONValue) {
        guard let request = pending.removeValue(forKey: id) else { return }
        channel?.send(RPCRequest("$/cancelRequest", params: ["id": id]))
        request.resume(throwing: CancellationError())
    }

    private func receive(_ line: Data) async {
        let decoder = JSONDecoder()
        if let response = try? decoder.decode(RPCResponse.self, from: line) {
            if response.id == .null, let error = response.error { await finish(error); return }
            guard let request = pending.removeValue(forKey: response.id) else { return }
            if let error = response.error { request.resume(throwing: error) }
            else { request.resume(returning: response.result ?? .null) }
        } else if let event = try? decoder.decode(RPCNotification.self, from: line), event.jsonrpc == "2.0" {
            if event.method == "session.closing" { sawClosing = true }
            if event.method == "job.progress" || event.method == "render.progress",
               let id = event.params["requestID"], pending[id] != nil, let fraction = event.params["fraction"]?.double {
                progress[id]?(fraction)
            }
            events.yield(event)
        } else {
            await finish(RPCError(-32700, "Invalid JSON-RPC response"))
        }
    }

    public func close() async { try? await disconnect() }

    public func disconnect() async throws {
        // The last host receives this response only after save and checkpoint.
        guard channel != nil, !closed else { return }
        do {
            _ = try await call("session.disconnect")
            await finish()
        } catch {
            await finish()
            throw error
        }
    }

    private func finish(_ error: RPCError = .disconnected) async {
        guard !closed else { return }
        closed = true
        for request in pending.values { request.resume(throwing: error) }
        pending.removeAll()
        if !sawClosing { events.yield(RPCNotification("session.closing")) }
        events.finish()
        await channel?.finish()
        channel = nil
        child = nil
    }
}
