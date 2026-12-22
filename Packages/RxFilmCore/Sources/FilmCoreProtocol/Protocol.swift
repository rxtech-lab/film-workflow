import Foundation

/// A lossless representation of string and integer IDs. Never pass an ID
/// through Double (particularly important for clients with 64-bit counters).
public enum JSONValue: Codable, Sendable, Equatable, Hashable {
    case null, bool(Bool), int(Int), number(Double), string(String)
    case array([JSONValue]), object([String: JSONValue])

    public var string: String? { if case .string(let value) = self { return value }; return nil }
    public var int: Int? {
        switch self {
        case .int(let value): return value
        case .number(let value): return Int(exactly: value)
        default: return nil
        }
    }
    public var double: Double? {
        switch self {
        case .int(let value): return Double(value)
        case .number(let value): return value
        default: return nil
        }
    }
    public var bool: Bool? { if case .bool(let value) = self { return value }; return nil }
    public var object: [String: JSONValue]? { if case .object(let value) = self { return value }; return nil }
    public var array: [JSONValue]? { if case .array(let value) = self { return value }; return nil }
    public subscript(_ key: String) -> JSONValue? { object?[key] }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null }
        else if let value = try? container.decode(Bool.self) { self = .bool(value) }
        else if let value = try? container.decode(Int.self) { self = .int(value) }
        else if let value = try? container.decode(Double.self) { self = .number(value) }
        else if let value = try? container.decode(String.self) { self = .string(value) }
        else if let value = try? container.decode([JSONValue].self) { self = .array(value) }
        else { self = .object(try container.decode([String: JSONValue].self)) }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .int(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }

    public static func encode(_ value: some Encodable) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(value))
    }

    public func decode<T: Decodable>(_ type: T.Type) throws -> T {
        try JSONDecoder().decode(type, from: JSONEncoder().encode(self))
    }
}

public struct RPCError: Error, Codable, Sendable, LocalizedError, Equatable {
    public let code: Int
    public let message: String
    public let data: JSONValue?
    public var errorDescription: String? { message }

    public init(_ code: Int, _ message: String, data: JSONValue? = nil) {
        self.code = code
        self.message = message
        self.data = data
    }

    public static func invalidParams(_ message: String) -> Self { .init(-32602, message) }
    public static let cancelled = Self(-32800, "cancelled")
    public static let disconnected = Self(-32000, "session.closed")
    public static let incompatible = Self(-32002, "protocol.incompatible", data: .object([
        "protocolVersion": .string(FilmProtocol.version)
    ]))
    public static func locked(_ holder: FilmLockHolder?) -> Self {
        .init(-32001, "film.locked", data: holder.flatMap { try? JSONValue.encode($0) })
    }
    public var exitCode: Int32 {
        switch code {
        case -32600, -32601, -32602, -32700: 2
        case -32001: 3
        case -32010: 4
        case -32011: 5
        case -32800: 6
        default: 1
        }
    }
    public static func wrap(_ error: Error) -> Self {
        if let rpc = error as? Self { return rpc }
        if error is CancellationError { return .cancelled }
        return .init(-32603, error.localizedDescription)
    }
}

public struct RPCRequest: Codable, Sendable {
    public let jsonrpc: String
    public let id: JSONValue?
    public let method: String
    public let params: [String: JSONValue]

    public init(_ method: String, id: JSONValue? = nil, params: [String: JSONValue] = [:]) {
        self.jsonrpc = "2.0"
        self.id = id
        self.method = method
        self.params = params
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        jsonrpc = try values.decode(String.self, forKey: .jsonrpc)
        method = try values.decode(String.self, forKey: .method)
        id = values.contains(.id) ? try values.decode(JSONValue.self, forKey: .id) : nil
        guard jsonrpc == "2.0", id == nil || id == .null || id?.string != nil || id?.double != nil else {
            throw RPCError(-32600, "Invalid request")
        }
        params = try values.decodeIfPresent([String: JSONValue].self, forKey: .params) ?? [:]
    }

    public static func parse(_ line: Data) throws -> Self {
        do { return try JSONDecoder().decode(Self.self, from: line) }
        catch DecodingError.dataCorrupted { throw RPCError(-32700, "JSON parse error") }
        catch { throw RPCError(-32600, "Invalid request") }
    }
}

