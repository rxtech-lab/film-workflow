import Foundation

/// The command line, MCP server, dispatcher and schema all refer to this table.
/// Parameter names keep their JSON spelling here. Uppercase runs such as ID
/// become a single word for command-line flags.
public struct FilmMethod: Codable, Sendable {
    public let name: String
    public let summary: String
    public let mutating: Bool
    public let inputSchema: JSONValue

    public var toolName: String { command.joined(separator: "_").replacingOccurrences(of: "-", with: "_") }
    public var command: [String] { name.split(separator: ".").map { Self.kebab(String($0)) } }
    public var properties: [String: JSONValue] { inputSchema["properties"]?.object ?? [:] }

    public static func kebab(_ name: String) -> String {
        name.replacingOccurrences(of: "([a-z0-9])([A-Z])", with: "$1-$2", options: .regularExpression)
            .lowercased()
    }

    public var tool: JSONValue {
        .object(["name": .string(toolName), "description": .string(summary), "inputSchema": inputSchema,
                 "annotations": .object(["readOnlyHint": .bool(!mutating)])])
    }

    private init(_ name: String, _ summary: String, changes: Bool = false, _ parameters: String = "") {
        self.name = name
        self.summary = summary
        self.mutating = changes
        var properties = [String: JSONValue]()
        var required = [JSONValue]()
        for field in parameters.split(separator: " ") {
            let parts = field.split(separator: ":")
            let key = String(parts[0].prefix { $0 != "?" })
            let type = parts.count == 2 ? String(parts[1]) : "string"
            var definition: [String: JSONValue] = ["type": .string(type)]
            if type == "array" {
                let element = ["entityIDs", "segmentIDs", "paths", "deletePaths"].contains(key) ? "string" : "object"
                definition["items"] = .object(["type": .string(element)])
            }
            properties[key] = .object(definition)
            if !parts[0].hasSuffix("?") { required.append(.string(key)) }
        }
        var schema: [String: JSONValue] = ["type": .string("object"), "properties": .object(properties),
                                           "required": .array(required)]
        // Never ignore misspelled cost controls on a session or a paid request.
        if name == "initialize" || name.hasPrefix("generate.") || name == "caption.transcribe" || name == "caption.translate" {
            schema["additionalProperties"] = .bool(false)
        }
        inputSchema = .object(schema)
    }

