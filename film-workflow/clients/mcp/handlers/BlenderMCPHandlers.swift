#if os(macOS)
import CryptoKit
import Foundation
import SwiftData
import VideoEditorCore

/// Use the editor's validated scene model and render coordinator. No tool accepts
/// a script, an executable, or a destination path.
@MainActor
enum BlenderMCPHandlers {
    private typealias JSON = [String: Any]

    private static func object(_ properties: JSON, required: [String] = []) -> JSON {
        ["type": "object", "properties": properties, "required": required, "additionalProperties": false]
    }

    private static func nodes(editing: Bool) -> JSON {
        let number = ["type": "number", "minimum": -1_000_000, "maximum": 1_000_000] as JSON
        let vector = object(["x": number, "y": number, "z": number], required: ["x", "y", "z"])
        let pose = object([
            "location": vector, "rotation": vector, "scale": vector,
            "lens": ["type": "number", "minimum": 1, "maximum": 100_000, "description": "Camera focal length in mm."],
            "energy": ["type": "number", "minimum": 0, "maximum": 1_000_000_000, "description": "Light power in watts."]
        ])
        let key = object(["frame": ["type": "integer"], "pose": pose], required: ["frame", "pose"])
        let kinds = BlenderNode.Kind.allCases.filter { editing || $0 != .mesh }
        var properties: JSON = [
            "name": ["type": "string", "description": "Unique object name. Required for new objects."],
            "kind": ["type": "string", "enum": kinds.map(\.rawValue)],
            "color": ["type": "string", "pattern": "^#[0-9A-Fa-f]{6}$", "description": "Primitive, text or light color. Read-only on imported meshes and cameras."],
            "text": ["type": "string", "maxLength": BlenderNode.maximumTextLength, "description": "Text objects only: the displayed string in the original language. New text stands upright (rotation x 90) and is centered on its location. Use blender_set_translation for other languages."],
            "pose": pose,
            "keyframes": ["type": "array", "items": key, "description": "Replace this object's animation. Each frame inherits missing fields from the base pose. Send [] to clear."]
        ]
        if editing {
            properties["id"] = ["type": "string", "description": "Existing node UUID from blender_get_scene. Omit to add an object with name and kind."]
        }
        return ["type": "array", "items": object(properties, required: editing ? [] : ["name", "kind"])]
    }

