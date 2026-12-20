import Foundation
import SwiftData

struct StoryboardIntent: Identifiable {
    let id = UUID()
    var boardID: UUID
    var scenes: [UUID]
    var design: UUID?
    var refine: Bool
}

@MainActor
enum MCPStoryboardHandlers {
    static let specs: [(String, String, [String])] = [
        ("create", "Create a new board with a name and optional brief, style, script, width, height and fps.", ["name", "brief", "style", "script", "width", "height", "fps"]),
        ("get", "Read a storyboard, including scene UUIDs, settings and approved versions. Omit storyboard_id to list boards.", []),
        ("design_update", "Create a draft design or append an alternative to design_id. Kinds are Characters, Backgrounds, Items, Art direction. Approval is manual.", ["design_id", "name", "kind", "description", "character_id", "images"]),
        ("scene_update", "Add a shot or suggest edits by scene_id. Use positive integer frames. References are approved design UUIDs. Protected edits become proposals.", ["scene_id", "title", "action", "camera", "frames", "references", "prompt", "medium", "method"]),
        ("scene_reorder", "Set the exact order using all scene UUIDs once.", ["scene_ids"]),
        ("scene_set_source", "Set Generate, Remotion, Video or Sequence and suggest a source UUID or trim in seconds. Changes to approved footage require review.", ["scene_id", "method", "source", "trim", "audio"]),
        ("scene_set_model", "Set imageModel or videoModel. Empty string restores Default.", ["scene_id", "imageModel", "videoModel"]),
        ("refine_queue", "Set the queued request for scene_id or remove with remove=true. Images are imported image UUIDs.", ["scene_id", "note", "method", "images", "imageModel", "videoModel", "remove"]),
        ("refine_submit", "Open the production review sheet for pending work. Submission requires user approval.", []),
        ("generate", "Open the production review sheet for scene_ids, a design_id, or missing scenes. Requires user approval.", ["scene_ids", "design_id"]),
        ("assemble", "Validate and create a fresh editable sequence from approved versions.", [])
    ]
    static var descriptors: [MCPToolDescriptor] {
        specs.map { action, label, fields in
            var properties: [String: Any] = [:]
            for field in fields + (action == "create" ? [] : ["storyboard_id"]) {
                switch field {
                case "frames", "width", "height", "fps": properties[field] = ["type": "integer"]
                case "trim": properties[field] = ["type": "number"]
                case "remove", "audio": properties[field] = ["type": "boolean"]
                case "scene_ids", "images", "references": properties[field] = ["type": "array", "items": ["type": "string"]] as [String: Any]
                default: properties[field] = ["type": "string"]
                }
            }
            let required = action == "create" ? ["name"] : action == "get" ? [] : ["storyboard_id"]
            return .init(name: "storyboard_" + action, description: label,
                         inputSchema: ["type": "object", "properties": properties, "required": required, "additionalProperties": false])
        }
    }

