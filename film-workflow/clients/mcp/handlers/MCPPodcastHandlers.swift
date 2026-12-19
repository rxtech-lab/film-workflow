import Foundation
import SwiftData

/// Podcast tools. A "podcast" is a narration item in the library (multi-speaker
/// TTS) seen line by line: the podcast's *content* is the item's ordered
/// paragraphs, its *speakers* map to `NarrativeSpeaker`, and the *backend* is
/// the TTS provider (Gemini | Azure). These tools give MCP clients a
/// conversational surface over that item: create one, add/update/remove lines,
/// discover the voices a backend supports, and patch its settings. The audio
/// itself comes from `narration_generate`.
@MainActor
enum MCPPodcastHandlers {
    static let descriptors: [MCPToolDescriptor] = [
        MCPToolDescriptor(
            name: "podcast_create",
            description: "Create a podcast: a narration item in the library whose lines are spoken by several TTS speakers. Returns the item, with its id (a footage_id), default backend and seeded default speaker. Generate the audio with narration_generate.",
            inputSchema: [
                "type": "object",
                "properties": [
                    "name": ["type": "string", "description": "Display name. Defaults to 'Untitled Podcast'."] as [String: Any]
                ]
            ]
        ),
        MCPToolDescriptor(
            name: "podcast_list_speakers",
            description: "List the speakers (available voices) and tunable params for a podcast backend. Pass `backend` ('Gemini' or 'Azure') to scope; omit to get both. Gemini exposes a fixed catalog of named voices (each with a vibe) and supports at most 2 speakers; Azure takes a free-form Azure short voice name plus prosody params (pitch/rate/volume), a speaking role, and a style degree. Use this before configuring speakers via podcast_update_settings.",
            inputSchema: [
                "type": "object",
                "properties": [
                    "backend": ["type": "string", "enum": ["Gemini", "Azure"], "description": "Which TTS backend to describe. Omit for all backends."] as [String: Any]
                ]
            ]
        ),
        MCPToolDescriptor(
            name: "podcast_add_content",
            description: "Append (or insert) one content line to a podcast. Each line is spoken by one speaker. `speaker_id` must reference a speaker on the item (footage_get lists them); if omitted the first speaker is used. Optional `index` inserts at that 0-based position instead of appending. Returns the created line (with its id) and the updated content list.",
            inputSchema: [
                "type": "object",
                "properties": [
                    "footage_id": ["type": "string", "description": "The narration item's id."] as [String: Any],
                    "content": ["type": "string", "description": "The text this speaker says."] as [String: Any],
                    "speaker_id": ["type": "string", "description": "Optional speaker UUID. Defaults to the first speaker."] as [String: Any],
                    "emotion": ["type": "string", "description": "Optional delivery/emotion hint (e.g. enthusiastic, sad, whispers)."] as [String: Any],
                    "index": ["type": "integer", "description": "Optional 0-based insert position. Defaults to end."] as [String: Any]
                ],
                "required": ["footage_id", "content"]
            ]
        ),
        MCPToolDescriptor(
            name: "podcast_update_content",
            description: "Update an existing podcast content line by id. Only the provided fields change. Returns the updated line and the full content list.",
            inputSchema: [
                "type": "object",
                "properties": [
                    "footage_id": ["type": "string", "description": "The narration item's id."] as [String: Any],
                    "content_id": ["type": "string", "description": "Content line UUID (a paragraph id)."] as [String: Any],
                    "content": ["type": "string", "description": "New text. Omit to leave unchanged."] as [String: Any],
                    "speaker_id": ["type": "string", "description": "New speaker UUID. Omit to leave unchanged."] as [String: Any],
                    "emotion": ["type": "string", "description": "New emotion hint. Omit to leave unchanged."] as [String: Any]
                ],
                "required": ["footage_id", "content_id"]
            ]
        ),
        MCPToolDescriptor(
            name: "podcast_remove_content",
            description: "Remove a podcast content line by id. Returns the remaining content list.",
            inputSchema: [
                "type": "object",
                "properties": [
                    "footage_id": ["type": "string", "description": "The narration item's id."] as [String: Any],
                    "content_id": ["type": "string", "description": "Content line UUID to remove."] as [String: Any]
                ],
                "required": ["footage_id", "content_id"]
            ]
        ),
        MCPToolDescriptor(
            name: "podcast_update_settings",
            description: "Patch podcast settings. Recognized fields: name, backend (Gemini|Azure), sceneDescription, notes, context, azureOutputFormat (mp3|wav), and speakers (array of {id?, displayName, voice (Gemini voice name), geminiVoice, azureVoice, azurePitch, azureRate, azureVolume, azureRole, azureStyleDegree}). Replacing `speakers` re-defines the podcast's cast; use podcast_list_speakers to discover valid voices/params. This does NOT touch content lines — use the podcast_*_content tools for those. Unknown keys are ignored.",
            inputSchema: [
                "type": "object",
                "properties": [
                    "footage_id": ["type": "string", "description": "The narration item's id."] as [String: Any],
                    "fields": ["type": "object", "additionalProperties": true, "description": "Settings to patch."] as [String: Any]
                ],
                "required": ["footage_id", "fields"]
            ]
        ),
        MCPToolDescriptor(
            name: "podcast_set_translation",
            description: "Store or update a translated variant of a narration/podcast script for a BCP-47 language (e.g. 'zh-Hans', 'ja', 'es') without modifying the original script. Pass translated `paragraphs` (matching original speaker ids and preserving any shortcodes like @pause(500ms)) plus optional translated `sceneDescription`, `notes`, `context`, and target-language `speakers` voice overrides. After saving, call `narration_generate` with the same `language` to synthesize audio for that language.",
            inputSchema: [
                "type": "object",
                "properties": [
                    "footage_id": ["type": "string", "description": "The narration item's id."] as [String: Any],
                    "language": ["type": "string", "description": "BCP-47 target language code, e.g. 'zh-Hans', 'ja', 'es'."] as [String: Any],
                    "paragraphs": [
                        "type": "array",
                        "description": "Translated paragraphs in order. Each item has `content` and optional `id`, `speakerId`, `emotion`.",
                        "items": [
                            "type": "object",
                            "properties": [
                                "id": ["type": "string"] as [String: Any],
                                "speakerId": ["type": "string"] as [String: Any],
                                "emotion": ["type": "string"] as [String: Any],
                                "content": ["type": "string"] as [String: Any]
                            ],
                            "required": ["content"]
                        ] as [String: Any]
                    ] as [String: Any],
                    "sceneDescription": ["type": "string"] as [String: Any],
                    "notes": ["type": "string"] as [String: Any],
                    "context": ["type": "string"] as [String: Any],
                    "speakers": [
                        "type": "array",
                        "description": "Optional speaker voice overrides for this language.",
                        "items": ["type": "object", "additionalProperties": true] as [String: Any]
                    ] as [String: Any],
                    "activate": ["type": "boolean", "description": "Switch the narration's activeLanguage to this language. Defaults to false."] as [String: Any]
                ],
                "required": ["footage_id", "language", "paragraphs"]
            ]
        )
    ]