    static let descriptors: [MCPToolDescriptor] = {
        let footage = ["type": "string", "description": "ID of a 3D film from footage_list (kind imported, externalEditor blender)."]
        let read = object(["footage_id": footage], required: ["footage_id"])
        let coordinates = "Z is up. Use XYZ Euler degrees, sRGB #RRGGBB colors and unique integer frames. Keyframes interpolate linearly and hold at the ends. The first camera is active."
        return [
            MCPToolDescriptor(
                name: "blender_create_scene",
                description: "Create an editable 3D film directly in Film Studio. Use this tool for new scenes. Do not launch external Blender or write .blend files yourself. Defaults to a cube with camera and light, 1920×1080, 150 frames at 30 fps. Supply nodes for custom objects. A camera or light is added if omitted. Frames start at 1. \(coordinates) Call blender_render before placing a clip.",
                inputSchema: object([
                    "name": ["type": "string"], "folder_id": ["type": "string"],
                    "width": ["type": "integer", "minimum": 4, "maximum": 16384],
                    "height": ["type": "integer", "minimum": 4, "maximum": 16384],
                    "fps": ["type": "integer", "minimum": 1, "maximum": 240],
                    "frames": ["type": "integer", "minimum": 1, "maximum": 1_048_574],
                    "nodes": nodes(editing: false)
                ], required: ["name"])
            ),
            MCPToolDescriptor(
                name: "blender_get_scene",
                description: "Read the saved scene, objects, cameras, lights, animation and revision for blender_update_scene. Imported meshes retain their geometry. \(coordinates)",
                inputSchema: read
            ),
            MCPToolDescriptor(
                name: "blender_update_scene",
                description: "Edit the saved scene in a film-owned copy. Pass the latest revision and patch nodes by id. Omitted nodes and fields are preserved. New objects need name and kind. Existing kinds cannot change and mesh is import-only. For animated objects replace keyframes to change motion. \(coordinates) Render again to update clips.",
                inputSchema: object([
                    "footage_id": footage, "revision": ["type": "string"],
                    "nodes": nodes(editing: true),
                    "active_camera": ["type": "string", "description": "Camera name after edits."]
                ], required: ["footage_id", "revision"])
            ),
            MCPToolDescriptor(
                name: "blender_set_translation",
                description: "Save one language of a 3D film: translated text for its text objects (kind text), by node id from blender_get_scene. The scene itself is unchanged; the app renders that language automatically once the original render is current. A sequence in that language uses this render. Omitted text objects keep the original text.",
                inputSchema: object([
                    "footage_id": footage,
                    "language": ["type": "string", "description": "BCP-47 code, e.g. ja, zh-Hans, es."],
                    "texts": ["type": "array", "items": object([
                        "id": ["type": "string", "description": "Text object node id."],
                        "text": ["type": "string", "maxLength": BlenderNode.maximumTextLength]
                    ], required: ["id", "text"])],
                    "activate": ["type": "boolean", "description": "Show this language in the library. Defaults to true."],
                    "remove": ["type": "boolean", "description": "Delete this language instead of saving texts."],
                    "engine": ["type": "string"], "model": ["type": "string"]
                ], required: ["footage_id", "language"])
            ),
            MCPToolDescriptor(
                name: "blender_render",
                description: "Start the same render as the editor or return the current job for this footage. A successful render replaces the movie for every compatible clip. Poll blender_render_status until ready.",
                inputSchema: read
            ),
            MCPToolDescriptor(
                name: "blender_render_status",
                description: "Check the render status of this 3D film. Returns status (rendering, ready, needs_render, missing_source or failed), progress during rendering and sourceId for sequence_add_clip only when ready.",
                inputSchema: object([
                    "footage_id": footage,
                    "wait_seconds": ["type": "integer", "minimum": 0, "maximum": 25, "description": "Wait up to this many seconds for the current job to finish. Defaults to 0."]
                ], required: ["footage_id"])
            )
        ]
    }()

    static func canHandle(_ name: String) -> Bool { descriptors.contains { $0.name == name } }

