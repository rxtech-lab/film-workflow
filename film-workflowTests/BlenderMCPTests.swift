import Foundation
import RxAgentSDK
import SwiftData
import SwiftUI
import Testing
import VideoEditorCore
@testable import film_workflow

@Suite("Blender agent tools", .serialized)
@MainActor
struct BlenderMCPTests {
    private func temporaryPackage() -> URL {
        let root = ProcessInfo.processInfo.environment["RXFILM_BLENDER_TEST_ROOT"].map { URL(filePath: $0) }
            ?? FileManager.default.temporaryDirectory
        return root.appending(path: "BlenderMCP-\(UUID()).rxfilmstudio")
    }

    private func call(_ name: String, _ arguments: [String: Any], in document: ProjectDocument) async throws -> [String: Any] {
        let result = try await MCPToolRegistry.invoke(name: name, arguments: arguments, container: document.container)
        #expect(JSONSerialization.isValidJSONObject(result))
        return try #require(result["structuredContent"] as? [String: Any])
    }

    @Test("Both write policies advertise Blender tools, film routing and camera animation")
    func discovery() throws {
        let names = [
            "blender_create_scene", "blender_get_scene", "blender_update_scene",
            "blender_set_translation", "blender_render", "blender_render_status"
        ]
        for policy in AgentWritePolicy.allCases {
            let tools = AgentToolPolicy.descriptors(policy: policy)
            for name in names {
                let tool = try #require(tools.first { $0.name == name })
                #expect(JSONSerialization.isValidJSONObject(tool.dictionary))
                let properties = try #require(tool.inputSchema["properties"] as? [String: Any])
                #expect(properties["film"] != nil)
                #expect(AgentToolPolicy.allows(name, policy: policy))
            }
            let remotion = try #require(tools.first { $0.name == "remotion_write_file" })
            let routing = "Use Film Studio's 3D film tools for new 3D scenes"
            #expect(remotion.description.contains(routing))
            for prefix in ["", "mcp__\(AgentMCPBridge.serverKey)__"] {
                let prompt = AgentPrompts.context(
                    target: .none, toolNames: tools.map(\.name),
                    builtInToolNames: prefix.isEmpty ? [] : AgentToolPolicy.builtInTools,
                    policy: policy, context: nil, toolNamePrefix: prefix
                ).renderText()
                #expect(prompt.contains("Never use external Blender"))
                #expect(prompt.contains(routing))
                #expect(prompt.contains("Create new scenes with \(prefix)blender_create_scene"))
                #expect(prompt.contains("only when the user asks to import an existing file"))
                #expect(prompt.contains("linear pose keyframes"))
                #expect(prompt.contains("save translated text by node id with \(prefix)blender_set_translation"))
                #expect(prompt.contains("Start \(prefix)blender_render once"))
            }
        }
    }

    @Test("Standalone MCP clients discover scene creation from the library tools")
    func libraryRouting() throws {
        let tools = MCPToolRegistry.allDescriptors()
        let create = try #require(tools.first { $0.name == "blender_create_scene" })
        #expect(create.description.contains("Do not launch external Blender"))
        for name in ["footage_create", "footage_import"] {
            let entry = try #require(tools.first { $0.name == name })
            #expect(entry.description.contains(create.name))
        }
        let importer = try #require(tools.first { $0.name == "footage_import" })
        #expect(importer.description.contains("only at the user's request"))
    }

    @Test("Missing app tools do not turn 3D presets into shell tasks")
    func unavailableTools() {
        let prompt = AgentPrompts.context(
            target: .none, toolNames: [], builtInToolNames: AgentToolPolicy.builtInTools,
            policy: .direct, context: nil, toolNamePrefix: "mcp__\(AgentMCPBridge.serverKey)__"
        ).renderText()
        #expect(prompt.contains("including 3D presets"))
        #expect(prompt.contains("Never use external Blender"))
        #expect(prompt.contains("explain the limitation"))
        #expect(!prompt.contains("blender_create_scene"))
    }

    private var creation: [String: Any] {
        let rotation: [String: Any] = ["rotation": ["x": 0, "y": 0, "z": 90]]
        let keys: [[String: Any]] = [
            ["frame": 3, "pose": rotation], ["frame": 1, "pose": [String: Any]()]
        ]
        let node: [String: Any] = [
            "name": "Hero", "kind": "cone", "color": "#A48CF9",
            "pose": ["location": ["x": 0, "y": 0, "z": 1]], "keyframes": keys
        ]
        return ["name": "Orbit", "frames": 3, "fps": 24, "width": 160, "height": 90, "nodes": [node]]
    }

    @Test("Partial poses inherit the base transform and new scenes include a camera and light")
    func creationDefaults() throws {
        let design = try BlenderMCPHandlers.Input(creation).newDesign()
        #expect(design.scene.frameCount == 3)
        #expect(design.nodes.map(\.kind) == [.cone, .camera, .light])
        let pose = design.nodes[0].pose(at: 2)
        #expect(pose.rotation.z == 45)
        #expect(pose.scale.x == 1)
        #expect(pose.location.z == 1)
        let invalid: [[String: Any]] = [
            ["name": ""], ["frames": 0], ["fps": -1],
            ["nodes": [["name": "Script", "kind": "python"]]],
            ["nodes": [["name": "Imported", "kind": "mesh"]]],
            ["nodes": [["name": "Camera", "kind": "camera", "color": "#FFFFFF"]]]
        ]
        for item in invalid {
            let bad = creation.merging(item, uniquingKeysWith: { _, new in new })
            #expect(throws: MCPToolError.self) { try BlenderMCPHandlers.Input(bad).newDesign() }
        }
    }

