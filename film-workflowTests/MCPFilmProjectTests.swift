import Foundation
import FilmCoreProtocol
import SwiftUI
import Testing

@testable import film_workflow

@Suite("MCP session projects", .serialized)
@MainActor
struct MCPFilmProjectTests {
    @Test("The embedded agent exposes core methods once and keeps legacy parameter names")
    func coreSchemas() throws {
        let tools = MCPToolRegistry.allDescriptors()
        #expect(Set(tools.map(\.name)).count == tools.count)
        #expect(!tools.contains { $0.name == "document_apply_changes" })
        for method in MCPToolRegistry.coreMethods {
            let descriptor = try #require(tools.first { $0.name == method.toolName })
            let properties = try #require(descriptor.inputSchema["properties"] as? [String: Any])
            #expect(Set(method.properties.keys).isSubset(of: Set(properties.keys)))
            #expect(JSONSerialization.isValidJSONObject(descriptor.dictionary))
        }
        let get = try #require(tools.first { $0.name == "sequence_get" })
        let fields = try #require(get.inputSchema["properties"] as? [String: Any])
        #expect(fields["sequenceID"] != nil)
        #expect(fields["sequence_id"] != nil)
        #expect(!AgentToolPolicy.toolNames(policy: .review).contains("caption_update_segment"))
        #expect(!AgentToolPolicy.toolNames(policy: .direct).contains("footage_delete"))
    }