    static let toolNames: Set<String> = Set(descriptors.map(\.name))

    static func canHandle(_ name: String) -> Bool { toolNames.contains(name) }

    static func handle(
        name: String,
        arguments: [String: Any],
        context: ModelContext
    ) async throws -> [String: Any] {
        switch name {
        case "podcast_create":
            let displayName = (arguments["name"] as? String) ?? "Untitled Podcast"
            let p = NarrativeProject(name: displayName)
            context.insert(p)
            try context.save()
            return MCPToolRegistry.jsonResult(MCPLibraryHandlers.narrationFull(p, context: context))

        case "podcast_list_speakers":
            return MCPToolRegistry.jsonResult(listSpeakers(backend: arguments["backend"] as? String))

        case "podcast_add_content":
            return try addContent(arguments: arguments, context: context)

        case "podcast_update_content":
            return try updateContent(arguments: arguments, context: context)

        case "podcast_remove_content":
            return try removeContent(arguments: arguments, context: context)

        case "podcast_update_settings":
            return try updateSettings(arguments: arguments, context: context)

        case "podcast_set_translation":
            return try setTranslation(arguments: arguments, context: context)

        default:
            throw MCPToolError.invalidArguments("unrecognized: \(name)")
        }
    }

    // MARK: - Backend catalog