    static func handle(name: String, arguments: [String: Any], context: ModelContext) async throws -> [String: Any] {
        guard let tool = descriptors.first(where: { $0.name == name }),
              let fields = tool.inputSchema["properties"] as? JSON,
              arguments.keys.allSatisfy({ fields[$0] != nil }) else {
            throw MCPToolError.invalidArguments("Use only the declared scene fields for a 3D film.")
        }
        let input = try Input(arguments)
        let document = ProjectDocumentController.shared.document(forContainer: context.container)
            ?? MarketplaceAuthoringService.shared.document(forContainer: context.container)
        let workspace = document?.blender
        if name == "blender_create_scene" {
            let design = try input.newDesign()
            let folder = try MCPLibraryHandlers.optionalFolderID(arguments["folder_id"], context: context)
            let asset = try await BlenderAuthoring.create(name: input.name, design: design, groupID: folder, context: context)
            return try sceneResult(asset, design: design, workspace: workspace)
        }

        guard let id = input.footageID else { throw MCPToolError.invalidArguments("missing footage_id") }
        let asset = try MCPLibraryHandlers.fetchImported(id: id, context: context)
        guard asset.isBlender else { throw MCPToolError.invalidArguments("Choose a 3D film.") }

        switch name {
        case "blender_get_scene", "blender_update_scene":
            let draft = try await BlenderAuthoring.load(asset)
            if name == "blender_get_scene" {
                return try sceneResult(asset, design: draft.design, workspace: workspace)
            }
            guard workspace?.job?.asset.id != asset.id else {
                throw MCPToolError.invalidArguments("Wait for this render to finish before editing.")
            }
            let design = try input.updating(draft.design, fingerprint: draft.fingerprint)
            try await BlenderAuthoring.save(design, to: asset, replacing: draft)
            return try sceneResult(asset, design: design, workspace: workspace)

        case "blender_set_translation":
            try await setTranslation(asset, arguments: arguments, context: context)
            return MCPToolRegistry.jsonResult(status(asset, workspace: workspace))

        case "blender_render":
            guard let workspace else { throw MCPToolError.invalidArguments("Open this film before rendering.") }
            if workspace.job?.asset.id != asset.id {
                let service = BlenderInstallationService.shared
                await service.refresh().value
                try Task.checkCancellation()
                guard let installation = service.installation else {
                    throw BlenderFailure("Connect Blender in Settings › External Editors.")
                }
                try workspace.startRender(asset, installation: installation)
            }
        case "blender_render_status":
            let seconds = input.waitSeconds ?? 0
            guard (0...25).contains(seconds) else { throw MCPToolError.invalidArguments("wait_seconds must be 0–25.") }
            let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
            if let job = workspace?.job, job.asset.id == asset.id {
                while workspace?.job?.id == job.id, ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(200))
                }
            }
        default: throw MCPToolError.invalidArguments("unknown 3D film tool")
        }
        guard asset.modelContext != nil, !asset.isDeleted else { throw MCPToolError.notFound(id) }
        return MCPToolRegistry.jsonResult(status(asset, workspace: workspace))
    }

    private static func setTranslation(_ asset: ImportedAsset, arguments: JSON, context: ModelContext) async throws {
        guard let raw = arguments["language"] as? String,
              let language = try? CaptionLanguage.normalized(raw), !language.isEmpty else {
            throw MCPToolError.invalidArguments("Provide a BCP-47 language, e.g. ja or zh-Hans.")
        }
        guard var link = asset.blenderLink else { throw BlenderFailure("The 3D film link is unreadable.") }
        if arguments["remove"] as? Bool == true {
            guard link.translation(language) != nil else { throw MCPToolError.invalidArguments("No \(language) translation to remove.") }
            link.removeTranslation(language)
        } else {
            let draft = try await BlenderAuthoring.load(asset)
            let nodes = Dictionary(uniqueKeysWithValues: draft.design.textNodes.map { ($0.id.uuidString, $0) })
            guard !nodes.isEmpty else {
                throw MCPToolError.invalidArguments("This 3D film has no text objects to translate.")
            }
            guard let items = arguments["texts"] as? [JSON], !items.isEmpty else {
                throw MCPToolError.invalidArguments("Provide texts: [{id, text}] for the text objects.")
            }
            var texts = link.translation(language)?.texts ?? [:]
            for item in items {
                guard let id = (item["id"] as? String).flatMap(UUID.init(uuidString:))?.uuidString,
                      let node = nodes[id], let text = item["text"] as? String else {
                    throw MCPToolError.invalidArguments("Each text needs the id of a text object from blender_get_scene.")
                }
                try BlenderDesign.validate(text: text, name: node.name)
                texts[id] = text
            }
            link.setTranslation(language, texts: texts, engine: arguments["engine"] as? String,
                                model: arguments["model"] as? String)
            if arguments["activate"] as? Bool ?? true { link.activeLanguage = language }
        }
        try asset.setBlenderLink(link)
        asset.updatedAt = Date()
        try context.save()
    }

    private static func sceneResult(_ asset: ImportedAsset, design: BlenderDesign, workspace: BlenderWorkspace?) throws -> JSON {
        guard let fingerprint = BlenderFingerprint(asset.blenderSourceURL()) else {
            throw BlenderFailure("The source file for this 3D film is missing.")
        }
        var result = status(asset, workspace: workspace)
        result["revision"] = try revision(fingerprint, scene: design.scene.name)
        result["scene"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(design.scene))
        result["nodes"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(design.nodesWithoutPreviews))
        return MCPToolRegistry.jsonResult(result)
    }

    /// A multi-scene .blend may have a new selection without any file change.
    private static func revision(_ fingerprint: BlenderFingerprint, scene: String) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let bytes = try encoder.encode(fingerprint) + Data(scene.utf8)
        return SHA256.hash(data: bytes).prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    private static func status(_ asset: ImportedAsset, workspace: BlenderWorkspace?) -> JSON {
        var result: JSON = ["id": asset.id.uuidString, "name": asset.name, "sourceId": NSNull()]
        let link = asset.blenderLink
        if let job = workspace?.job, job.asset.id == asset.id {
            result["status"] = "rendering"
            result["jobId"] = job.id.uuidString
            result["progress"] = job.progress?.fraction ?? 0
            result["frame"] = job.progress?.frame ?? 0
            result["totalFrames"] = job.progress?.total ?? link?.scene?.frameCount
            result["stage"] = job.progress?.stage ?? "Preparing"
        } else if asset.blenderSourceURL() == nil {
            result["status"] = "missing_source"
        } else if let failure = link?.failure {
            result["status"] = "failed"
            result["error"] = BlenderWorkspace.summary(failure)
        } else if let link, !link.needsRender, !link.incompatible, asset.canDrag,
                  link.movie?.fingerprint == BlenderFingerprint(asset.blenderSourceURL()) {
            result["status"] = "ready"
            result["sourceId"] = asset.clipSource.id
            result["durationSeconds"] = asset.durationSeconds
        } else {
            result["status"] = "needs_render"
        }
        if let link, let translations = link.translations, !translations.isEmpty {
            result["activeLanguage"] = link.activeLanguage ?? ""
            result["translations"] = translations.map { translation -> JSON in
                var item: JSON = ["language": translation.languageCode, "texts": translation.texts]
                if let job = workspace?.job, job.asset.id == asset.id, job.language == translation.languageCode {
                    item["status"] = "rendering"
                } else if let failure = translation.failure {
                    item["status"] = "failed"
                    item["error"] = BlenderWorkspace.summary(failure)
                } else if !link.needsRender(translation), asset.blenderURL(language: translation.languageCode) != nil {
                    item["status"] = "ready"
                } else {
                    item["status"] = "needs_render"
                }
                return item
            }
        }
        return result
    }
}