    @Test("Clients create isolated session films, switch projects, reopen and clean up")
    func sessionProjects() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let root = folder.appendingPathComponent("Sessions", isDirectory: true)
        let projects = MCPFilmProjects(root: root)
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        let settings = MCPSettings(defaults: defaults)
        settings.requiresToken = false
        let controller = ProjectDocumentController.shared
        let oldRequest = controller.openWindowRequest
        var windows: [URL] = []
        controller.openWindowRequest = { windows.append($0) }
        defer {
            controller.openWindowRequest = oldRequest
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: folder)
        }

        func initialize() async throws -> String {
            let request = MCPHTTP.Request(method: "POST", path: "/mcp", headers: [:],
                body: Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize"}"#.utf8))
            let data = await MCPRouter.handle(request: request, settings: settings, projects: projects)
            let header = try #require(String(decoding: data, as: UTF8.self).components(separatedBy: "\r\n")
                .first { $0.hasPrefix("Mcp-Session-Id: ") })
            return String(header.dropFirst("Mcp-Session-Id: ".count))
        }

        func call(_ session: String, _ name: String, _ args: [String: Any] = [:], pin: String? = nil) async throws -> [String: Any] {
            let params: [String: Any] = ["name": name, "arguments": args]
            let body = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": params])
            var headers = ["mcp-session-id": session]
            headers["x-rxfilm-document"] = pin
            let request = MCPHTTP.Request(method: "POST", path: "/mcp", headers: headers, body: body)
            let data = await MCPRouter.handle(request: request, settings: settings, projects: projects)
            let end = try #require(data.range(of: Data("\r\n\r\n".utf8)))
            let json = try #require(JSONSerialization.jsonObject(with: data[end.upperBound...]) as? [String: Any])
            let result = try #require(json["result"] as? [String: Any])
            return result["structuredContent"] as? [String: Any] ?? result
        }

        let tools = MCPToolRegistry.allDescriptors().map(\.name)
        #expect(tools.contains("film_create"))
        #expect(tools.contains("film_select"))
        let first = try await initialize()
        let second = try await initialize()
        #expect(first != second)
        let broadcast = try controller.createDocument(at: folder.appendingPathComponent("Live.rxfilmstudio"), mode: .streaming)
        let rejected = try await call(first, "film_select", ["film": broadcast.packageURL.path])
        #expect(rejected["isError"] as? Bool == true)
        let invalid = try await call(first, "footage_create", ["kind": "wrong"])
        #expect(invalid["isError"] as? Bool == true)
        let pinned = try await call(first, "footage_create", ["kind": "music"], pin: broadcast.id.uuidString)
        #expect(pinned["isError"] as? Bool == true)
        _ = try await call(first, "footage_list")
        #expect(projects.sessions.isEmpty)
        await controller.close(broadcast)

        _ = try await call(first, "footage_create", ["kind": "music", "name": "First"])
        let a = try #require(projects.sessions.first)
        let docA = try #require(controller.document(for: a.url))
        #expect(windows.last?.path == a.url.path)
        _ = try await call(second, "footage_create", ["kind": "music", "name": "Second"])
        let b = try #require(projects.sessions.first { $0.id != a.id })
        let docB = try #require(controller.document(for: b.url))
        _ = try await call(first, "footage_create", ["kind": "music", "name": "Again"])
        #expect(projects.sessions.count == 2)
        let items = try await call(first, "footage_list")["items"] as? [[String: Any]]
        #expect(Set(items?.compactMap { $0["name"] as? String } ?? []) == ["First", "Again"])
        let list = try await call(first, "film_list")["items"] as? [[String: Any]]
        #expect(list?.first { $0["isSelected"] as? Bool == true }?["id"] as? String == a.id.uuidString)
        #expect(list?.first { $0["isActive"] as? Bool == true }?["id"] as? String == b.id.uuidString)

        let path = folder.appendingPathComponent("Permanent.rxfilmstudio").path
        let permanent = try await call(first, "film_create", ["path": path])
        #expect(permanent["isSession"] as? Bool == false)
        let normal = try #require(controller.document(for: URL(fileURLWithPath: path)))
        let collision = try await call(first, "film_create", ["path": path])
        #expect(collision["isError"] as? Bool == true)
        #expect(projects.sessions.count == 2)
        let selected = try await call(first, "film_select", ["film": b.id.uuidString])
        #expect(selected["isSelected"] as? Bool == true)
        #expect(controller.activeFilm === docB)
        #expect(windows.last?.path == b.url.path)
        let switched = try await call(first, "footage_list")["items"] as? [[String: Any]]
        #expect(switched?.first?["name"] as? String == "Second")
        let created = try await call(first, "sequence_create", ["name": "Core routing"])
        let sequenceID = try #require(created["sequenceID"] as? String)
        #expect(created["id"] as? String == sequenceID)
        let timeline = try await call(first, "sequence_get", ["sequenceID": sequenceID])
        #expect(timeline["sequenceRevision"] is Int)
        let legacy = try await call(first, "sequence_get", ["sequence_id": sequenceID])
        #expect(legacy["id"] as? String == sequenceID)
        let stale = try await call(first, "sequence_apply_edit", [
            "sequenceID": sequenceID, "expectedSequenceRevision": -1, "mutationID": UUID().uuidString,
            "timeline": try #require(timeline["timeline"] as? [String: Any])
        ])
        #expect((stale["error"] as? [String: Any])?["code"] as? Int == -32020)
        await controller.close(docA)
        let restored = MCPFilmProjects(root: root)
        #expect(restored.sessions.count == 2)
        let reopened = try await call(second, "film_select", ["film": a.name])
        #expect(reopened["id"] as? String == a.id.uuidString)
        let openA = try #require(controller.document(for: a.url))
        #expect(throws: MCPToolError.self) { try projects.trash(a) { _ in Issue.record("Trashed an open film") } }
        await controller.close(openA)
        try await capture(projects)
        try projects.trash(a) { try FileManager.default.moveItem(at: $0, to: folder.appendingPathComponent("Trashed")) }
        #expect(projects.sessions.map(\.id) == [b.id])
        #expect(FileManager.default.fileExists(atPath: path))
        let clientID = try #require(UUID(uuidString: first))
        #expect(projects.selectedDocument(for: clientID) === docB)
        let disconnect = MCPHTTP.Request(method: "DELETE", path: "/mcp", headers: ["mcp-session-id": first], body: Data())
        let response = await MCPRouter.handle(request: disconnect, settings: settings, projects: projects)
        #expect(String(decoding: response, as: UTF8.self).hasPrefix("HTTP/1.1 204"))
        #expect(projects.selectedDocument(for: clientID) == nil)
        #expect(projects.selectedContainer(session: clientID, pin: nil) === normal.container)
        #expect(FileManager.default.fileExists(atPath: b.url.path))
        await controller.close(docB)
        await controller.close(normal)
    }

    private func capture(_ projects: MCPFilmProjects) async throws {
        let host = NSHostingView(rootView: Color.clear.frame(width: 650, height: 520)
            .sheet(isPresented: .constant(true)) { MCPSessionsSheet(projects: projects) })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 650, height: 520),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(600))
        let sheet = try #require(window.attachedSheet?.contentView?.superview)
        let bitmap = try #require(sheet.bitmapImageRepForCachingDisplay(in: sheet.bounds))
        sheet.cacheDisplay(in: sheet.bounds, to: bitmap)
        let data = try #require(bitmap.representation(using: .png, properties: [:]))
        Attachment.record(data, named: "mcp-session-projects.png")
    }
}
