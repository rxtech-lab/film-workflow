import Foundation
import FilmCoreProtocol

/// One stdio client owns one desktop selection. Never follow redirects with
/// the desktop bearer token, or use the client's Flowcy access token here.
nonisolated final class DesktopMCP: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func run(port: UInt16, output: FileHandle) async {
        let endpoint = URL(string: "http://127.0.0.1:\(port)/mcp")!
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForRequest = 3600
        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let channel = RPCChannel(input: .standardInput, output: output)
        var base = URLRequest(url: endpoint)
        base.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let token = ProcessInfo.processInfo.environment["FILMSTUDIO_MCP_TOKEN"], !token.isEmpty {
            base.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        let header = "Mcp-Session-Id"
        for await line in channel.lines {
            var id: JSONValue?
            do {
                let packet = try RPCRequest.parse(line)
                id = packet.id
                guard let id else { continue } // Desktop ignores notifications.
                let initializing = packet.method == "initialize"
                guard initializing == (base.value(forHTTPHeaderField: header) == nil) else {
                    throw RPCError(-32002, "Initialize the desktop session exactly once")
                }
                var request = base
                request.httpMethod = "POST"
                request.httpBody = line
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                    if (response as? HTTPURLResponse)?.statusCode == 401 {
                        throw RPCError(-32010, "Set FILMSTUDIO_MCP_TOKEN to the token in Settings > MCP Server")
                    }
                    throw RPCError(-32000, "Check the Film Studio MCP server and port")
                }
                let reply = try JSONDecoder().decode(JSONValue.self, from: data)
                guard reply["id"] == id else { throw RPCError.incompatible }
                if initializing, reply["result"] != nil {
                    guard let value = http.value(forHTTPHeaderField: header),
                          UUID(uuidString: value) != nil else { throw RPCError.incompatible }
                    base.setValue(value, forHTTPHeaderField: header)
                }
                channel.send(reply)
            } catch {
                channel.send(RPCResponse(id: id ?? .null, error: .wrap(error)))
            }
        }
        if base.value(forHTTPHeaderField: header) != nil {
            base.httpMethod = "DELETE"
            base.timeoutInterval = 3
            _ = try? await session.data(for: base)
        }
        await channel.finish()
    }
}
