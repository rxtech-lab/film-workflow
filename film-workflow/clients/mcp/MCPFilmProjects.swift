import Foundation
import Observation
import SwiftData

/// Selections belong to the MCP client (or the built-in agent thread). The
/// packages themselves survive disconnects and are discoverable after relaunch.
@MainActor
@Observable
final class MCPFilmProjects {
    static let shared = MCPFilmProjects()

    struct Film: Identifiable {
        let url: URL
        let metadata: DocumentMetadata
        var id: UUID { metadata.id }
        var name: String { url.deletingPathExtension().lastPathComponent }
    }

    private let controller = ProjectDocumentController.shared
    private let root: URL
    private var selections: [UUID: Film] = [:]
    private(set) var sessions: [Film] = []

    init(root: URL = FileStorage.appSupportURL.appendingPathComponent("MCP Sessions", isDirectory: true)) {
        self.root = root.standardizedFileURL
        refresh()
    }

    static let descriptors: [MCPToolDescriptor] = [
        .init(name: "film_list",
              description: "List open, recent and automatic session projects. isSelected marks this client's default. isActive marks the front film. Use film_select to reopen or switch.",
              inputSchema: ["type": "object", "properties": [String: Any](), "additionalProperties": false]),
        .init(name: "film_create",
              description: "Create, open and select a new permanent film. Provide a name for a film in Movies, or an absolute .flowcycut package path. Never overwrites.",
              inputSchema: ["type": "object", "properties": [
                "name": ["type": "string"], "path": ["type": "string"]
              ], "additionalProperties": false]),
        .init(name: "film_select",
              description: "Open or focus a film and use it for subsequent calls in this session. Pass its id, absolute .flowcycut path or unique name.",
              inputSchema: ["type": "object", "properties": ["film": ["type": "string"]],
                            "required": ["film"], "additionalProperties": false])
    ]

    private func sessionURL(_ id: UUID) -> URL {
        root.appendingPathComponent("Session \(id.uuidString.prefix(8)).flowcycut", isDirectory: true)
    }

    private func isSession(_ film: Film) -> Bool {
        ProjectStorage.isPackage(film.url) &&
            film.url.standardizedFileURL.deletingPathExtension().path == sessionURL(film.id).deletingPathExtension().path
    }

    private func read(_ url: URL) -> Film? {
        guard ProjectStorage.isPackage(url),
              let metadata = try? ProjectDocument.readMetadata(at: url), metadata.mode == .video else { return nil }
        return Film(url: url.standardizedFileURL, metadata: metadata)
    }

    func refresh() {
        let urls = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        sessions = urls.compactMap { read($0) }.filter { isSession($0) }
            .sorted { $0.metadata.createdAt > $1.metadata.createdAt }
    }

    private func catalog() -> [Film] {
        refresh()
        var films = controller.openFilms.map { Film(url: $0.packageURL, metadata: $0.metadata) }
        var paths = Set(films.map { $0.url.path })
        for url in controller.recentDocumentURLs + sessions.map(\.url) {
            guard paths.insert(url.standardizedFileURL.path).inserted, let film = read(url) else { continue }
            films.append(film)
        }
        return films
    }

    private func summary(_ film: Film, selected: ModelContainer?) -> [String: Any] {
        let doc = controller.document(for: film.url)
        return ["id": film.id.uuidString, "path": film.url.path, "name": film.name,
                "isOpen": doc != nil, "isActive": doc != nil && doc === controller.activeFilm,
                "isSelected": doc != nil && doc?.container === selected, "isSession": isSession(film)]
    }