extension FilmMethod {
    /// Use the same declared types for raw RPC, MCP and --params. A wrong
    /// optional type must not silently turn an estimate into a submission.
    public func validate(_ params: [String: JSONValue]) throws {
        if inputSchema["additionalProperties"]?.bool == false,
           let unknown = params.keys.first(where: { properties[$0] == nil }) {
            throw RPCError.invalidParams("Unknown parameter \(unknown) for \(name)")
        }
        for key in inputSchema["required"]?.array?.compactMap(\.string) ?? [] where params[key] == nil {
            throw RPCError.invalidParams("Missing \(key)")
        }
        for (key, schema) in properties {
            guard let value = params[key] else { continue }
            guard value.matches(schema) else { throw RPCError.invalidParams("Invalid \(key)") }
        }
        if name == "initialize" {
            if let auth = params["auth"]?.object {
                // Omitting auth selects the default. A malformed explicit host
                // configuration must never fall back to an environment token.
                guard let mode = auth["mode"]?.string, ["host", "env", "standalone"].contains(mode),
                      auth.keys.allSatisfy({ $0 == "mode" || $0 == "accessToken" }) else {
                    throw RPCError.invalidParams("Expected auth.mode of host, env or standalone")
                }
                if let token = auth["accessToken"], mode != "host" || token.string == nil {
                    throw RPCError.invalidParams("auth.accessToken requires host mode and a string token")
                }
            }
            if params["models"]?.object?.values.contains(where: { $0.string == nil }) == true {
                throw RPCError.invalidParams("Model IDs must be strings")
            }
        }
    }
}

private extension JSONValue {
    func matches(_ schema: JSONValue) -> Bool {
        switch schema["type"]?.string {
        case "string": return string != nil
        case "integer": return int != nil
        case "number": return double?.isFinite == true
        case "boolean": return bool != nil
        case "object": return object != nil
        case "array":
            guard let array else { return false }
            guard let items = schema["items"] else { return true }
            return array.allSatisfy { $0.matches(items) }
        default: return true
        }
    }
}

public struct RPCResponse: Codable, Sendable {
    public let jsonrpc: String
    public let id: JSONValue
    public let result: JSONValue?
    public let error: RPCError?

    public init(id: JSONValue, result: JSONValue) {
        self.jsonrpc = "2.0"
        self.id = id
        self.result = result
        self.error = nil
    }

    public init(id: JSONValue, error: RPCError) {
        self.jsonrpc = "2.0"
        self.id = id
        self.result = nil
        self.error = error
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        jsonrpc = try values.decode(String.self, forKey: .jsonrpc)
        id = try values.decode(JSONValue.self, forKey: .id)
        error = try values.decodeIfPresent(RPCError.self, forKey: .error)
        result = values.contains(.result) ? try values.decode(JSONValue.self, forKey: .result) : nil
        guard jsonrpc == "2.0", (result == nil) != (error == nil) else {
            throw RPCError(-32600, "Invalid response")
        }
    }
}

public struct RPCNotification: Codable, Sendable {
    public let jsonrpc: String
    public let method: String
    public let params: JSONValue
    public init(_ method: String, params: JSONValue = .object([:])) {
        self.jsonrpc = "2.0"
        self.method = method
        self.params = params
    }
}

public enum FilmProtocol {
    public static let version = "1.0.0"
    // The wire version is independent of the shipping app or standalone CLI.
    public static let coreVersion: String = {
        let bundle = Bundle.main
        guard ["rxlab.film-workflow", "rxlab.film-workflow.core"].contains(bundle.bundleIdentifier),
              let version = bundle.infoDictionary?["CFBundleShortVersionString"] as? String else {
            return "0.0.0" // Unpackaged development executable.
        }
        return version
    }()
    // An attached host without an explicit endpoint uses its own build's
    // default. Never send its credentials to the first process's override.
    #if DEBUG
    public static let defaultFlowcyURL = "http://localhost:3000"
    #else
    public static let defaultFlowcyURL = "https://flowcy.dev"
    #endif
    public static let notifications = ["job.progress", "render.progress", "document.changed", "session.closing"]

    public static func isCompatible(_ version: String) -> Bool {
        let components = version.split(separator: ".", omittingEmptySubsequences: false)
        return components.count == 3 && components.first == "1" &&
            components.allSatisfy { component in
                !component.isEmpty && (component.count == 1 || !component.hasPrefix("0")) &&
                    component.utf8.allSatisfy { (48...57).contains($0) }
            }
    }
}