    static func handle(_ name: String, _ args: [String: Any], container: ModelContainer) async throws -> [String: Any] {
        let context = container.mainContext
        func id(_ key: String) throws -> UUID {
            guard let s = args[key] as? String, let value = UUID(uuidString: s) else { throw BoardError("Missing or invalid \(key).") }
            return value
        }
        func ids(_ key: String) throws -> [UUID] {
            try (args[key] as? [String] ?? []).map {
                guard let id = UUID(uuidString: $0) else { throw BoardError("Invalid UUID in \(key).") }
                return id
            }
        }
        func text(_ key: String) -> String { args[key] as? String ?? "" }
        func images() throws -> [String] {
            try ids("images").map { uuid in
                guard let file = try context.fetch(FetchDescriptor<ImportedAsset>(predicate: #Predicate { $0.id == uuid })).first,
                      file.kindEnum == .image, let url = file.resolveURL() else { throw BoardError("Choose an imported reference image.") }
                return try ProjectStorage.forContainer(container).copyImage(from: url)
            }
        }
        let projects = try context.fetch(FetchDescriptor<StoryboardProject>())
        if name == "storyboard_get", args["storyboard_id"] == nil {
            return MCPToolRegistry.jsonResult(projects.map { ["storyboard_id": $0.id.uuidString, "name": $0.name] })
        }
        if name == "storyboard_create" {
            var data = StoryboardBoard()
            data.width = args["width"] as? Int ?? data.width
            data.height = args["height"] as? Int ?? data.height
            data.fps = args["fps"] as? Int ?? data.fps
            data.brief = text("brief")
            data.style = text("style")
            data.script = text("script")
            let project = try StoryboardProject(name: text("name"), board: data)
            context.insert(project)
            do { try context.save() } catch { context.delete(project); throw error }
            return MCPToolRegistry.jsonResult(["storyboard_id": project.id.uuidString])
        }
        let uuid = try id("storyboard_id")
        guard let project = projects.first(where: { $0.id == uuid }) else { throw BoardError("Unknown storyboard.") }
        let snapshot = try project.read()
        switch name {
        case "storyboard_get": break
        case "storyboard_design_update":
            let version = try StoryboardDesign.Version(description: text("description"), images: images())
            try project.edit { board in
                if args["design_id"] != nil {
                    let target = try id("design_id")
                    guard let i = board.designs.firstIndex(where: { $0.id == target }) else { throw BoardError("Unknown design.") }
                    board.designs[i].versions.append(version)
                } else {
                    guard let kind = StoryboardDesign.Kind(rawValue: text("kind")) else { throw BoardError("Unknown design kind.") }
                    let parent = try args["character_id"] == nil ? nil : id("character_id")
                    if let parent, !board.designs.contains(where: { $0.id == parent && $0.kind == .character }) {
                        throw BoardError("Unknown character.")
                    }
                    board.designs.append(.init(kind: kind, name: text("name"), characterID: parent, versions: [version]))
                }
            }
        case "storyboard_scene_reorder":
            let order = try ids("scene_ids")
            guard Set(order) == Set(snapshot.scenes.map(\.id)), order.count == snapshot.scenes.count else { throw BoardError("Include every scene exactly once.") }
            try project.edit { data in data.scenes = order.compactMap { id in snapshot.scenes.first { $0.id == id } } }
        case "storyboard_scene_update", "storyboard_scene_set_source", "storyboard_scene_set_model":
            let new = name == "storyboard_scene_update" && args["scene_id"] == nil
            let target = try new ? UUID() : id("scene_id")
            try project.edit { board in
                if new { board.scenes.append(.init(id: target, title: "Scene \(board.scenes.count + 1)", frames: board.fps * 4)) }
                guard let i = board.scenes.firstIndex(where: { $0.id == target }) else { throw BoardError("Unknown scene.") }
                for field in StoryboardScene.Field.allCases {
                    guard let raw = args[field.rawValue] else { continue }
                    let value: String
                    if field == .audio, let enabled = raw as? Bool { value = String(enabled) }
                    else { value = (raw as? [String])?.joined(separator: ",") ?? String(describing: raw) }
                    try board.scenes[i].apply(field, value: value, board: snapshot, suggestion: true)
                }
            }
        case "storyboard_refine_queue":
            let sceneID = try id("scene_id")
            guard snapshot.scenes.contains(where: { $0.id == sceneID }) else { throw BoardError("Unknown scene.") }
            try project.edit { board in
                if args["remove"] as? Bool == true { board.queue.removeAll { $0.sceneID == sceneID }; return }
                guard !text("note").isEmpty else { throw BoardError("Supply an instruction.") }
                let method = StoryboardMethod(rawValue: text("method"))
                guard args["method"] == nil || method != nil else { throw BoardError("Unknown method.") }
                board.enqueue(.init(sceneID: sceneID, note: text("note"), images: try images(), method: method,
                                    imageModel: args["imageModel"] as? String, videoModel: args["videoModel"] as? String))
            }
        case "storyboard_generate", "storyboard_refine_submit", "storyboard_assemble":
            guard let document = ProjectDocumentController.shared.document(forContainer: container) else { throw BoardError("Open this film to continue.") }
            if name == "storyboard_assemble" {
                let sequence = try await StoryboardAssemblyService.assemble(project, in: document, snapshot: snapshot)
                document.storyboardLink = StoryboardLink(key: .init(document, project), item: .init(kind: .sequence, id: sequence.id))
                return MCPToolRegistry.jsonResult(["sequence_id": sequence.id.uuidString])
            }
            let selected = try ids("scene_ids")
            let design = try args["design_id"] == nil ? nil : id("design_id")
            guard Set(selected).isSubset(of: Set(snapshot.scenes.map(\.id))),
                  design == nil || snapshot.designs.contains(where: { $0.id == design }) else { throw BoardError("Unknown design or scene.") }
            guard document.storyboardIntent == nil else { throw BoardError("A production review is already pending.") }
            document.storyboardIntent = .init(boardID: uuid, scenes: selected, design: design, refine: name == "storyboard_refine_submit")
            return MCPToolRegistry.jsonResult(["state": "awaiting_user_approval"])
        default: throw MCPToolError.invalidArguments("Unknown storyboard action.")
        }
        let data = try JSONSerialization.jsonObject(with: project.data)
        return MCPToolRegistry.jsonResult(["storyboard_id": uuid.uuidString, "name": project.name, "board": data] as [String: Any])
    }
}