    private static let generation = "footageID idempotencyKey? model? language? estimate?:boolean maxCredits?:integer"
    public static let all: [Self] = [
        .init("initialize", "Negotiate the protocol and configure this client's credentials and model defaults.",
              "protocolVersion? auth?:object models?:object flowcyBaseURL? maxCredits?:integer"),
        .init("auth.setToken", "Replace the host access token for this connection.", changes: true, "accessToken"),
        .init("auth.login", "Sign in with standalone browser OAuth.", changes: true),
        .init("film.create", "Create and exclusively open a film package.", changes: true, "path filmID? mode?"),
        .init("film.open", "Open an existing film package.", "path"),
        .init("film.info", "Read the current film metadata."),
        .init("workspace.load", "Read the saved workspace layout."),
        .init("workspace.save", "Replace the workspace without changing the film revision.", changes: true, "layout:object"),
        .init("document.snapshot", "Read the current film, library, takes, sequences and revision.", "entityIDs?:array"),
        .init("document.applyChanges", "Commit a document change at an expected revision.", changes: true,
              "changes:object expectedRevision:integer mutationID files?:array"),
        .init("recording.import", "Import a staged recording into the film.", changes: true, "path name? kind?"),
        .init("footage.list", "List library footage."),
        .init("footage.create", "Create a footage item.", changes: true, "name kind prompt? source? path? segments?:array"),
        .init("footage.update", "Rename footage or select its active take.", changes: true, "id name? prompt? activeTakeID?"),
        .init("footage.import", "Import local media into this film.", changes: true, "path name?"),
        .init("footage.delete", "Delete a footage item.", changes: true, "id"),
        .init("sequence.create", "Create an empty timeline.", changes: true, "name? width?:integer height?:integer fps?:integer"),
        .init("sequence.get", "Read a timeline and revision.", "sequenceID"),
        .init("sequence.addClip", "Add a source clip to a timeline.", changes: true,
              "sequenceID sourceID trackID? start?:number duration?:number inPoint?:number ripple?:boolean expectedSequenceRevision?:integer"),
        .init("sequence.findGaps", "Find gaps on the selected timeline.", "sequenceID trackID?"),
        .init("sequence.closeGap", "Close a timeline gap.", changes: true, "sequenceID trackID? start?:number fill? expectedSequenceRevision?:integer"),
        .init("sequence.applyEdit", "Atomically replace a timeline at a known revision.", changes: true,
              "sequenceID expectedSequenceRevision:integer mutationID timeline:object"),
        .init("sequence.previewSnapshot", "Prepare playback sources, omitting unchanged entries when knownSourceVersions is supplied.",
              "sequenceID language? knownSourceVersions?:object"),
        .init("sequence.render", "Export a timeline and register its output.", changes: true,
              "sequenceID language? outputDir? options?:object captions?:object blenderMovies?:object preset? container? includeAudio?:boolean includeCaptions?:boolean expectedSequenceRevision?:integer"),
        .init("generate.image", "Generate an image take. Supply an idempotencyKey unless estimating.", changes: true, generation),
        .init("generate.video", "Generate a video take. Supply an idempotencyKey unless estimating.", changes: true, generation + " restartLocal?:boolean"),
        .init("generate.music", "Generate music. Supply an idempotencyKey unless estimating.", changes: true, generation),
        .init("generate.narration", "Generate narration. Supply an idempotencyKey unless estimating.", changes: true, generation),
        .init("generate.resume", "Resume an existing generation job.", changes: true,
              "footageID idempotencyKey? estimate?:boolean maxCredits?:integer"),
        .init("generate.status", "Read generation status.", "footageID"),
        .init("caption.transcribe", "Transcribe a footage item.", changes: true, "footageID model? language? provider? maxRunes?:integer minConfidence?:number termsHint? idempotencyKey? fallbackProvider? fallbackModel?"),
        .init("caption.translate", "Translate captions.", changes: true, "footageID language model? segmentIDs?:array overwrite?:boolean respectGlossary?:boolean idempotencyKey?"),
        .init("caption.listSegments", "Read timed caption segments.", "captionID language?"),
        .init("caption.updateSegment", "Replace one caption line.", changes: true, "captionID segmentID text language?"),
        .init("caption.export", "Export captions to a file.", changes: true, "captionID path language?"),
        .init("remotion.render", "Render a standalone composition as a version.", changes: true,
              "footageID width?:integer height?:integer fps?:integer language? preserveAlpha?:boolean force?:boolean"),
        .init("remotion.screenshot", "Capture a composition frame.", changes: true, "footageID frame?:integer language? outputDir?"),
        .init("remotion.edit", "Replace the Composition.tsx source.", changes: true, "footageID source language?"),
        .init("remotion.readFiles", "Read a composition's source files below src/. Omit paths to read all of them.",
              "footageID paths?:array language?"),
        .init("remotion.writeFiles", "Create or replace source files below src/, and delete deletePaths, as one change. "
              + "Each entry of files is {path, source}. Files are saved without compiling them; use remotion.screenshot to check them.",
              changes: true, "footageID files:array deletePaths?:array language?"),
        .init("remotion.editFiles", "Edit source files below src/ as one change. Each entry of edits is {path, oldString, newString}, "
              + "applied in order. oldString must match exactly one place. If one doesn't, no file changes.",
              changes: true, "footageID edits:array language?"),
        .init("models.list", "List Flowcy models.", "capability?")
    ]

    // Connections, credentials and committing the app's in-memory projection
    // are host operations. Agents edit via the domain-specific methods.
    public static let tools = all.filter {
        !["initialize", "auth.setToken", "auth.login", "film.open", "film.create", "document.applyChanges"].contains($0.name)
    }
    public static func named(_ name: String) -> Self? { all.first { $0.name == name } }

    // This is a deterministic schema change detector, not an integrity signature.
    public static let schemaHash: String = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let bytes = (try? encoder.encode(all)) ?? Data()
        return String(bytes.reduce(UInt64(14695981039346656037)) { ($0 ^ UInt64($1)) &* 1099511628211 }, radix: 16)
    }()

    public static var schema: JSONValue {
        .object(["protocolVersion": .string(FilmProtocol.version),
                 "coreVersion": .string(FilmProtocol.coreVersion),
                 "schemaHash": .string(schemaHash),
                 "methods": .array(all.compactMap { try? .encode($0) }),
                 "notifications": .array(FilmProtocol.notifications.map { .string($0) })])
    }
}
