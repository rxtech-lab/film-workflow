import Foundation
import FilmCoreProtocol
import SwiftData

/// HTTP-level routing + auth + JSON-RPC dispatch.
@MainActor
enum MCPRouter {
    static func handle(
        request: MCPHTTP.Request,
        settings: MCPSettings,
        projects: MCPFilmProjects? = nil
    ) async -> Data {
        // Health/info GETs are always public.
        if request.method == "GET" && (request.path == "/" || request.path == "/health") {
            let body = #"{"name":"\#(MCPProtocol.serverName)","version":"\#(MCPProtocol.serverVersion)","mcp":"\#(MCPProtocol.mcpProtocolVersion)"}"#
            return MCPHTTP.makeResponse(status: 200, contentType: "application/json", body: Data(body.utf8))
        }

        let path = request.path.split(separator: "?").first.map(String.init) ?? request.path
        guard path == "/mcp" else {
            return MCPHTTP.makeResponse(status: 404, contentType: "text/plain", body: Data("not found".utf8))
        }

        if request.method == "GET" {
            // SSE not supported in v1; signal that.
            return MCPHTTP.makeResponse(status: 405, contentType: "text/plain", body: Data("Method Not Allowed".utf8))
        }
        guard request.method == "POST" || request.method == "DELETE" else {
            return MCPHTTP.makeResponse(status: 405, contentType: "text/plain", body: Data("Method Not Allowed".utf8))
        }

        // Authentication is enabled by default, including for localhost.
        if settings.requiresToken {
            let header = request.headers["authorization"] ?? ""
            let provided = header.lowercased().hasPrefix("bearer ")
                ? String(header.dropFirst("bearer ".count)).trimmingCharacters(in: .whitespaces)
                : ""
            // Missing credentials can be rejected without prompting for Keychain access.
            let expected = provided.isEmpty ? "" : (settings.token ?? "")
            if expected.isEmpty || provided != expected {
                return MCPHTTP.makeResponse(
                    status: 401,
                    contentType: "application/json",
                    body: Data(#"{"error":"unauthorized"}"#.utf8),
                    extraHeaders: [("WWW-Authenticate", "Bearer")]
                )
            }
        }

        let sessionHeader = request.headers["x-rxfilm-thread"] ?? request.headers["mcp-session-id"]
        let session = sessionHeader.flatMap(UUID.init(uuidString:))
        if sessionHeader != nil && session == nil {
            return MCPHTTP.makeResponse(status: 400, contentType: "text/plain", body: Data("Invalid session ID".utf8))
        }
        if request.method == "DELETE" {
            // Built-in threads span multiple transport connections.
            if let session, request.headers["x-rxfilm-thread"] == nil { (projects ?? .shared).endSession(session) }
            return MCPHTTP.makeResponse(status: 204)
        }

        let body = request.body
        let parsed: MCPRequest
        do {
            parsed = try MCPRequest.parse(jsonData: body)
        } catch {
            let err = mcpErrorJSON(idLiteral: "null", code: .parseError, message: "JSON parse error")
            return MCPHTTP.makeResponse(status: 200, contentType: "application/json", body: err)
        }

        if parsed.isNotification {
            // No response for notifications.
            return MCPHTTP.makeResponse(status: 204)
        }

        let projects = projects ?? .shared
        let pin = request.headers["x-rxfilm-document"]
        let container = projects.selectedContainer(session: session, pin: pin)
        let payload = await dispatch(method: parsed.method, idLiteral: parsed.idLiteral, params: parsed.params,
                                     container: container, session: session, pinned: pin != nil, projects: projects)
        let headers = parsed.method == "initialize" ? [("Mcp-Session-Id", UUID().uuidString)] : []
        return MCPHTTP.makeResponse(status: 200, contentType: "application/json", body: payload, extraHeaders: headers)
    }

    // MARK: - JSON-RPC dispatch

    static func dispatch(
        method: String,
        idLiteral: String,
        params: Any?,
        container: ModelContainer?,
        session: UUID? = nil,
        pinned: Bool = false,
        projects: MCPFilmProjects? = nil
    ) async -> Data {
        switch method {
        case "initialize":
            let result: [String: Any] = [
                "protocolVersion": MCPProtocol.mcpProtocolVersion,
                "capabilities": [
                    "tools": ["listChanged": false] as [String: Any]
                ],
                "serverInfo": [
                    "name": MCPProtocol.serverName,
                    "version": MCPProtocol.serverVersion
                ]
            ]
            return mcpSuccessJSON(idLiteral: idLiteral, result: result)

        case "tools/list":
            _ = await MarketplaceAuthoringService.shared.refreshAccess()
            let tools = MCPToolRegistry.allDescriptors()
            let result: [String: Any] = [
                "tools": tools.map(\.dictionary)
            ]
            return mcpSuccessJSON(idLiteral: idLiteral, result: result)

        case "tools/call":
            guard let p = params as? [String: Any],
                  let name = p["name"] as? String else {
                return mcpErrorJSON(idLiteral: idLiteral, code: .invalidParams, message: "missing tool name")
            }
            let args = (p["arguments"] as? [String: Any]) ?? [:]
            do {
                let toolResult = try await MCPToolRegistry.invoke(
                    name: name, arguments: args, container: container, session: session, pinned: pinned, projects: projects
                )
                return mcpSuccessJSON(idLiteral: idLiteral, result: toolResult)
            } catch let failure as RPCError {
                var payload = MCPToolRegistry.textResult(failure.message)
                payload["isError"] = true
                if let detail = try? JSONSerialization.jsonObject(with: JSONEncoder().encode(failure)) {
                    payload["structuredContent"] = ["error": detail]
                }
                return mcpSuccessJSON(idLiteral: idLiteral, result: payload)
            } catch let e as MCPToolError {
                let payload: [String: Any] = [
                    "content": [["type": "text", "text": e.localizedDescription]],
                    "isError": true
                ]
                return mcpSuccessJSON(idLiteral: idLiteral, result: payload)
            } catch {
                let payload: [String: Any] = [
                    "content": [["type": "text", "text": error.localizedDescription]],
                    "isError": true
                ]
                return mcpSuccessJSON(idLiteral: idLiteral, result: payload)
            }

        case "ping":
            return mcpSuccessJSON(idLiteral: idLiteral, result: [String: Any]())

        default:
            return mcpErrorJSON(idLiteral: idLiteral, code: .methodNotFound, message: "Method not found: \(method)")
        }
    }
}

enum MCPToolError: LocalizedError {
    case invalidArguments(String)
    case unknownKind(String)
    case notFound(String)
    case macOSOnly
    case underlying(Error)

    var errorDescription: String? {
        switch self {
        case .invalidArguments(let m): return "invalid arguments: \(m)"
        case .unknownKind(let k):
            return "unknown footage kind: \(k) (must be one of: "
                + FootageKind.mcpFootageKinds.map(\.rawValue).joined(separator: ", ") + ")"
        case .notFound(let id): return "nothing in the film has the id \(id); call footage_list"
        case .macOSOnly: return "this tool is only available on macOS"
        case .underlying(let e): return e.localizedDescription
        }
    }
}