    private static func listSpeakers(backend raw: String?) -> [String: Any] {
        let requested = raw.flatMap(NarrativeProvider.init(rawValue:))
        let backends: [NarrativeProvider] = requested.map { [$0] } ?? NarrativeProvider.allCases
        let emotions = EmotionPreset.allCases.map(\.rawValue)
        let out = backends.map { provider -> [String: Any] in
            switch provider {
            case .gemini:
                return [
                    "backend": provider.rawValue,
                    "maxSpeakers": provider.maxSpeakers as Any,
                    "voices": GeminiVoice.allCases.map { ["name": $0.rawValue, "vibe": $0.vibe] as [String: Any] },
                    "params": [
                        "speakerFields": ["voice", "emotion"],
                        "voiceField": "voice",
                        "emotions": emotions
                    ] as [String: Any]
                ]
            case .azure:
                return [
                    "backend": provider.rawValue,
                    "maxSpeakers": provider.maxSpeakers as Any,
                    // Azure voices are arbitrary Azure short names (e.g. en-US-JennyNeural);
                    // there's no fixed enum, so callers supply the string directly.
                    "voices": [] as [Any],
                    "params": [
                        "speakerFields": ["azureVoice", "azurePitch", "azureRate", "azureVolume", "azureRole", "azureStyleDegree", "emotion"],
                        "voiceField": "azureVoice",
                        "voiceNote": "Any Azure neural short name, e.g. en-US-JennyNeural.",
                        "roles": AzureRole.allCases.map(\.rawValue),
                        "pitch": AzureProsodyPreset.pitchSuggestions,
                        "rate": AzureProsodyPreset.rateSuggestions,
                        "volume": AzureProsodyPreset.volumeSuggestions,
                        "styleDegree": ["min": 0.01, "max": 2.0, "default": 1.0] as [String: Any],
                        "outputFormats": AzureAudioFormat.allCases.map(\.rawValue),
                        "emotions": emotions
                    ] as [String: Any]
                ]
            }
        }
        return ["backends": out]
    }

    // MARK: - Content (paragraph) mutations

    private static func addContent(arguments: [String: Any], context: ModelContext) throws -> [String: Any] {
        let p = try podcast(from: arguments, context: context)
        guard let content = arguments["content"] as? String else {
            throw MCPToolError.invalidArguments("missing content")
        }

        let speakerId: UUID
        if let raw = arguments["speaker_id"] as? String {
            guard let uuid = UUID(uuidString: raw), p.speakers.contains(where: { $0.id == uuid }) else {
                throw MCPToolError.invalidArguments("speaker_id does not match any speaker on this podcast")
            }
            speakerId = uuid
        } else if let first = p.speakers.first {
            speakerId = first.id
        } else {
            throw MCPToolError.invalidArguments("podcast has no speakers; configure speakers via podcast_update_settings first")
        }

        let paragraph = NarrativeParagraph(
            speakerId: speakerId,
            emotion: (arguments["emotion"] as? String) ?? "",
            content: content
        )

        if let index = intArg(arguments["index"]), index >= 0, index < p.paragraphs.count {
            p.paragraphs.insert(paragraph, at: index)
        } else {
            p.paragraphs.append(paragraph)
        }
        p.updatedAt = Date()
        try context.save()

        return MCPToolRegistry.jsonResult([
            "ok": true,
            "content": encodeParagraph(paragraph),
            "contents": p.paragraphs.map(encodeParagraph)
        ] as [String: Any])
    }

