import Foundation
import FilmCoreProtocol

/// MCP is just a protocol adapter. All editing and validation is performed by
/// the exact same daemon that owns the package for desktop and CLI clients.
@MainActor
final class MCPBridge {
    private let client: FilmRPCClient
    private let channel: RPCChannel
    private var pending: [JSONValue: Task<Void, Never>] = [:]

    init(client: FilmRPCClient, output: FileHandle) {
        self.client = client
        channel = RPCChannel(input: .standardInput, output: output)
    }

    func run() async {
        for await line in channel.lines {
            do {
                let packet = try RPCRequest.parse(line)
                if packet.method == "notifications/cancelled", let id = packet.params["requestId"] {
                    pending[id]?.cancel()
                    continue
                }
                guard let id = packet.id else { continue }
                guard pending[id] == nil else {
                    channel.send(RPCResponse(id: id, error: .invalidParams("Duplicate request ID")))
                    continue
                }
                let task = Task {
                    do {
                        let result = try await resolve(packet)
                        channel.send(RPCResponse(id: id, result: result))
                    } catch {
                        channel.send(RPCResponse(id: id, error: .wrap(error)))
                    }
                    pending[id] = nil
                }
                pending[id] = task
                if packet.method != "tools/call" { await task.value }
            } catch {
                channel.send(RPCResponse(id: .null, error: .wrap(error)))
            }
        }
        let jobs = Array(pending.values)
        for task in jobs { task.cancel() }
        for task in jobs { await task.value }
        await channel.finish()
    }

    private func resolve(_ packet: RPCRequest) async throws -> JSONValue {
        switch packet.method {
        case "initialize":
            return .object([
                "protocolVersion": .string("2025-03-26"),
                "serverInfo": .object(["name": .string("filmstudio-core"), "version": .string(FilmProtocol.coreVersion)]),
                "capabilities": .object(["tools": .object(["listChanged": .bool(false)])])
            ])
        case "ping": return .object([:])
        case "tools/list": return .object(["tools": .array(FilmMethod.tools.map(\.tool))])
        case "tools/call":
            guard let name = packet.params["name"]?.string,
                  let method = FilmMethod.tools.first(where: { $0.toolName == name }) else {
                throw RPCError.invalidParams("Unknown tool")
            }
            guard packet.params["arguments"] == nil || packet.params["arguments"]?.object != nil else {
                throw RPCError.invalidParams("Expected an object for tool arguments")
            }
            let token = packet.params["_meta"]?["progressToken"]
            guard token == nil || token?.string != nil || token?.double != nil else {
                throw RPCError.invalidParams("Invalid progress token")
            }
            let result: JSONValue
            let failed: Bool
            do {
                result = try await client.call(method.name, params: packet.params["arguments"]?.object ?? [:]) { [channel] fraction in
                    guard let token else { return }
                    channel.send(RPCNotification("notifications/progress", params: .object([
                        "progressToken": token, "progress": .number(fraction), "total": .int(1)
                    ])))
                }
                failed = false
            } catch {
                result = try .encode(RPCError.wrap(error))
                failed = true
            }
            let text = String(decoding: try JSONEncoder().encode(result), as: UTF8.self)
            return .object(["content": .array([.object(["type": .string("text"), "text": .string(text)])]),
                            "isError": .bool(failed)])
        default: throw RPCError(-32601, "Method not found")
        }
    }
}
