import Foundation
import FilmCoreProtocol
import SwiftData

/// Single source of truth for the tools the server exposes via `tools/list` and
/// dispatches via `tools/call`. Keeping descriptors and invocation in one place
/// avoids drift.
///
/// The surface mirrors the editor: `film_*` for open documents, `footage_*` and
/// `folder_*` for the library, `sequence_*` for timelines, and one family per
/// generator (`music_*`, `narration_*`, `image_*`, `video_*`, `caption_*`,
/// `remotion_*`, `blender_*`, `podcast_*`).
@MainActor
enum MCPToolRegistry {
    // Raw table replacement is the editor's private synchronization operation.
    // Exposing it to agents would bypass caption review and deletion controls.
    static let coreMethods = FilmMethod.tools.filter { $0.name != "document.applyChanges" }
    private static let byToolName = Dictionary(uniqueKeysWithValues: coreMethods.map { ($0.toolName, $0) })

    /// All tools, in the order surfaced to clients.
    static func allDescriptors() -> [MCPToolDescriptor] {
        var tools: [MCPToolDescriptor] = []
        tools.append(showSignInDialogDescriptor)
        tools.append(contentsOf: MCPFilmProjects.descriptors)
        tools.append(contentsOf: MCPModelHandlers.descriptors)
        tools.append(contentsOf: MCPMarketplaceHandlers.descriptors.filter { !MCPMarketplaceHandlers.adminNames.contains($0.name) || MarketplaceAuthoringService.shared.canAuthor })
        tools.append(contentsOf: MCPLibraryHandlers.descriptors)
        tools.append(contentsOf: MCPStoryboardHandlers.descriptors)
        tools.append(contentsOf: MCPSequenceHandlers.descriptors)
        tools.append(contentsOf: MCPRecordingHandlers.descriptors)
        tools.append(contentsOf: MCPGenerateHandlers.descriptors)
        tools.append(contentsOf: MCPCaptionHandlers.descriptors)
        #if os(macOS)
        tools.append(contentsOf: RemotionMCPHandlers.descriptors)
        tools.append(contentsOf: BlenderMCPHandlers.descriptors)
        #endif
        tools.append(contentsOf: MCPPodcastHandlers.descriptors)
        tools.append(contentsOf: MCPWebHandlers.descriptors)
        tools.append(contentsOf: MCPAnalyticsHandlers.descriptors)
        // Film tools can be pointed at a film other than the active one. Added
        // here rather than in fifty descriptors so the schema cannot drift.
        let legacy = Set(tools.map(\.name))
        let combined = tools.map { descriptor in
            byToolName[descriptor.name].map { descriptorForCore($0, legacy: descriptor) } ?? descriptor
        } + coreMethods.filter { !legacy.contains($0.toolName) }.map { descriptorForCore($0) }
        return combined.map(withFilmArgument)
    }

