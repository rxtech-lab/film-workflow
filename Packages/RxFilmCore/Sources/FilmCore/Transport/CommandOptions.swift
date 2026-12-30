import Foundation
import FilmCoreProtocol

struct CommandOptions {
    enum Mode { case importPortable(source: URL, sequence: UUID, destination: URL), serve, mcp, desktop(UInt16), schema, version, help, update(CoreUpdater.Action), command(FilmMethod) }
    let mode: Mode
    var film: URL?
    var resources: String?
    var parent: Int32?
    var noAttach = false
    var create = false
    var initialize = [String: JSONValue]()
    var params = [String: JSONValue]()

    init(_ arguments: [String]) throws {
        if let action = CoreUpdater.Action(arguments) {
            mode = .update(action)
            return
        }
        var words = [String]()
        var flags = [String: String]()
        var index = 0
        while index < arguments.count {
            let arg = arguments[index]
            index += 1
            guard arg.hasPrefix("--") else { words.append(arg); continue }
            let split = arg.dropFirst(2).split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let flag = String(split[0])
            let raw: String
            if split.count == 2 { raw = String(split[1]) }
            else if ["version", "help", "json", "stdio", "no-attach", "create", "estimate", "desktop"].contains(flag) {
                raw = "true"
            } else {
                guard index < arguments.count, !arguments[index].hasPrefix("--") else {
                    throw RPCError.invalidParams("Missing argument to --\(flag)")
                }
                raw = arguments[index]
                index += 1
            }
            guard flags.updateValue(raw, forKey: flag) == nil else {
                throw RPCError.invalidParams("Duplicate --\(flag)")
            }
        }
        if let desktop = flags.removeValue(forKey: "desktop") {
            guard words == ["mcp"], desktop == "true",
                  let port = UInt16(flags.removeValue(forKey: "port") ?? "7711"),
                  port > 0, flags.isEmpty else {
                throw RPCError.invalidParams("Use mcp --desktop [--port 7711]")
            }
            mode = .desktop(port)
            return
        }
        if flags.removeValue(forKey: "version") != nil { mode = .version; return }
        if flags.removeValue(forKey: "help") != nil || arguments.isEmpty { mode = .help; return }
        flags.removeValue(forKey: "json")
        resources = flags.removeValue(forKey: "resources-dir")
        noAttach = flags.removeValue(forKey: "no-attach") != nil
        if let path = flags.removeValue(forKey: "film") { film = URL(fileURLWithPath: path) }
        switch words {
        case ["film", "import-portable-sequence"]:
            guard let film, let source = flags.removeValue(forKey: "source"), !source.isEmpty,
                  let sequence = flags.removeValue(forKey: "sequence-id").flatMap(UUID.init(uuidString:)),
                  flags.isEmpty else {
                throw RPCError.invalidParams("Use film import-portable-sequence --source <portable film> --sequence-id <id> --film <new film>")
            }
            mode = .importPortable(source: URL(fileURLWithPath: source), sequence: sequence, destination: film)
            return
        case ["serve"]:
            guard flags.removeValue(forKey: "stdio") != nil else { throw RPCError.invalidParams("Use serve --stdio") }
            mode = .serve
            create = flags.removeValue(forKey: "create") != nil
            guard !create || film != nil else { throw RPCError.invalidParams("--create requires --film") }
            if let raw = flags.removeValue(forKey: "parent-pid") {
                guard let pid = Int32(raw), pid > 0 else { throw RPCError.invalidParams("Invalid parent PID") }
                parent = pid
            }
            if let id = flags.removeValue(forKey: "film-id") { params["filmID"] = .string(id) }
            if let raw = flags.removeValue(forKey: "mode") { params["mode"] = .string(raw) }
        case ["schema"]: mode = .schema
        case ["mcp"]:
            guard film != nil else { throw RPCError.invalidParams("mcp requires --film") }
            mode = .mcp
        default:
            guard let method = FilmMethod.all.first(where: { $0.command == words }), method.name != "initialize",
                  method.name != "auth.setToken" else { throw RPCError.invalidParams("Unknown command. Try --help") }
            mode = .command(method)
            create = method.name == "film.create"
            if let json = flags.removeValue(forKey: "params") { params = try Self.object(json) }
            for (key, spec) in method.properties {
                guard key != "maxCredits", let raw = flags.removeValue(forKey: FilmMethod.kebab(key)) else { continue }
                params[key] = try Self.value(raw, type: spec["type"]?.string ?? "string")
            }
            for field in ["path", "outputDir"] {
                if let path = params[field]?.string {
                    params[field] = .string(URL(fileURLWithPath: path).standardizedFileURL.path)
                }
            }
            if create || method.name == "film.open" {
                if let path = params["path"]?.string {
                    guard film == nil || film?.standardizedFileURL.path == path else {
                        throw RPCError.invalidParams("--film and --path specify different films")
                    }
                    film = URL(fileURLWithPath: path)
                }
                guard let film else { throw RPCError.invalidParams("--film required") }
                params["path"] = .string(film.path)
                initialize["filmID"] = params["filmID"]
                initialize["mode"] = params["mode"]
            }
            try method.validate(params)
        }
        if let raw = flags.removeValue(forKey: "max-credits") {
            initialize["maxCredits"] = try Self.value(raw, type: "integer")
            guard let limit = initialize["maxCredits"]?.int, limit >= 0 else {
                throw RPCError.invalidParams("--max-credits must be non-negative")
            }
        }
        if let json = flags.removeValue(forKey: "models") { initialize["models"] = .object(try Self.object(json)) }
        let env = ProcessInfo.processInfo.environment
        let auth = flags.removeValue(forKey: "auth") ?? (words == ["auth", "login"] ? "standalone" : "env")
        guard ["env", "host", "standalone"].contains(auth) else {
            throw RPCError.invalidParams("--auth must be host, env or standalone")
        }
        initialize["auth"] = .object(["mode": .string(auth)])
        if let endpoint = flags.removeValue(forKey: "flowcy-base-url") ?? env["FLOWCY_BASE_URL"] ?? env["AppFlowcyBaseURL"] {
            initialize["flowcyBaseURL"] = .string(endpoint)
        }
        guard let extra = flags.keys.first else { return }
        throw RPCError.invalidParams("Unknown option --\(extra)")
    }

    static func object(_ text: String) throws -> [String: JSONValue] {
        guard let value = try? JSONDecoder().decode([String: JSONValue].self, from: Data(text.utf8)) else {
            throw RPCError.invalidParams("Expected a JSON object")
        }
        return value
    }

    private static func value(_ raw: String, type: String) throws -> JSONValue {
        switch type {
        case "boolean": if let value = Bool(raw) { return .bool(value) }
        case "integer": if let value = Int(raw) { return .int(value) }
        case "number": if let value = Double(raw), value.isFinite { return .number(value) }
        case "object": return .object(try object(raw))
        case "array":
            if let values = try? JSONDecoder().decode([JSONValue].self, from: Data(raw.utf8)) { return .array(values) }
        default: return .string(raw)
        }
        throw RPCError.invalidParams("Expected \(type)")
    }
}