    private static func updateContent(arguments: [String: Any], context: ModelContext) throws -> [String: Any] {
        let p = try podcast(from: arguments, context: context)
        let id = try contentID(from: arguments)
        guard let index = p.paragraphs.firstIndex(where: { $0.id == id }) else {
            throw MCPToolError.invalidArguments("content_id not found on this podcast")
        }

        var paragraph = p.paragraphs[index]
        if let s = arguments["content"] as? String { paragraph.content = s }
        if let s = arguments["emotion"] as? String { paragraph.emotion = s }
        if let raw = arguments["speaker_id"] as? String {
            guard let uuid = UUID(uuidString: raw), p.speakers.contains(where: { $0.id == uuid }) else {
                throw MCPToolError.invalidArguments("speaker_id does not match any speaker on this podcast")
            }
            paragraph.speakerId = uuid
        }
        p.paragraphs[index] = paragraph
        p.updatedAt = Date()
        try context.save()

        return MCPToolRegistry.jsonResult([
            "ok": true,
            "content": encodeParagraph(paragraph),
            "contents": p.paragraphs.map(encodeParagraph)
        ] as [String: Any])
    }

    private static func removeContent(arguments: [String: Any], context: ModelContext) throws -> [String: Any] {
        let p = try podcast(from: arguments, context: context)
        let id = try contentID(from: arguments)
        guard p.paragraphs.contains(where: { $0.id == id }) else {
            throw MCPToolError.invalidArguments("content_id not found on this podcast")
        }
        p.paragraphs.removeAll { $0.id == id }
        p.updatedAt = Date()
        try context.save()

        return MCPToolRegistry.jsonResult([
            "ok": true,
            "removed": id.uuidString,
            "contents": p.paragraphs.map(encodeParagraph)
        ] as [String: Any])
    }

    // MARK: - Settings

    private static func updateSettings(arguments: [String: Any], context: ModelContext) throws -> [String: Any] {
        let p = try podcast(from: arguments, context: context)
        guard let fields = arguments["fields"] as? [String: Any] else {
            throw MCPToolError.invalidArguments("missing fields")
        }

        if let s = fields["name"] as? String { p.name = s }
        // Accept either `backend` (podcast vocabulary) or `provider` (model vocabulary).
        if let s = (fields["backend"] as? String) ?? (fields["provider"] as? String),
           NarrativeProvider(rawValue: s) != nil { p.provider = s }
        if let s = fields["sceneDescription"] as? String { p.sceneDescription = s }
        if let s = fields["notes"] as? String { p.notes = s }
        if let s = fields["context"] as? String { p.context = s }
        if let s = fields["azureOutputFormat"] as? String, AzureAudioFormat(rawValue: s) != nil { p.azureOutputFormat = s }
        if let arr = fields["speakers"] as? [[String: Any]] {
            p.speakers = arr.map(makeSpeaker(from:))
        }
        p.updatedAt = Date()
        try context.save()

        return MCPToolRegistry.jsonResult(MCPLibraryHandlers.narrationFull(p, context: context))
    }