extension BlenderMCPHandlers {
    /// Input poses can be partial. Omitted components preserve the live model,
    /// including mesh bounds and parent transforms owned by Blender.
    struct Input: Decodable {
        private var displayName: String?
        var name: String { displayName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" }
        var footageID: String?
        var waitSeconds: Int?
        private var revision: String?
        private var width: Int?
        private var height: Int?
        private var fps: Int?
        private var frames: Int?
        private var nodes: [NodeChange]?
        private var activeCamera: String?

        private enum CodingKeys: String, CodingKey {
            case displayName = "name"
            case footageID = "footage_id"
            case waitSeconds = "wait_seconds"
            case activeCamera = "active_camera"
            case revision, width, height, fps, frames, nodes
        }

        init(_ arguments: [String: Any]) throws {
            do {
                self = try JSONDecoder().decode(Self.self, from: JSONSerialization.data(withJSONObject: arguments))
            } catch {
                throw MCPToolError.invalidArguments("Check the 3D film arguments, node kinds, UUIDs and XYZ coordinates. \(error)")
            }
        }

        func newDesign() throws -> BlenderDesign {
            guard !name.isEmpty else { throw MCPToolError.invalidArguments("Provide a footage name.") }
            let scene = BlenderScene(name: "Scene", first: 1, last: frames ?? 150, step: 1,
                                     fpsNumerator: fps ?? 30, fpsDenominator: 1,
                                     width: width ?? 1920, height: height ?? 1080)
            guard scene.last >= 1, (1...240).contains(scene.fpsNumerator) else {
                throw MCPToolError.invalidArguments("Check frames and fps.")
            }
            var design = BlenderDesign.starter(scene: scene)
            if let nodes {
                let defaults = design.nodes
                design.nodes = try nodes.map { try $0.applying(to: nil, defaults: defaults) }
                for item in defaults where item.kind == .camera || item.kind == .light {
                    if !design.nodes.contains(where: { $0.kind == item.kind }) { design.nodes.append(item) }
                }
            }
            try design.validate()
            return design
        }

        func updating(_ original: BlenderDesign, fingerprint: BlenderFingerprint) throws -> BlenderDesign {
            guard try revision == BlenderMCPHandlers.revision(fingerprint, scene: original.scene.name) else {
                throw MCPToolError.invalidArguments("Scene revision changed. Call blender_get_scene and reapply your changes.")
            }
            var design = original
            let defaults = BlenderDesign.starter(scene: original.scene).nodes
            var changed = Set<UUID>()
            for edit in nodes ?? [] {
                if let id = edit.id {
                    guard changed.insert(id).inserted, let index = design.nodes.firstIndex(where: { $0.id == id }) else {
                        throw MCPToolError.invalidArguments("Unknown or duplicate object id \(id). Read blender_get_scene.")
                    }
                    design.nodes[index] = try edit.applying(to: design.nodes[index], defaults: defaults)
                } else {
                    design.nodes.append(try edit.applying(to: nil, defaults: defaults))
                }
            }
            if let activeCamera {
                guard let index = design.nodes.firstIndex(where: { $0.name == activeCamera && $0.kind == .camera }) else {
                    throw MCPToolError.invalidArguments("Unknown camera \(activeCamera).")
                }
                let camera = design.nodes.remove(at: index)
                design.nodes.insert(camera, at: 0)
            }
            guard design != original else { throw MCPToolError.invalidArguments("No changes to save.") }
            try design.validate()
            return design
        }
    }

