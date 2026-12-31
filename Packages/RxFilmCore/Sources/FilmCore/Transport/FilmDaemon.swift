import Foundation
import Darwin
import FilmCoreProtocol

/// A single daemon owns at most one film for its entire lifetime. Each client
/// owns a separate cancellation namespace, authentication state and budget.
@MainActor
final class FilmDaemon {
    private final class Peer {
        let id = UUID().uuidString
        let channel: RPCChannel
        var tasks: [JSONValue: Task<Void, Never>] = [:]
        var initialized = false
        let attached: Bool
        init(_ channel: RPCChannel, attached: Bool) {
            self.channel = channel
            self.attached = attached
        }
    }

    private let engine = FilmDispatcher()
    private let allowAttach: Bool
    private var stdioDefaults = [String: JSONValue]()
    private var packageLock: FilmPackageLock?
    private var listener: DispatchSourceRead?
    private var peers = [String: Peer]()
    // Jobs cancelled by an earlier disconnect can still be unwinding when
    // another client exits. Wait for them before the final WAL checkpoint.
    private var draining = [String: [Task<Void, Never>]]()
    private var stopping = false
    private var terminal: CheckedContinuation<Int32, Never>?
    private var signals = [DispatchSourceSignal]()
    private var parentMonitor: Task<Void, Never>?

    init(allowAttach: Bool) { self.allowAttach = allowAttach }

    private func open(_ url: URL, create: Bool, params: [String: JSONValue]) throws {
        guard packageLock == nil else { throw RPCError.invalidParams("A film is already open") }
        guard ProjectStorage.isPackage(url), !create || url.pathExtension.lowercased() == ProjectStorage.packageExtension else {
            throw RPCError.invalidParams("Expected a .flowcycut path")
        }
        let filmID = params["filmID"]?.string.flatMap(UUID.init(uuidString:))
        guard params["filmID"] == nil || filmID != nil else { throw RPCError.invalidParams("Invalid filmID") }
        if let mode = params["mode"]?.string, ProjectMode(rawValue: mode) == nil {
            throw RPCError.invalidParams("Invalid film mode")
        }
        if create {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        } else {
            guard FileManager.default.fileExists(atPath: url.appendingPathComponent("Document.json").path) else {
                throw RPCError.invalidParams("No film at \(url.path)")
            }
        }
        let socket = allowAttach ? try RPCSocket.path(for: url) : nil
        let ownership = try FilmPackageLock(package: url, socketPath: socket)
        packageLock = ownership
        do {
            if let socket {
                listener = try RPCSocket.listen(path: socket) { [weak self] connection in
                    Task { @MainActor in
                        guard let self, !self.stopping, self.packageLock != nil else { return }
                        self.add(RPCChannel(input: connection, output: connection), attached: true)
                    }
                }
            }
            try engine.open(at: url, create: create, filmID: filmID, mode: params["mode"]?.string)
        } catch {
            stopListening()
            packageLock = nil
            throw error
        }
    }

    private func stopListening() {
        guard let listener else { return }
        listener.cancel()
        self.listener = nil
        if let path = packageLock?.holder.socketPath { RPCSocket.removeStaleSocket(path) }
    }