    private static func setTranslation(arguments: [String: Any], context: ModelContext) throws -> [String: Any] {
        let p = try podcast(from: arguments, context: context)
        guard let rawLang = arguments["language"] as? String else {
            throw MCPToolError.invalidArguments("missing language")
        }
        let code: String
        do {
            code = try CaptionLanguage.normalized(rawLang)
        } catch {
            throw MCPToolError.invalidArguments("invalid language code: \(rawLang)")
        }
        guard !code.isEmpty else {
            throw MCPToolError.invalidArguments("language must be a non-empty BCP-47 code")
        }
        guard let rawParagraphs = arguments["paragraphs"] as? [[String: Any]] else {
            throw MCPToolError.invalidArguments("missing paragraphs array")
        }
        let defaultSpeakerId = p.speakers.first?.id ?? UUID()
        let translatedParagraphs: [NarrativeParagraph] = rawParagraphs.enumerated().map { idx, dict in
            let original = p.paragraphs.indices.contains(idx) ? p.paragraphs[idx] : nil
            let id = (dict["id"] as? String).flatMap(UUID.init(uuidString:)) ?? original?.id ?? UUID()
            let speakerId = (dict["speakerId"] as? String).flatMap(UUID.init(uuidString:)) ?? original?.speakerId ?? defaultSpeakerId
            let emotion = (dict["emotion"] as? String) ?? original?.emotion ?? ""
            let content = (dict["content"] as? String) ?? ""
            return NarrativeParagraph(id: id, speakerId: speakerId, emotion: emotion, content: content)
        }
        let existing = p.translation(for: code)
        let speakers: [NarrativeSpeaker]
        if let rawSpeakers = arguments["speakers"] as? [[String: Any]] {
            speakers = rawSpeakers.map(makeSpeaker(from:))
        } else {
            speakers = existing?.speakers ?? []
        }
        let variant = NarrativeTranslation(
            id: existing?.id ?? UUID(),
            languageCode: code,
            paragraphs: translatedParagraphs,
            sceneDescription: (arguments["sceneDescription"] as? String) ?? existing?.sceneDescription ?? p.sceneDescription,
            notes: (arguments["notes"] as? String) ?? existing?.notes ?? p.notes,
            context: (arguments["context"] as? String) ?? existing?.context ?? p.context,
            speakers: speakers,
            updatedAt: Date(),
            engine: (arguments["engine"] as? String) ?? existing?.engine ?? "",
            model: (arguments["model"] as? String) ?? existing?.model ?? ""
        )
        p.upsertTranslation(variant)
        if arguments["activate"] as? Bool == true {
            p.activeLanguage = code
        }
        try context.save()
        return MCPToolRegistry.jsonResult([
            "ok": true,
            "footage_id": p.id.uuidString,
            "language": code,
            "paragraphCount": translatedParagraphs.count,
            "supportedLanguages": p.supportedLanguages
        ] as [String: Any])
    }

    // MARK: - Helpers

    private static func podcast(from arguments: [String: Any], context: ModelContext) throws -> NarrativeProject {
        guard let id = arguments["footage_id"] as? String else {
            throw MCPToolError.invalidArguments("missing footage_id")
        }
        return try MCPLibraryHandlers.fetchNarration(id: id, context: context)
    }

    private static func contentID(from arguments: [String: Any]) throws -> UUID {
        guard let raw = arguments["content_id"] as? String, let uuid = UUID(uuidString: raw) else {
            throw MCPToolError.invalidArguments("missing or invalid content_id")
        }
        return uuid
    }

    private static func intArg(_ value: Any?) -> Int? {
        if let n = value as? Int { return n }
        if let n = value as? Double { return Int(n) }
        return nil
    }

    private static func encodeParagraph(_ para: NarrativeParagraph) -> [String: Any] {
        [
            "id": para.id.uuidString,
            "speakerId": para.speakerId.uuidString,
            "emotion": para.emotion,
            "content": para.content
        ]
    }

    private static func makeSpeaker(from dict: [String: Any]) -> NarrativeSpeaker {
        NarrativeSpeaker(
            id: (dict["id"] as? String).flatMap(UUID.init(uuidString:)) ?? UUID(),
            displayName: (dict["displayName"] as? String) ?? "",
            voice: (dict["voice"] as? String) ?? GeminiVoice.achernar.rawValue,
            geminiVoice: (dict["geminiVoice"] as? String) ?? "",
            azureVoice: (dict["azureVoice"] as? String) ?? "",
            azurePitch: (dict["azurePitch"] as? String) ?? "",
            azureRate: (dict["azureRate"] as? String) ?? "",
            azureVolume: (dict["azureVolume"] as? String) ?? "",
            azureRole: (dict["azureRole"] as? String) ?? "",
            azureStyleDegree: (dict["azureStyleDegree"] as? Double) ?? 1.0
        )
    }
}