    private struct NodeChange: Decodable {
        var id: UUID?
        var kind: BlenderNode.Kind?
        var name: String?
        var color: String?
        var pose: Pose?
        var keyframes: [Key]?
        var text: String?

        func applying(to existing: BlenderNode?, defaults: [BlenderNode]) throws -> BlenderNode {
            var node: BlenderNode
            if let existing {
                guard kind == nil || kind == existing.kind else {
                    throw MCPToolError.invalidArguments("An existing object's kind cannot change.")
                }
                node = existing
                if let name { node.name = name }
            } else {
                guard id == nil, let name, let kind, kind != .mesh else {
                    throw MCPToolError.invalidArguments("New objects require name and kind. Omit id. Custom meshes require import.")
                }
                node = BlenderNode.new(name: name, kind: kind)
                if let template = defaults.first(where: { $0.kind == kind }) {
                    node.pose = template.pose
                    node.color = template.color
                }
            }
            if let color, color != node.color {
                guard node.kind != .mesh, node.kind != .camera else {
                    throw MCPToolError.invalidArguments("Only primitives and lights have editable colors.")
                }
                node.color = color
            }
            if let text {
                guard node.kind == .text else { throw MCPToolError.invalidArguments("Only text objects have text.") }
                node.text = text
            }
            if let pose { node.pose = pose.applying(to: node.pose) }
            if let keyframes {
                node.keyframes = keyframes.map { BlenderKeyframe(frame: $0.frame, pose: $0.pose.applying(to: node.pose)) }
                    .sorted { $0.frame < $1.frame }
            }
            return node
        }
    }

    private struct Key: Decodable {
        var frame: Int
        var pose: Pose
    }

    private struct Pose: Decodable {
        var location: BlenderVector?
        var rotation: BlenderVector?
        var scale: BlenderVector?
        var lens: Double?
        var energy: Double?

        func applying(to base: BlenderPose) -> BlenderPose {
            var result = base
            if let location { result.location = location }
            if let rotation { result.rotation = rotation }
            if let scale { result.scale = scale }
            if let lens { result.lens = lens }
            if let energy { result.energy = energy }
            return result
        }
    }
}
#endif