    /// Keep scripts using the editor's snake_case parameters working alongside
    /// the CLI schema. Each name appears once in tools/list and agent allowlists.
    private static func descriptorForCore(_ method: FilmMethod, legacy: MCPToolDescriptor? = nil) -> MCPToolDescriptor {
        let properties = method.properties.mapValues { value -> Any in
            (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(value))) ?? [String: Any]()
        }
        let old = legacy?.inputSchema["properties"] as? [String: Any] ?? [:]
        var schema = legacy?.inputSchema ?? ["type": "object"]
        schema["properties"] = properties.merging(old) { current, previous in
            if let field = previous as? [String: Any], let detail = field["description"],
               var definition = current as? [String: Any] {
                definition["description"] = detail
                return definition
            }
            return current
        }
        var required = method.inputSchema["required"]?.array?.compactMap(\.string) ?? []
        if method.name == "footage.delete" { required.append("confirm") }
        var description = method.summary
        if let legacy {
            let previous = legacy.inputSchema["required"] as? [String] ?? []
            if !Set(previous).isSubset(of: Set(required)) {
                description += " Use \(required.joined(separator: ", ")) or the editor parameters \(previous.joined(separator: ", "))."
            }
            required = required.filter(previous.contains)
            description += " " + legacy.description
        }
        schema["required"] = required
        return MCPToolDescriptor(name: method.toolName, description: description, inputSchema: schema)
    }

    static let filmArgument = "film"

    /// Tools that answer for the account rather than for a film, and so carry
    /// no `film` argument: offering one would promise a routing that does not
    /// exist.
    static var filmlessTools: Set<String> {
        MCPModelHandlers.toolNames.union(MCPAnalyticsHandlers.toolNames).union(MCPFilmProjects.descriptors.map(\.name)).union([showSignInDialogDescriptor.name])
    }

    private static func withFilmArgument(_ tool: MCPToolDescriptor) -> MCPToolDescriptor {
        guard !filmlessTools.contains(tool.name) else { return tool }
        var schema = tool.inputSchema
        var properties = (schema["properties"] as? [String: Any]) ?? [:]
        properties[filmArgument] = [
            "type": "string",
            "description": "Which open film to act on: its id, package path, or name from film_list. Defaults to the session selection or active film. Creating footage without a film opens a session project. `footage_list` also accepts \"*\" for every open film."
        ] as [String: Any]
        schema["properties"] = properties
        return MCPToolDescriptor(name: tool.name, description: tool.description, inputSchema: schema)
    }

    private static let showSignInDialogDescriptor = MCPToolDescriptor(
        name: "show_sign_in_dialog",
        description: "Open the app's native RxLab sign-in dialog if the user is not signed in. Use when the user asks to sign in or a tool reports that sign-in is required. No film or arguments are needed. Returns immediately; the user completes sign-in in the dialog. If already signed in, reports that without opening a dialog.",
        inputSchema: ["type": "object", "properties": [String: Any](), "additionalProperties": false]
    )

    /// Resolves the `film` argument to an open document, or throws when it
    /// names nothing that is open.
    static func resolveFilm(_ value: Any?) throws -> ProjectDocument? {
        guard let value else { return nil }
        guard let raw = value as? String else { throw MCPToolError.invalidArguments("film must be a string") }
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, key != "*" else { throw MCPToolError.invalidArguments("specify one open film") }
        let controller = ProjectDocumentController.shared
        if let uuid = UUID(uuidString: key),
           let doc = controller.document(id: uuid) ?? MarketplaceAuthoringService.shared.document(id: uuid),
           doc.metadata.mode == .video { return doc }
        if let doc = controller.document(for: URL(fileURLWithPath: key)), doc.metadata.mode == .video { return doc }
        if let doc = controller.openFilms.first(where: { $0.displayName.localizedCaseInsensitiveCompare(key) == .orderedSame }) {
            return doc
        }
        throw MCPToolError.invalidArguments("no open film matches \"\(key)\"; call film_list")
    }

    /// Dispatch a tool call. Returns the MCP `tools/call` result envelope (with
    /// `content: [...]`, optionally `isError`).
    static func invoke(
        name: String,
        arguments rawArguments: [String: Any],
        container defaultContainer: ModelContainer?,
        auth: AuthManager? = nil,
        session: UUID? = nil,
        pinned: Bool = false,
        projects: MCPFilmProjects? = nil
    ) async throws -> [String: Any] {
        if name == showSignInDialogDescriptor.name {
            if (auth ?? .shared).isAuthenticated {
                return jsonResult([
                    "status": "already_signed_in",
                    "isAuthenticated": true,
                    "message": "The user is already signed in."
                ] as [String: Any])
            }
            AppNavigation.shared.requestSignIn()
            return jsonResult([
                "status": "sign_in_requested",
                "isAuthenticated": false,
                "message": "Sign-in dialog requested. Wait for the user to finish signing in before retrying the operation that requires an account."
            ] as [String: Any])
        }
        let projects = projects ?? .shared
        if MCPFilmProjects.descriptors.contains(where: { $0.name == name }) {
            return try projects.handle(name, arguments: rawArguments, session: session, current: defaultContainer)
        }
        if let defaultContainer,
           ProjectDocumentController.shared.document(forContainer: defaultContainer)?.metadata.mode == .streaming {
            throw MCPToolError.invalidArguments("Film tools require a video project.")
        }
        if MCPAnalyticsHandlers.canHandle(name) {
            return try await MCPAnalyticsHandlers.handle(name: name, arguments: rawArguments)
        }
        var target = defaultContainer
        if target == nil, rawArguments[filmArgument] == nil {
            target = try projects.containerForCreation(name, arguments: rawArguments, session: session, pinned: pinned)
        }
        if MCPMarketplaceHandlers.isMarketplaceTool(name) {
            return try await MCPMarketplaceHandlers.handle(name: name, arguments: rawArguments, container: target)
        }
        if MCPWebHandlers.canHandle(name) {
            var arguments = rawArguments
            arguments.removeValue(forKey: filmArgument)
            return try await MCPWebHandlers.handle(name: name, arguments: arguments)
        }
        if MCPModelHandlers.canHandle(name) {
            var arguments = rawArguments
            arguments.removeValue(forKey: filmArgument)
            if let target, let result = try await callCore(name, arguments, in: target) { return result }
            return try await MCPModelHandlers.handle(name: name, arguments: arguments)
        }

        var arguments = rawArguments
        let filmValue = arguments.removeValue(forKey: filmArgument)

        // `footage_list` across every open film: run it per film and tag rows.
        if name == "footage_list", (filmValue as? String) == "*" {
            var items: [[String: Any]] = []
            for doc in ProjectDocumentController.shared.openFilms {
                let result = try await invoke(name: name, arguments: arguments, container: doc.container)
                let rows = ((result["structuredContent"] as? [String: Any])?["items"] as? [[String: Any]]) ?? []
                for var row in rows {
                    row["filmId"] = doc.id.uuidString
                    row["filmName"] = doc.displayName
                    items.append(row)
                }
            }
            return jsonResult(items)
        }

        let container: ModelContainer
        if let doc = try resolveFilm(filmValue) {
            container = doc.container
        } else if let target {
            container = target
        } else {
            throw MCPToolError.invalidArguments("no film selected. Call film_select or film_create, or pass an open film as `film`")
        }
        if let result = try await callCore(name, arguments, in: container) { return result }
        let context = container.mainContext

        if MCPLibraryHandlers.canHandle(name) {
            return try await MCPLibraryHandlers.handle(name: name, arguments: arguments, context: context)
        }
        if MCPRecordingHandlers.canHandle(name) {
            return try await MCPRecordingHandlers.handle(name: name, arguments: arguments, context: context)
        }
        if name.hasPrefix("storyboard_") {
            return try await MCPStoryboardHandlers.handle(name, arguments, container: container)
        }
        if MCPSequenceHandlers.canHandle(name) {
            return try await MCPSequenceHandlers.handle(name: name, arguments: arguments, context: context)
        }
        if MCPGenerateHandlers.canHandle(name) {
            return try await MCPGenerateHandlers.handle(name: name, arguments: arguments, context: context)
        }
        if MCPCaptionHandlers.canHandle(name) {
            return try await MCPCaptionHandlers.handle(name: name, arguments: arguments, context: context)
        }
        if MCPPodcastHandlers.canHandle(name) {
            return try await MCPPodcastHandlers.handle(name: name, arguments: arguments, context: context)
        }
        #if os(macOS)
        if BlenderMCPHandlers.canHandle(name) {
            // The film's render coordinator retains an asset across requests.
            // Share its context with the inspector, watcher, and timeline.
            return try await BlenderMCPHandlers.handle(name: name, arguments: arguments, context: container.mainContext)
        }
        if RemotionMCPHandlers.canHandle(name) {
            return try await RemotionMCPHandlers.handle(name: name, arguments: arguments, context: context)
        }
        #else
        if name.hasPrefix("remotion_") || name.hasPrefix("blender_") {
            // Should never get here — descriptors aren't surfaced — but be defensive.
            throw MCPToolError.macOSOnly
        }
        #endif
        throw MCPToolError.invalidArguments("unknown tool: \(name)")
    }

    // MARK: - Helpers shared by handlers

    /// A nil result selects a legacy editor operation, for example linked
    /// Blender imports, folder-aware writes or scripts using sequence_id.
    /// Once a command has been sent, never fall back and execute it twice.
    private static func callCore(_ name: String, _ arguments: [String: Any], in container: ModelContainer) async throws -> [String: Any]? {
        guard let method = byToolName[name],
              let session = ProjectDocumentController.shared.document(forContainer: container)?.session else { return nil }
        var args = arguments
        if method.name == "footage.delete" {
            guard args.removeValue(forKey: "confirm") as? Bool == true else {
                throw MCPToolError.invalidArguments("confirm must be true")
            }
        }
        guard args.keys.allSatisfy({ method.properties[$0] != nil }),
              method.inputSchema["required"]?.array?.compactMap(\.string).allSatisfy({ args[$0] != nil }) == true
        else { return nil }
        let context = container.mainContext
        switch method.name {
        case "models.list":
            if let capability = args["capability"] as? String, AICapability(rawValue: capability) == nil {
                throw MCPToolError.invalidArguments("Unknown model capability")
            }
        case "footage.import":
            if let path = args["path"] as? String, URL(fileURLWithPath: path).isBlenderProject { return nil }
        case "footage.create":
            guard let kind = args["kind"] as? String,
                  ["music", "video", "image", "sequence", "caption", "narration", "remotion", "group"].contains(kind),
                  kind != "remotion" || args["source"] != nil else { return nil }
        case "footage.delete":
            if let id = args["id"] as? String {
                let item = try MCPLibraryHandlers.item(id: id, context: context)
                if let conflict = try StoryboardMediaResolver.deletionConflict(item.libraryID, in: context) {
                    throw MCPToolError.invalidArguments(conflict)
                }
            }
        case "sequence.create":
            if args["name"] == nil {
                let count = try context.fetchCount(FetchDescriptor<SequenceProject>())
                args["name"] = "Sequence \(count + 1)"
            }
        default: break
        }
        let data = try JSONSerialization.data(withJSONObject: args)
        let params = try JSONDecoder().decode([String: JSONValue].self, from: data)
        let value = try await session.call(method.name, params: params)
        let payload = try JSONSerialization.jsonObject(with: JSONEncoder().encode(value), options: .fragmentsAllowed)
        guard var output = payload as? [String: Any] else { return jsonResult(payload) }
        // Supply the compatibility fields from the synchronized editor projection.
        switch method.name {
        case "models.list":
            let models = output["models"] as? [[String: Any]] ?? []
            output["models"] = models.map { model in
                var item = model
                if let estimate = model["estimate"] as? [String: Any] {
                    item["creditsPerUnit"] = estimate["pointsPerUnit"]
                    item["unit"] = estimate["unit"]
                }
                return item
            }
        case "footage.list":
            let result = try await MCPLibraryHandlers.handle(name: name, arguments: [:], context: context)
            let rows = (result["structuredContent"] as? [String: Any])?["items"] as? [[String: Any]] ?? []
            let indexed = Dictionary(uniqueKeysWithValues: rows.compactMap { row in (row["id"] as? String).map { ($0, row) } })
            let items = output["items"] as? [[String: Any]] ?? []
            return jsonResult(items.compactMap { row -> [String: Any]? in
                guard let id = row["id"] as? String, let old = indexed[id] else { return nil }
                return row.merging(old) { _, previous in previous }
            })
        case "footage.create", "footage.import":
            if let id = output["id"] as? String, let item = try? MCPLibraryHandlers.item(id: id, context: context) {
                output.merge(MCPLibraryHandlers.summary(item, context: context)) { current, _ in current }
            }
        case "sequence.create", "sequence.get":
            if let id = output["sequenceID"] as? String {
                output["id"] = id
                let result = try await MCPSequenceHandlers.handle(name: "sequence_get", arguments: ["sequence_id": id], context: context)
                if let old = result["structuredContent"] as? [String: Any] { output.merge(old) { current, _ in current } }
            }
        default: break
        }
        return jsonResult(output)
    }

    /// Build a single-text-content tools/call result envelope.
    static func textResult(_ text: String) -> [String: Any] {
        ["content": [["type": "text", "text": text]]]
    }

    /// Build a tools/call result envelope with both a JSON object (for clients that
    /// inspect structured content) and a textual fallback. Per the MCP spec,
    /// `structuredContent` must be a JSON object — arrays are wrapped in `{ items: [...] }`.
    static func jsonResult(_ payload: Any) -> [String: Any] {
        let structured: [String: Any]
        if let dict = payload as? [String: Any] {
            structured = dict
        } else if let arr = payload as? [Any] {
            structured = ["items": arr]
        } else {
            structured = ["value": payload]
        }
        let pretty = (try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted]))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        return [
            "content": [["type": "text", "text": pretty]],
            "structuredContent": structured
        ]
    }
}