    func run(options: CommandOptions, output: FileHandle) async throws -> Int32 {
        stdioDefaults = options.initialize
        if let endpoint = stdioDefaults["flowcyBaseURL"]?.string {
            setenv("FLOWCY_BASE_URL", endpoint, 1)
        }
        for number in [SIGTERM, SIGINT] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global(qos: .userInitiated))
            source.setEventHandler { [weak self] in
                // Arm the deadline independently of a possibly wedged render on MainActor.
                DispatchQueue.global().asyncAfter(deadline: .now() + 5) { _exit(1) }
                Task { @MainActor in await self?.shutdown() }
            }
            source.resume()
            signals.append(source)
        }
        if let url = options.film { try open(url, create: options.create, params: options.params) }
        let host = add(RPCChannel(input: .standardInput, output: output))
        if let pid = options.parent {
            parentMonitor = Task { [weak self] in
                while !Task.isCancelled {
                    if kill(pid, 0) != 0 && errno == ESRCH {
                        await self?.remove(host)
                        return
                    }
                    try? await Task.sleep(for: .milliseconds(200))
                }
            }
        }
        return await withCheckedContinuation { terminal = $0 }
    }

    @discardableResult
    private func add(_ channel: RPCChannel, attached: Bool = false) -> Peer {
        let peer = Peer(channel, attached: attached)
        peers[peer.id] = peer
        Task {
            for await line in channel.lines {
                guard !stopping, peers[peer.id] != nil else { break }
                do {
                    let packet = try RPCRequest.parse(line)
                    if packet.method == "session.disconnect" {
                        await remove(peer, reply: packet.id)
                        return
                    }
                    if packet.method == "$/cancelRequest" {
                        if let id = packet.params["id"] { peer.tasks[id]?.cancel() }
                        continue
                    }
                    let id = packet.id ?? .string(UUID().uuidString)
                    if peer.tasks[id] != nil {
                        channel.send(RPCResponse(id: id, error: .invalidParams("Duplicate in-flight request ID")))
                        continue
                    }
                    let task = Task {
                        await handle(packet, peer: peer)
                        peer.tasks.removeValue(forKey: id)
                    }
                    peer.tasks[id] = task
                    // Requests following a handshake or open must observe its result.
                    if ["initialize", "film.open", "film.create"].contains(packet.method) { await task.value }
                } catch {
                    channel.send(RPCResponse(id: .null, error: .wrap(error)))
                }
            }
            await Task.yield()
            await remove(peer)
        }
        return peer
    }

    private func handle(_ request: RPCRequest, peer: Peer) async {
        do {
            try Task.checkCancellation()
            let result = try await dispatch(request, peer: peer)
            if let id = request.id { peer.channel.send(RPCResponse(id: id, result: result)) }
        } catch {
            if let id = request.id {
                peer.channel.send(RPCResponse(id: id, error: Task.isCancelled ? .cancelled : .wrap(error)))
            }
        }
    }

    private func dispatch(_ request: RPCRequest, peer: Peer) async throws -> JSONValue {
        var method = request.method
        guard let descriptor = FilmMethod.named(method) else { throw RPCError(-32601, "Method not found") }
        var params = request.params
        try descriptor.validate(params)
        if method == "initialize" {
            if peer.attached {
                // A raw socket caller cannot borrow the stdio host's environment
                // token. The shared client sends its own as a host token.
                if (params["auth"]?["mode"]?.string ?? "env") == "env" {
                    params["auth"] = .object(["mode": .string("host")])
                }
                if params["flowcyBaseURL"] == nil {
                    params["flowcyBaseURL"] = .string(FilmProtocol.defaultFlowcyURL)
                }
            } else {
                // The stdio owner may tighten a command-line budget, never raise it.
                if let cap = stdioDefaults["maxCredits"]?.int {
                    params["maxCredits"] = .int(min(cap, params["maxCredits"]?.int ?? cap))
                }
                if let models = stdioDefaults["models"]?.object {
                    params["models"] = .object(models.merging(params["models"]?.object ?? [:]) { _, new in new })
                }
                params.merge(stdioDefaults) { explicit, _ in explicit }
                try descriptor.validate(params)
            }
            let version = params["protocolVersion"] ?? .string(FilmProtocol.version)
            guard let text = version.string, FilmProtocol.isCompatible(text) else { throw RPCError.incompatible }
            guard !peer.initialized else { throw RPCError.invalidParams("Connection already initialized") }
        } else {
            guard peer.initialized else { throw RPCError(-32003, "initialize required") }
            if method == "film.open" || method == "film.create" {
                guard let path = params["path"]?.string else { throw RPCError.invalidParams("path required") }
                try open(URL(fileURLWithPath: path), create: method == "film.create", params: params)
                method = "film.info"
            }
        }
        let value = try await engine.call(method, params: params, clientID: peer.id) { [weak self, weak peer] name, payload in
            if name == "document.changed" {
                self?.broadcast(RPCNotification(name, params: payload))
            } else if let id = request.id, var fields = payload.object {
                fields["requestID"] = id
                peer?.channel.send(RPCNotification(name, params: .object(fields)))
            } else {
                peer?.channel.send(RPCNotification(name, params: payload))
            }
        }
        guard method == "initialize" else { return value }
        peer.initialized = true
        var handshake = value.object ?? [:]
        handshake["clientID"] = .string(peer.id)
        handshake["protocolVersion"] = .string(FilmProtocol.version)
        handshake["coreVersion"] = .string(FilmProtocol.coreVersion)
        handshake["schemaHash"] = .string(FilmMethod.schemaHash)
        handshake["capabilities"] = .object([
            "methods": .array(FilmMethod.all.map { .string($0.name) }),
            "notifications": .array(FilmProtocol.notifications.map { .string($0) }),
            "attach": .bool(allowAttach), "cancellation": .bool(true)
        ])
        return .object(handshake)
    }

    private func broadcast(_ event: RPCNotification) {
        for peer in peers.values where peer.initialized { peer.channel.send(event) }
    }

    private func remove(_ peer: Peer, reply: JSONValue? = nil) async {
        guard !stopping, peers[peer.id] != nil else { return }
        if peers.count == 1 { await shutdown(reply: reply); return }
        peers[peer.id] = nil
        if !peer.attached {
            parentMonitor?.cancel()
            parentMonitor = nil
            // The daemon outlives its original host. Both standard descriptors
            // still reference that host's diagnostics pipe after dup2 at launch.
            // Leaving either one open keeps a script's communicate() blocked
            // until the final, unrelated socket client disconnects.
            let sink = Darwin.open("/dev/null", O_WRONLY | O_CLOEXEC)
            if sink >= 0 {
                _ = dup2(sink, STDOUT_FILENO)
                _ = dup2(sink, STDERR_FILENO)
                Darwin.close(sink)
            }
        }
        let jobs = Array(peer.tasks.values)
        draining[peer.id] = jobs
        for task in jobs { task.cancel() }
        for task in jobs { await task.value }
        draining[peer.id] = nil
        engine.disconnect(clientID: peer.id)
        if let reply { peer.channel.send(RPCResponse(id: reply, result: .null)) }
        await peer.channel.finish()
    }

    private func shutdown(reply: JSONValue? = nil) async {
        guard !stopping else { return }
        stopping = true
        // A wedged encoder or stalled pipe must not hold an orphaned lock forever.
        DispatchQueue.global().asyncAfter(deadline: .now() + 5) { _exit(1) }
        stopListening()
        parentMonitor?.cancel()
        broadcast(RPCNotification("session.closing"))
        let jobs = peers.values.flatMap { $0.tasks.values } + draining.values.flatMap { $0 }
        for task in jobs { task.cancel() }
        for task in jobs { await task.value }
        for peer in peers.values { engine.disconnect(clientID: peer.id) }
        var failure: RPCError?
        do { try engine.close() }
        catch { failure = .wrap(error) }
        packageLock = nil
        for peer in peers.values {
            if let failure { peer.channel.send(RPCResponse(id: reply ?? .null, error: failure)) }
            else if let reply { peer.channel.send(RPCResponse(id: reply, result: .null)) }
            await peer.channel.finish()
        }
        peers.removeAll()
        terminal?.resume(returning: failure?.exitCode ?? 0)
        terminal = nil
    }
}