    func handle(_ name: String, arguments: [String: Any], session: UUID?, current: ModelContainer?) throws -> [String: Any] {
        let doc: ProjectDocument
        switch name {
        case "film_list":
            return MCPToolRegistry.jsonResult(catalog().map { summary($0, selected: current) })
        case "film_create":
            let url: URL
            if let path = arguments["path"] as? String {
                guard path.hasPrefix("/"), path.lowercased().hasSuffix(".flowcycut") else {
                    throw MCPToolError.invalidArguments("provide an absolute .flowcycut path")
                }
                url = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
            } else {
                guard let title = (arguments["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !title.isEmpty, !title.contains("/"), title != ".", title != ".." else {
                    throw MCPToolError.invalidArguments("provide a film name or absolute package path")
                }
                url = ProjectDocumentController.sanitized(URL.moviesDirectory.appendingPathComponent(title))
            }
            guard !url.pathComponents.dropLast().contains(where: ProjectStorage.isPackageComponent),
                  url.deletingLastPathComponent().resolvingSymlinksInPath().path != root.resolvingSymlinksInPath().path else {
                throw MCPToolError.invalidArguments("choose a location outside film packages and MCP Sessions")
            }
            doc = try controller.createDocument(at: url)
        case "film_select":
            guard let key = (arguments["film"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !key.isEmpty, key != "*" else { throw MCPToolError.invalidArguments("provide a film from film_list") }
            let matches: [Film]
            if key.hasPrefix("/") {
                matches = [read(URL(fileURLWithPath: key, isDirectory: true).standardizedFileURL)].compactMap { $0 }
            } else if let id = UUID(uuidString: key) {
                matches = catalog().filter { $0.id == id }
            } else {
                matches = catalog().filter { $0.name.localizedCaseInsensitiveCompare(key) == .orderedSame }
            }
            guard matches.count == 1, let film = matches.first else {
                throw MCPToolError.invalidArguments("expected one matching video film. Use a path from film_list")
            }
            doc = try open(film)
        default:
            throw MCPToolError.invalidArguments("unknown film tool")
        }
        select(doc, session: session)
        return MCPToolRegistry.jsonResult(summary(Film(url: doc.packageURL, metadata: doc.metadata), selected: doc.container))
    }

    private func open(_ film: Film) throws -> ProjectDocument {
        guard let current = read(film.url), current.id == film.id else {
            throw MCPToolError.invalidArguments("film has moved or changed. Call film_list")
        }
        if let doc = controller.document(for: film.url) {
            guard doc.id == film.id, doc.metadata.mode == .video else {
                throw MCPToolError.invalidArguments("another project is open at this path")
            }
            return doc
        }
        return try controller.openOrReuse(film.url)
    }

    private func select(_ document: ProjectDocument, session: UUID?) {
        if let session { selections[session] = Film(url: document.packageURL, metadata: document.metadata) }
        controller.activeDocument = document
        controller.requestOpen(document.packageURL)
    }

    func selectedDocument(for session: UUID) -> ProjectDocument? {
        guard let film = selections[session], let doc = controller.document(for: film.url),
              doc.id == film.id, doc.metadata.mode == .video else { return nil }
        return doc
    }

    func selectedContainer(session: UUID?, pin: String?) -> ModelContainer? {
        if let session, selections[session] != nil {
            return selectedDocument(for: session)?.container
        }
        if let pin {
            guard let id = UUID(uuidString: pin), let doc = controller.document(id: id),
                  doc.metadata.mode == .video else { return nil }
            return doc.container
        }
        guard let active = controller.activeFilm else { return nil }
        // An automatic window from a different client is not an implicit selection.
        if session != nil && isSession(Film(url: active.packageURL, metadata: active.metadata)) { return nil }
        return active.container
    }

    func endSession(_ session: UUID) {
        selections.removeValue(forKey: session)
    }
}

extension MCPFilmProjects {
    func containerForCreation(_ tool: String, arguments: [String: Any], session: UUID?, pinned: Bool) throws -> ModelContainer? {
        switch tool {
        case "footage_create": _ = try MCPLibraryHandlers.creationKind(arguments)
        case "footage_import": _ = try MCPLibraryHandlers.importSource(arguments)
        case "recording_screenshot" where arguments["save_to_library"] as? Bool == true: break
        case "marketplace_add_to_film" where arguments["item_id"] is String: break
        case "storyboard_create" where arguments["name"] is String: break
        case "folder_create" where arguments["name"] is String: break
        case "blender_create_scene", "sequence_create", "podcast_create", "caption_create": break
        default: return nil
        }

        let doc: ProjectDocument
        if let session, let film = selections[session] {
            doc = try open(film)
        } else {
            guard !pinned, arguments["folder_id"] as? String == nil, arguments["narration_id"] == nil else {
                throw MCPToolError.invalidArguments("select the source film with film_select")
            }
            let id = UUID()
            doc = try controller.createDocument(at: sessionURL(id), id: id)
            refresh()
        }
        select(doc, session: session)
        return doc.container
    }

    func show(_ film: Film) throws {
        select(try open(film), session: nil)
    }

    func trash(_ film: Film, moveToTrash: (URL) throws -> Void = {
        try FileManager.default.trashItem(at: $0, resultingItemURL: nil)
    }) throws {
        // Revalidate after the confirmation dialog. Never remove a normal film
        // or a replacement package, even if Finder changed it under us.
        let url = film.url.standardizedFileURL
        guard isSession(film), try url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false,
              let current = read(url), current.id == film.id else {
            throw MCPToolError.invalidArguments("session project has moved or changed")
        }
        guard controller.document(for: url) == nil else {
            throw MCPToolError.invalidArguments("close the film window before moving this session to Trash")
        }
        try moveToTrash(url)
        selections = selections.filter { $0.value.url.path != url.path }
        refresh()
    }
}