    @Test("Scene reads, partial camera edits, stale revisions and missing sources work without a renderer")
    func cachedScene() async throws {
        let url = temporaryPackage()
        defer { try? FileManager.default.removeItem(at: url) }
        let document = try ProjectDocument.create(at: url)
        let context = document.container.mainContext
        let asset = ImportedAsset(name: "Orbit", kind: .video, originalPath: "")
        let output = url.appending(path: "Fixture.blend")
        try Data("fixture".utf8).write(to: output)
        let design = try BlenderMCPHandlers.Input(creation).newDesign()
        try BlenderAuthoring.publish(output, design: design, to: asset, context: context)
        let thread = film_workflow.AgentThread()
        thread.targetKind = "blender"
        thread.targetUUID = asset.id
        let target = thread.target
        #expect(target.kind == .blender)
        #expect(target.kind.displayName == "3D film")
        #expect(AgentTargetResolver.promptBlock(for: target, context: context).contains("3D film"))
        let lookup = ["footage_id": asset.id.uuidString]
        let read = try await call("blender_get_scene", lookup, in: document)
        #expect(read["sourceId"] is NSNull)
        #expect(read["status"] as? String == "needs_render")
        let first = try #require(read["revision"] as? String)
        let camera = design.nodes[1]
        let changes: [String: Any] = [
            "id": camera.id.uuidString,
            "keyframes": [["frame": 1, "pose": ["lens": 30]], ["frame": 3, "pose": ["lens": 60]]]
        ]
        let patch: [String: Any] = ["footage_id": asset.id.uuidString, "revision": first, "nodes": [changes]]
        let source = try #require(asset.blenderSourceURL())
        let fingerprint = try #require(BlenderFingerprint(source))
        let updated = try BlenderMCPHandlers.Input(patch).updating(design, fingerprint: fingerprint)
        #expect(updated.nodes[0] == design.nodes[0])
        #expect(updated.nodes[1].pose(at: 2).lens == 45)
        #expect(updated.nodes[1].pose(at: 2).location == camera.pose.location)
        let next = url.appending(path: "Next.blend")
        try Data("replacement".utf8).write(to: next)
        try BlenderAuthoring.publish(next, design: updated, to: asset, context: context)
        await #expect(throws: MCPToolError.self) { _ = try await call("blender_update_scene", patch, in: document) }
        let path = try #require(asset.blenderSourceURL())
        try FileManager.default.removeItem(at: path)
        let status = try await call("blender_render_status", lookup, in: document)
        #expect(status["status"] as? String == "missing_source")
        #expect(status["sourceId"] is NSNull)
        await document.close()
    }

    @Test("A real scene created, revised and rendered through the registry can be cut into a sequence",
          .enabled(if: ProcessInfo.processInfo.environment["BLENDER_MCP_TEST"] == "1"))
    func fullWorkflow() async throws {
        let url = temporaryPackage()
        let controller = ProjectDocumentController.shared
        let document = try controller.createDocument(at: url)
        defer {
            Task {
                await controller.close(document)
                try? FileManager.default.removeItem(at: url)
            }
        }
        let created = try await call("blender_create_scene", creation, in: document)
        let id = try #require(created["id"] as? String)
        let lookup = ["footage_id": id, "film": document.id.uuidString]
        let current = try await call("blender_get_scene", lookup, in: document)
        let revision = try #require(current["revision"] as? String)
        let nodes = try #require(current["nodes"] as? [[String: Any]])
        let camera = try #require(nodes.first { $0["kind"] as? String == "camera" }?["id"] as? String)
        let changes: [String: Any] = [
            "id": camera, "keyframes": [["frame": 1, "pose": ["lens": 40]], ["frame": 3, "pose": ["lens": 60]]]
        ]
        let saved = try await call("blender_update_scene", ["footage_id": id, "revision": revision, "nodes": [changes]], in: document)
        #expect(saved["revision"] as? String != revision)
        #expect(saved["sourceId"] is NSNull)
        var status = try await call("blender_render", lookup, in: document)
        #expect(status["status"] as? String == "rendering")
        for _ in 0..<5 where status["status"] as? String == "rendering" {
            status = try await call("blender_render_status", ["footage_id": id, "wait_seconds": 20], in: document)
        }
        try #require(status["status"] as? String == "ready", "\(status)")
        let source = try #require(status["sourceId"] as? String)
        let sequence = SequenceProject(name: "Cut")
        document.container.mainContext.insert(sequence)
        try document.container.mainContext.save()
        let result = try await call("sequence_add_clip", ["sequence_id": sequence.id.uuidString, "source_id": source], in: document)
        #expect(result["clip_id"] is String)
        let after = try ModelContext(document.container).fetch(FetchDescriptor<SequenceProject>())
        #expect(after.first?.timeline.allClips.first?.source.id == source)
    }
}
