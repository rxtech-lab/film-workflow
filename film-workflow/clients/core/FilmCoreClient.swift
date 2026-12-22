import Foundation
import FilmCoreProtocol

/// One logical editor client per film. A new connection always negotiates
/// protocol compatibility and receives its own credentials.
actor FilmCoreClient {
    let film: URL
    private let binary: URL
    private var connection = FilmRPCClient()

    init(film: URL) throws {
        guard let binary = Bundle.main.url(forAuxiliaryExecutable: "filmstudio-core") else {
            throw RPCError(-32000, "The bundled filmstudio-core executable is missing.")
        }
        self.film = film
        self.binary = binary
    }

    struct InitialState: Sendable {
        let snapshot: DocumentSnapshot
        let layout: JSONValue
        let clientID: String
        let events: AsyncStream<RPCNotification>
    }

    func connect(create: Bool, params: [String: JSONValue]) async throws -> InitialState {
        let client = FilmRPCClient()
        let handshake = try await client.connect(film: film, executable: binary, create: create, initialize: params)
        do {
            let snapshot = try await client.call("document.snapshot").decode(DocumentSnapshot.self)
            let layout = try await client.call("workspace.load")
            connection = client
            return InitialState(snapshot: snapshot, layout: layout, clientID: handshake["clientID"]?.string ?? "",
                                events: client.notifications)
        } catch {
            await client.close()
            throw error
        }
    }

    func call(_ method: String, _ params: [String: JSONValue] = [:]) async throws -> JSONValue {
        try await connection.call(method, params: params)
    }

    func close() async throws { try await connection.disconnect() }
}

/// Synchronous compatibility for pre-existing document factories used by
/// the menu, automation and fixture builders. Pipe IO stays off MainActor.
nonisolated final class FilmOpening: @unchecked Sendable {
    private let gate = DispatchSemaphore(value: 0)
    private var result: Result<FilmCoreClient.InitialState, Error>?

    func open(_ client: FilmCoreClient, create: Bool, params: [String: JSONValue]) throws -> FilmCoreClient.InitialState {
        Task.detached(priority: .userInitiated) { [self] in
            do { result = .success(try await client.connect(create: create, params: params)) }
            catch { result = .failure(error) }
            gate.signal()
        }
        guard gate.wait(timeout: .now() + 60) == .success, let result else {
            Task { try? await client.close() }
            throw RPCError(-32000, "Timed out opening the film.")
        }
        return try result.get()
    }
}
