import Foundation
import SwiftData

/// Caption tools.
///
/// A captions item in the library owns an audio source, a speaker roster, and
/// an ordered list of timed captions, kept in transcript versions. These tools
/// let an MCP client transcribe audio, read and correct captions, translate
/// them and export VTT/SRT/text. On a sequence the item is one clip on the
/// overlay track, drawn into the picture at render time.
///
/// Two deliberate shape choices, both about result size: listing captions is
/// **paginated**, and export writes a file and returns its path rather than
/// inlining the body. A one-hour transcript is hundreds of kilobytes and would
/// otherwise blow the response budget on every call.
@MainActor
enum MCPCaptionHandlers {
    static let descriptors: [MCPToolDescriptor] = [
        MCPToolDescriptor(
            name: "caption_create",
            description: "Create a captions item in the library. Optionally attach audio immediately: pass `narration_id` to caption a generated narration (timings come from the speech service, caption text stays exactly as written in the narration), or `audio_path` for an absolute path to an audio file on disk, which is copied into the film. Then run caption_transcribe. Returns the item's state; its id is the `footage_id` the other caption tools take.",
            inputSchema: [
                "type": "object",
                "properties": [
                    "name": ["type": "string", "description": "Display name. Defaults to 'Untitled Captions'."] as [String: Any],
                    "narration_id": ["type": "string", "description": "Optional id of a narration item whose newest take should be captioned."] as [String: Any],
                    "audio_path": ["type": "string", "description": "Optional absolute path to an audio file to import."] as [String: Any],
                    "provider": ["type": "string", "enum": ["WhisperKit", "OpenAI", "Azure", "Gemini"], "description": "Optional transcription provider override. Gemini is the saved identifier for Flowcy Gateway. Omit to use the app default."] as [String: Any],
                    "language": ["type": "string", "description": "Optional BCP-47 language hint (e.g. 'en-US', 'zh-CN'). Omit to auto-detect."] as [String: Any],
                    "max_speakers": ["type": "integer", "description": "Optional speaker cap for diarization (2-35). Only used by Azure."] as [String: Any]
                ]
            ]
        ),
        MCPToolDescriptor(
            name: "caption_transcribe",
            description: "Run transcription on a captions item's audio. This creates a NEW transcript version and makes it active; earlier versions and their captions are kept and can be restored with caption_versions. Translations carry over to the new version for captions whose text came out unchanged. For an item made from a narration this aligns the narration's own text to the audio (timings only from the speech service); otherwise it transcribes the audio directly. This can take minutes for long audio. Returns a summary including how many captions were created and any warning about degraded timings or missing speaker detection.",
            inputSchema: [
                "type": "object",
                "properties": [
                    "footage_id": ["type": "string", "description": "The captions item's id."] as [String: Any],
                    "note": ["type": "string", "description": "Optional short label for this version, shown in the app's version list."] as [String: Any]
                ],
                "required": ["footage_id"]
            ]
        ),
        MCPToolDescriptor(
            name: "caption_versions",
            description: "List a captions item's transcript versions, each with its number, language, provider, caption count and translation status. Pass `activate` with a version number to switch which version the editor and every export use. Switching is non-destructive; pass `delete` with a version number to remove one permanently (the last remaining version cannot be deleted).",
            inputSchema: [
                "type": "object",
                "properties": [
                    "footage_id": ["type": "string", "description": "The captions item's id."] as [String: Any],
                    "activate": ["type": "integer", "description": "Version number to make active."] as [String: Any],
                    "delete": ["type": "integer", "description": "Version number to delete permanently."] as [String: Any]
                ],
                "required": ["footage_id"]
            ]
        ),
        MCPToolDescriptor(
            name: "caption_translate",
            description: "Translate the active transcript version into another language, using the app's configured AI backend. Existing translations in other languages are untouched. By default only captions with no translation — or whose text changed since they were translated — are processed, so re-running after a few edits is cheap; pass `scope: \"all\"` to redo everything, including translations the user edited by hand. Apple's on-device translation engine cannot be used here because it only exists inside the app's UI. Captions the model can't manage are skipped rather than failing the run and reported as `failed`; they keep no translation, so calling again with the default scope retries exactly those. Where a caption uses a glossary term from the item, the stored translation keeps a `{{Term}}` placeholder that resolves to the term's wording for that language, so editing the wording later updates every caption without re-translating. Returns how many captions were written and the language's completion counts.",
            inputSchema: [
                "type": "object",
                "properties": [
                    "footage_id": ["type": "string", "description": "The captions item's id."] as [String: Any],
                    "target_language": ["type": "string", "description": "BCP-47 language to translate into, e.g. 'zh-Hans', 'es', 'ja'."] as [String: Any],
                    "scope": ["type": "string", "enum": ["missing_or_stale", "all"], "description": "Which captions to translate. Defaults to missing_or_stale."] as [String: Any]
                ],
                "required": ["footage_id", "target_language"]
            ]
        ),
        MCPToolDescriptor(
            name: "caption_set_translations",
            description: "Batch-write translated caption lines for a BCP-47 language directly on the active transcript version. Use this when you have translated the captions yourself so your exact translations are stored without calling a separate translation model. Pass `translations` as an array of `{index, text}` (0-based caption index from caption_list_segments). Preserves glossary `{{Term}}` placeholders when provided.",
            inputSchema: [
                "type": "object",
                "properties": [
                    "footage_id": ["type": "string", "description": "The captions item's id."] as [String: Any],
                    "language": ["type": "string", "description": "BCP-47 target language code, e.g. 'zh-Hans', 'ja', 'es'."] as [String: Any],
                    "translations": [
                        "type": "array",
                        "description": "Batch of `{index, text}` pairs for active segments.",
                        "items": [
                            "type": "object",
                            "properties": [
                                "index": ["type": "integer", "description": "0-based caption index."] as [String: Any],
                                "text": ["type": "string", "description": "Translated text for that caption."] as [String: Any]
                            ],
                            "required": ["index", "text"]
                        ] as [String: Any]
                    ] as [String: Any],
                    "activate": ["type": "boolean", "description": "Switch the caption item's displayedTranslationLanguage to this language. Defaults to false."] as [String: Any],
                    "engine": ["type": "string", "description": "Optional engine name recorded on the translation metadata."] as [String: Any],
                    "model": ["type": "string", "description": "Optional model name recorded on the translation metadata."] as [String: Any]
                ],
                "required": ["footage_id", "language", "translations"]
            ]
        ),
        MCPToolDescriptor(
            name: "caption_list_segments",
            description: "List a captions item's captions, paginated. Each entry has its index, start/end milliseconds, text, speaker, and word count. Use `offset`/`limit` to page; the response reports `total` and `hasMore`. Pass `include_words: true` to get per-word timings (verbose — prefer paging with a small limit).",
            inputSchema: [
                "type": "object",
                "properties": [
                    "footage_id": ["type": "string", "description": "The captions item's id."] as [String: Any],
                    "offset": ["type": "integer", "description": "0-based start index. Defaults to 0."] as [String: Any],
                    "limit": ["type": "integer", "description": "Maximum entries to return. Defaults to 50, capped at 200."] as [String: Any],
                    "include_words": ["type": "boolean", "description": "Include per-word timings. Defaults to false."] as [String: Any],
                    "include_translations": ["type": "boolean", "description": "Include each caption's translations, keyed by language code. Glossary terms are already substituted; `translationsRaw` carries the stored form with its `{{Term}}` placeholders whenever the two differ. Defaults to true."] as [String: Any]
                ],
                "required": ["footage_id"]
            ]
        ),
        MCPToolDescriptor(
            name: "caption_update_segment",
            description: "Update one caption by 0-based index. Only the fields you pass change. Editing `text` re-matches word timings to the new wording; editing `start_ms`/`end_ms` rescales them. `speaker` may be a speaker id or an existing speaker label. To rewrite this caption's translation in one language, pass `translation` with `translation_language` — an empty `translation` clears it, and what you write counts as hand-edited, so a later caption_translate pass leaves it alone. Use a `{{Term}}` placeholder where a glossary term appears. Returns the updated caption.",
            inputSchema: [
                "type": "object",
                "properties": [
                    "footage_id": ["type": "string", "description": "The captions item's id."] as [String: Any],
                    "index": ["type": "integer", "description": "0-based caption index."] as [String: Any],
                    "text": ["type": "string", "description": "New caption text."] as [String: Any],
                    "start_ms": ["type": "integer", "description": "New start time in milliseconds."] as [String: Any],
                    "end_ms": ["type": "integer", "description": "New end time in milliseconds."] as [String: Any],
                    "speaker": ["type": "string", "description": "Speaker id or label to assign."] as [String: Any],
                    "translation": ["type": "string", "description": "New translated text for `translation_language`. Empty string removes the translation."] as [String: Any],
                    "translation_language": ["type": "string", "description": "BCP-47 language the `translation` is written in, e.g. 'zh-Hans'."] as [String: Any]
                ],
                "required": ["footage_id", "index"]
            ]
        ),
        MCPToolDescriptor(
            name: "caption_set_speakers",
            description: "Rename or replace the speaker roster. Pass `rename` to change one label, or `labels` to replace the whole roster in order. Renaming preserves which captions are assigned to that speaker; replacing the roster reassigns captions positionally. Returns the roster.",
            inputSchema: [
                "type": "object",
                "properties": [
                    "footage_id": ["type": "string", "description": "The captions item's id."] as [String: Any],
                    "rename": [
                        "type": "object",
                        "description": "Rename a single speaker.",
                        "properties": [
                            "from": ["type": "string", "description": "Current label or speaker id."] as [String: Any],
                            "to": ["type": "string", "description": "New label."] as [String: Any]
                        ],
                        "required": ["from", "to"]
                    ] as [String: Any],
                    "labels": ["type": "array", "items": ["type": "string"], "description": "Replacement roster, in order."] as [String: Any]
                ],
                "required": ["footage_id"]
            ]
        ),
        MCPToolDescriptor(
            name: "caption_export",
            description: "Render captions to a file and return its absolute path. `format` is vtt, srt, text or json. `granularity` is sentence (one cue per caption), word (one cue per word), or word_karaoke (WebVTT only, inline word timings). To include a translation, pass `translation` with a language code and `mode` (bilingual puts the original above the translation, translation_only replaces it). To write one file per language in one call, pass `languages` — then `destination` is treated as a DIRECTORY and files are named {item name}_{language_code}.{ext}. Returns paths, byte sizes and cue counts — never the file body, which can be hundreds of kilobytes.",
            inputSchema: [
                "type": "object",
                "properties": [
                    "footage_id": ["type": "string", "description": "The captions item's id."] as [String: Any],
                    "format": ["type": "string", "enum": ["vtt", "srt", "text", "json"], "description": "Output format. Defaults to vtt."] as [String: Any],
                    "granularity": ["type": "string", "enum": ["sentence", "word", "word_karaoke"], "description": "Cue granularity. Defaults to sentence. Forced to sentence when a translation is included."] as [String: Any],
                    "speaker_style": ["type": "string", "enum": ["none", "prefix", "vtt_voice_tag"], "description": "How to render speaker names. Defaults to prefix."] as [String: Any],
                    "translation": ["type": "string", "description": "BCP-47 language of a translation to include. Omit for original only."] as [String: Any],
                    "mode": ["type": "string", "enum": ["original", "bilingual", "translation_only"], "description": "How the translation and original share a cue. Defaults to bilingual when `translation` is set."] as [String: Any],
                    "languages": ["type": "array", "items": ["type": "string"], "description": "Write one file per language. Use an empty string for the original. `destination` becomes a directory."] as [String: Any],
                    "destination": ["type": "string", "description": "Optional absolute output path, or a directory when `languages` is used. Defaults to app storage."] as [String: Any]
                ],
                "required": ["footage_id"]
            ]
        ),
        MCPToolDescriptor(
            name: "caption_search_segments",
            description: "Find captions containing the given words. Matching ignores case, accents and punctuation, so 'dont' matches \"don't\". Returns matching captions with their 0-based index, times and text, plus `total` matches found. Use this instead of paging through caption_list_segments when you know roughly what you're looking for.",
            inputSchema: [
                "type": "object",
                "properties": [
                    "footage_id": ["type": "string", "description": "The captions item's id."] as [String: Any],
                    "query": ["type": "string", "description": "Words to look for. A caption matches when it contains any of them."] as [String: Any],
                    "limit": ["type": "integer", "description": "Maximum matches to return. Defaults to 20, capped at 100."] as [String: Any],
                    "context": ["type": "integer", "description": "Also return this many captions either side of each match. Defaults to 0, capped at 3."] as [String: Any],
                    "include_translations": ["type": "boolean", "description": "Include each caption's translations, keyed by language code. Glossary terms are already substituted; `translationsRaw` carries the stored form with its `{{Term}}` placeholders whenever the two differ. Defaults to true."] as [String: Any]
                ],
                "required": ["footage_id", "query"]
            ]
        ),
        MCPToolDescriptor(
            name: "caption_propose_edits",
            description: "Propose changes to captions for the user to review. Nothing is written: the proposal appears in the app's caption assistant, where the user approves or rejects each change individually. Use this rather than caption_update_segment or caption_translate whenever you are acting on a user's conversational request. Each edit names a 0-based caption `index` and a `kind`: replace_text (pass `text`), split (pass `pieces`, which must contain the same words as the original — punctuation may differ), merge_with_next, delete, retime (pass `start_ms` and/or `end_ms`; word timings rescale into the new span), or set_translation (pass `language` and `text` to rewrite one caption's translation in one language — an empty `text` clears it). set_translation is how you fix a single translated line: caption_translate only works version-wide. An approved translation counts as hand-written, so a later caption_translate pass leaves it alone. Returns how many edits were accepted and which were rejected, with reasons.",
            inputSchema: [
                "type": "object",
                "properties": [
                    "footage_id": ["type": "string", "description": "The captions item's id."] as [String: Any],
                    "summary": ["type": "string", "description": "One line describing the batch, shown above the review list."] as [String: Any],
                    "edits": [
                        "type": "array",
                        "description": "The changes to propose.",
                        "items": [
                            "type": "object",
                            "properties": [
                                "index": ["type": "integer", "description": "0-based caption index."] as [String: Any],
                                "kind": ["type": "string", "enum": ["replace_text", "split", "merge_with_next", "delete", "retime", "set_translation"], "description": "What to do."] as [String: Any],
                                "text": ["type": "string", "description": "New text, for replace_text — or the new translation, for set_translation."] as [String: Any],
                                "pieces": ["type": "array", "items": ["type": "string"], "description": "The caption broken into lines, for split."] as [String: Any],
                                "start_ms": ["type": "integer", "description": "New start time in milliseconds, for retime. Omit to keep the current start."] as [String: Any],
                                "end_ms": ["type": "integer", "description": "New end time in milliseconds, for retime. Omit to keep the current end."] as [String: Any],
                                "language": ["type": "string", "description": "BCP-47 language of the translation to rewrite, for set_translation."] as [String: Any],
                                "reason": ["type": "string", "description": "Short explanation shown next to the change."] as [String: Any]
                            ],
                            "required": ["index", "kind"]
                        ] as [String: Any]
                    ] as [String: Any]
                ],
                "required": ["footage_id", "edits"]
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
        case "caption_create":
            return try await create(arguments: arguments, context: context)
        case "caption_transcribe":
            return try await transcribe(arguments: arguments, context: context)
        case "caption_versions":
            return try versions(arguments: arguments, context: context)
        case "caption_translate":
            return try await translate(arguments: arguments, context: context)
        case "caption_set_translations":
            return try setTranslations(arguments: arguments, context: context)
        case "caption_list_segments":
            return try listSegments(arguments: arguments, context: context)
        case "caption_update_segment":
            return try updateSegment(arguments: arguments, context: context)
        case "caption_set_speakers":
            return try setSpeakers(arguments: arguments, context: context)
        case "caption_export":
            return try await export(arguments: arguments, context: context)
        case "caption_search_segments":
            return try searchSegments(arguments: arguments, context: context)
        case "caption_propose_edits":
            return try proposeEdits(arguments: arguments, context: context)
        default:
            throw MCPToolError.invalidArguments("unrecognized: \(name)")
        }
    }

    // MARK: - Tools

    private static func create(
        arguments: [String: Any],
        context: ModelContext
    ) async throws -> [String: Any] {
        // Validate everything that can fail *before* inserting, so a rejected
        // call doesn't leave an orphan item behind.
        var provider: CaptionProvider?
        if let raw = arguments["provider"] as? String {
            guard let parsed = CaptionProvider(rawValue: raw) else {
                throw MCPToolError.invalidArguments(
                    "provider must be one of: "
                    + CaptionProvider.allCases.map(\.rawValue).joined(separator: ", ")
                )
            }
            provider = parsed
        }

        var narrativeSource: (narrative: NarrativeProject, audio: GeneratedNarrative)?
        if let narrativeID = arguments["narration_id"] as? String {
            let narrative = try MCPLibraryHandlers.fetchNarration(id: narrativeID, context: context)
            guard let latest = narrative.generatedFiles
                .sorted(by: { $0.createdAt > $1.createdAt }).first
            else {
                throw MCPToolError.invalidArguments(
                    "narration '\(narrative.name)' has no take yet; run narration_generate first"
                )
            }
            narrativeSource = (narrative, latest)
        }

        var importedPath: String?
        if narrativeSource == nil, let path = arguments["audio_path"] as? String {
            let url = URL(fileURLWithPath: path)
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw MCPToolError.invalidArguments("no file at \(path)")
            }
            do {
                importedPath = try ProjectStorage.forContainer(context.container).importAudio(from: url)
            } catch {
                throw MCPToolError.underlying(error)
            }
        }

        let project = CaptionProject(
            name: (arguments["name"] as? String) ?? "Untitled Captions"
        )
        project.languageHint = (arguments["language"] as? String) ?? ""
        if let maxSpeakers = intArg(arguments["max_speakers"]) {
            project.maxSpeakers = clampCaptionMaxSpeakers(maxSpeakers)
        }
        if let provider { project.provider = provider.rawValue }
        context.insert(project)

        // Attaching a narration is the timings-only path, so capture the
        // reference text now.
        if let source = narrativeSource {
            project.audioFilePath = source.audio.audioFilePath
            project.ownsAudioFile = false
            project.sourceKindEnum = .generatedNarrative
            project.sourceNarrativeID = source.audio.captionSourceID
            project.sourceNarrativeName = source.narrative.name
            project.diarizationEnabled = false
            project.speakers = CaptionReferenceBuilder.speakers(for: source.narrative)
            project.referenceUnits = CaptionReferenceBuilder.units(
                for: source.narrative, project: project
            )
        } else if let importedPath {
            project.audioFilePath = importedPath
            project.ownsAudioFile = true
            project.sourceKindEnum = .importedFile
        }

        if project.hasAudio,
           let ms = try? await AudioProbe.durationMs(of: project.audioURL) {
            project.audioDurationMs = ms
        }

        try context.save()
        return MCPToolRegistry.jsonResult(summary(project))
    }

    private static func transcribe(
        arguments: [String: Any],
        context: ModelContext
    ) async throws -> [String: Any] {
        let project = try captionProject(from: arguments, context: context)
        let config: AppConfig
        do {
            config = try AppConfig.loadFromKeychain()
        } catch {
            throw MCPToolError.underlying(error)
        }

        do {
            let count: Int
            if project.isNarrativeSourced {
                count = try await CaptionTranscriptionService.alignNarrative(
                    project: project, context: context, config: config
                )
            } else {
                count = try await CaptionTranscriptionService.transcribe(
                    project: project, context: context, config: config
                )
            }
            // Applied after the run: `writeSegments` owns building the version,
            // and it has no business knowing about MCP arguments.
            if let note = (arguments["note"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !note.isEmpty,
               let index = project.versions.firstIndex(where: { $0.id == project.activeVersionID }) {
                project.versions[index].note = note
                try context.save()
            }

            var payload = summary(project)
            payload["createdSegments"] = count
            return MCPToolRegistry.jsonResult(payload)
        } catch {
            throw MCPToolError.underlying(error)
        }
    }

    // MARK: - Versions

    private static func versions(
        arguments: [String: Any],
        context: ModelContext
    ) throws -> [String: Any] {
        let project = try captionProject(from: arguments, context: context)

        if let number = intArg(arguments["delete"]) {
            guard let target = project.versions.first(where: { $0.number == number }) else {
                throw MCPToolError.invalidArguments("no version numbered \(number)")
            }
            guard CaptionTranscriptionService.deleteVersion(
                target.id, from: project, context: context
            ) else {
                throw MCPToolError.invalidArguments(
                    "the last remaining version can't be deleted"
                )
            }
            try context.save()
        }

        if let number = intArg(arguments["activate"]) {
            guard let target = project.versions.first(where: { $0.number == number }) else {
                throw MCPToolError.invalidArguments("no version numbered \(number)")
            }
            CaptionTranscriptionService.activateVersion(target.id, in: project)
            try context.save()
        }

        return MCPToolRegistry.jsonResult([
            "captionId": project.projectUUID.uuidString,
            "activeVersion": project.activeVersion?.number ?? 0,
            "versions": project.orderedVersions.map { versionPayload($0, in: project) },
        ])
    }

    private static func versionPayload(
        _ version: CaptionTranscriptVersion,
        in project: CaptionProject
    ) -> [String: Any] {
        var payload: [String: Any] = [
            "number": version.number,
            "language": version.languageCode,
            "provider": version.provider,
            "segmentCount": version.segmentCount,
            "createdAt": ISO8601DateFormatter().string(from: version.createdAt),
            "isActive": version.id == project.activeVersionID,
        ]
        if !version.note.isEmpty { payload["note"] = version.note }
        if !version.warning.isEmpty { payload["warning"] = version.warning }
        if !version.translations.isEmpty {
            payload["translations"] = version.translations.map {
                var entry: [String: Any] = [
                    "language": $0.languageCode,
                    "translated": $0.translatedCount,
                    "total": $0.totalCount,
                    "engine": $0.engine,
                ]
                if !$0.model.isEmpty { entry["model"] = $0.model }
                return entry
            }
        }
        return payload
    }

    // MARK: - Translation

    private static func translate(
        arguments: [String: Any],
        context: ModelContext
    ) async throws -> [String: Any] {
        let project = try captionProject(from: arguments, context: context)
        guard let target = (arguments["target_language"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !target.isEmpty
        else {
            throw MCPToolError.invalidArguments("missing target_language")
        }
        guard project.activeSegmentCount > 0 else {
            throw MCPToolError.invalidArguments(
                "this captions item has no captions yet — run caption_transcribe first"
            )
        }

        let scope: CaptionTranslationService.Scope
        switch arguments["scope"] as? String {
        case nil, "missing_or_stale": scope = .missingOrStale
        case "all": scope = .all
        default:
            throw MCPToolError.invalidArguments("scope must be one of: missing_or_stale, all")
        }

        // Apple's engine is deliberately unreachable here — a `TranslationSession`
        // only exists inside a SwiftUI `.translationTask`, so headless callers
        // always go through the AI backend.
        let config = try? AppConfig.loadFromKeychain()
        let runner: AICaptionTranslationRunner
        do {
            runner = try CaptionTranslationService.makeAIRunner(
                project: project, targetLanguage: target, config: config
            )
        } catch {
            throw MCPToolError.underlying(error)
        }

        let outcome: CaptionTranslationService.Outcome
        do {
            outcome = try await CaptionTranslationService.translate(
                project: project, runner: runner, scope: scope, context: context
            )
        } catch {
            throw MCPToolError.underlying(error)
        }

        let counts = CaptionTranslationService.counts(for: target, in: project)
        return MCPToolRegistry.jsonResult([
            "captionId": project.projectUUID.uuidString,
            "language": target,
            "written": outcome.written,
            // Captions the engine couldn't manage. They keep no translation, so
            // calling again with the default scope retries exactly these.
            "failed": outcome.failed,
            "translated": counts.translated,
            "stale": counts.stale,
            "total": counts.total,
            "engine": runner.engine.modelLabel,
        ])
    }

    private static func listSegments(
        arguments: [String: Any],
        context: ModelContext
    ) throws -> [String: Any] {
        let project = try captionProject(from: arguments, context: context)
        let all = project.orderedSegments

        let offset = max(intArg(arguments["offset"]) ?? 0, 0)
        // Capped: an uncapped limit on an hour-long transcript would return
        // hundreds of KB in a single tool result.
        let limit = min(max(intArg(arguments["limit"]) ?? 50, 1), 200)
        let includeWords = (arguments["include_words"] as? Bool) ?? false
        // On by default: a translated project's captions are half the content,
        // and an agent asked to proofread them shouldn't need a second call.
        let includeTranslations = (arguments["include_translations"] as? Bool) ?? true
        let resolver = CaptionTermResolver(terms: project.usableTerms)

        let slice = offset < all.count
            ? Array(all[offset..<min(offset + limit, all.count)])
            : []

        let entries = slice.enumerated().map { position, segment -> [String: Any] in
            var entry: [String: Any] = [
                "index": offset + position,
                "startMs": segment.startMs,
                "endMs": segment.endMs,
                "text": segment.text,
                "speaker": project.speakerLabel(segment.speakerId),
                "wordCount": segment.words.count,
                "isEstimatedTiming": segment.isEstimatedTiming,
            ]
            if includeTranslations {
                attachTranslations(to: &entry, of: segment, resolver: resolver)
            }
            if includeWords {
                entry["words"] = segment.words.map {
                    [
                        "text": $0.text,
                        "offsetMs": $0.offsetMs,
                        "durationMs": $0.durationMs,
                        "isEstimated": $0.isEstimated,
                    ] as [String: Any]
                }
            }
            return entry
        }

        return MCPToolRegistry.jsonResult([
            "captionId": project.projectUUID.uuidString,
            "total": all.count,
            "offset": offset,
            "limit": limit,
            "hasMore": offset + slice.count < all.count,
            "segments": entries,
        ])
    }

    private static func updateSegment(
        arguments: [String: Any],
        context: ModelContext
    ) throws -> [String: Any] {
        let project = try captionProject(from: arguments, context: context)
        guard let index = intArg(arguments["index"]) else {
            throw MCPToolError.invalidArguments("missing index")
        }
        let ordered = project.orderedSegments
        guard ordered.indices.contains(index) else {
            throw MCPToolError.invalidArguments(
                "index \(index) is out of range (0..<\(ordered.count))"
            )
        }
        let segment = ordered[index]

        // Retime before re-tokenizing so word rescaling happens against the
        // final span rather than the old one.
        let newStart = intArg(arguments["start_ms"]) ?? segment.startMs
        let newEnd = intArg(arguments["end_ms"]) ?? segment.endMs
        if newStart != segment.startMs || newEnd != segment.endMs {
            guard newEnd > newStart, newStart >= 0 else {
                throw MCPToolError.invalidArguments("end_ms must be greater than start_ms")
            }
            if project.audioDurationMs > 0, newEnd > project.audioDurationMs {
                throw MCPToolError.invalidArguments(
                    "end_ms \(newEnd) exceeds the audio duration (\(project.audioDurationMs) ms)"
                )
            }
            segment.retime(toStartMs: newStart, endMs: newEnd)
        }

        if let text = arguments["text"] as? String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                throw MCPToolError.invalidArguments("text must not be empty")
            }
            let previousWords = segment.words
            segment.text = trimmed
            if !previousWords.isEmpty {
                segment.retokenizeWords(preservingTimingsFrom: previousWords)
            }
        }

        if let speaker = arguments["speaker"] as? String {
            guard let resolved = resolveSpeaker(speaker, in: project) else {
                throw MCPToolError.invalidArguments(
                    "no speaker matching '\(speaker)'. Known speakers: "
                    + project.speakers.map(\.label).joined(separator: ", ")
                )
            }
            segment.speakerId = resolved
        }

        // After the text edit above, deliberately: `setTranslation` fingerprints
        // the *current* text, so writing both in one call leaves the translation
        // current rather than instantly stale.
        var didWriteTranslation = false
        if let translation = arguments["translation"] as? String {
            guard let language = (arguments["translation_language"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines), !language.isEmpty else {
                throw MCPToolError.invalidArguments(
                    "translation needs translation_language, e.g. 'zh-Hans'"
                )
            }
            // Hand-written as far as the app is concerned: a caller that names a
            // single caption's wording means it, and a later bulk pass must not
            // overwrite it.
            segment.setTranslation(
                translation,
                language: language,
                engine: CaptionTranslationEngineKind.aiBackend.rawValue,
                isUserEdited: true
            )
            didWriteTranslation = true
        }

        segment.isUserEdited = true
        // An explicit start/end is a real time, so the run may no longer be
        // "estimated" — same rule the retimer follows.
        project.refreshEstimatedTimingState()
        // The per-language counts on the version are denormalized, so a caption
        // gaining or losing a translation has to re-derive them.
        if didWriteTranslation { project.refreshTranslationSummary() }
        project.updatedAt = Date()
        try context.save()

        var payload: [String: Any] = [
            "index": index,
            "startMs": segment.startMs,
            "endMs": segment.endMs,
            "text": segment.text,
            "speaker": project.speakerLabel(segment.speakerId),
            "wordCount": segment.words.count,
        ]
        attachTranslations(
            to: &payload,
            of: segment,
            resolver: CaptionTermResolver(terms: project.usableTerms)
        )
        return MCPToolRegistry.jsonResult(payload)
    }

    private static func setSpeakers(
        arguments: [String: Any],
        context: ModelContext
    ) throws -> [String: Any] {
        let project = try captionProject(from: arguments, context: context)

        if let rename = arguments["rename"] as? [String: Any] {
            guard let from = rename["from"] as? String, let to = rename["to"] as? String else {
                throw MCPToolError.invalidArguments("rename requires 'from' and 'to'")
            }
            let trimmed = to.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                throw MCPToolError.invalidArguments("rename 'to' must not be empty")
            }
            guard let id = resolveSpeaker(from, in: project),
                  let position = project.speakers.firstIndex(where: { $0.id == id })
            else {
                throw MCPToolError.invalidArguments("no speaker matching '\(from)'")
            }
            var speakers = project.speakers
            speakers[position].label = trimmed
            project.speakers = speakers
        } else if let labels = arguments["labels"] as? [String] {
            let cleaned = labels
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            guard !cleaned.isEmpty else {
                throw MCPToolError.invalidArguments("labels must contain at least one name")
            }
            // Reuse existing ids positionally so captions keep their assignment.
            let existing = project.speakers
            project.speakers = cleaned.enumerated().map { index, label in
                if index < existing.count {
                    var copy = existing[index]
                    copy.label = label
                    return copy
                }
                return CaptionSpeaker(label: label, colorIndex: index)
            }
        } else {
            throw MCPToolError.invalidArguments("pass either 'rename' or 'labels'")
        }

        project.updatedAt = Date()
        try context.save()
        return MCPToolRegistry.jsonResult([
            "captionId": project.projectUUID.uuidString,
            "speakers": project.speakers.map {
                ["id": $0.id.uuidString, "label": $0.label] as [String: Any]
            },
        ])
    }

    private static func export(
        arguments: [String: Any],
        context: ModelContext
    ) async throws -> [String: Any] {
        let project = try captionProject(from: arguments, context: context)
        guard project.activeSegmentCount > 0 else {
            throw MCPToolError.invalidArguments(
                "this captions item has no captions yet — run caption_transcribe first"
            )
        }

        var options = CaptionExportOptions()
        if let raw = arguments["format"] as? String {
            guard let format = CaptionExportFormat(rawValue: raw) else {
                throw MCPToolError.invalidArguments("format must be one of: vtt, srt, text, json")
            }
            options.format = format
        }
        if let raw = arguments["granularity"] as? String {
            switch raw {
            case "sentence": options.granularity = .sentence
            case "word": options.granularity = .word
            case "word_karaoke": options.granularity = .wordKaraoke
            default:
                throw MCPToolError.invalidArguments(
                    "granularity must be one of: sentence, word, word_karaoke"
                )
            }
        }
        if let raw = arguments["speaker_style"] as? String {
            switch raw {
            case "none": options.speakerStyle = .none
            case "prefix": options.speakerStyle = .prefix
            case "vtt_voice_tag": options.speakerStyle = .vttVoiceTag
            default:
                throw MCPToolError.invalidArguments(
                    "speaker_style must be one of: none, prefix, vtt_voice_tag"
                )
            }
        }

        if let raw = arguments["mode"] as? String {
            switch raw {
            case "original": options.translationMode = .originalOnly
            case "bilingual": options.translationMode = .bilingual
            case "translation_only": options.translationMode = .translationOnly
            default:
                throw MCPToolError.invalidArguments(
                    "mode must be one of: original, bilingual, translation_only"
                )
            }
        } else {
            // Naming a translation but no mode obviously means "include it".
            options.translationMode = .bilingual
        }
        if let raw = arguments["translation"] as? String, !raw.isEmpty {
            options.translationLanguage = raw
        }

        let snapshot = project.snapshot()

        // Multi-file form: `destination` is a directory and each language gets
        // its own {project}_{language}.{ext}.
        if let raw = arguments["languages"] as? [Any] {
            let languages = raw.compactMap { $0 as? String }
            guard !languages.isEmpty else {
                throw MCPToolError.invalidArguments("languages must not be empty")
            }
            return try await exportEachLanguage(
                project: project,
                snapshot: snapshot,
                languages: languages,
                options: options,
                directory: (arguments["destination"] as? String).map { URL(fileURLWithPath: $0) }
            )
        }

        let data: Data
        do {
            data = try await CaptionExporter.render(snapshot, options: options)
        } catch {
            throw MCPToolError.underlying(error)
        }

        let destination: URL
        if let path = arguments["destination"] as? String {
            destination = URL(fileURLWithPath: path)
        } else {
            destination = ProjectStorage.for(model: project).mediaDir(.captions).appendingPathComponent(
                CaptionExporter.defaultFilename(
                    projectName: project.name,
                    options: options,
                    languageCode: CaptionExporter.filenameLanguageCode(options: options)
                )
            )
        }
        do {
            try FileManager.default.createDirectory(
                at: destination.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try data.write(to: destination)
        } catch {
            throw MCPToolError.underlying(error)
        }

        let cues = CaptionExporter.cues(from: snapshot, options: options)
        // Path, not body: an hour of captions is far too large to inline.
        var payload: [String: Any] = [
            "path": destination.path,
            "format": options.format.rawValue,
            "granularity": options.effectiveGranularity.rawValue,
            "bytes": data.count,
            "cues": cues.count,
        ]
        if !options.translationLanguage.isEmpty {
            payload["translation"] = options.translationLanguage
            payload["mode"] = options.effectiveTranslationMode.rawValue
        }
        return MCPToolRegistry.jsonResult(payload)
    }

    /// One file per requested language. An empty string means the original,
    /// which is named with the transcript's own language so a folder of exports
    /// says what each file is.
    private static func exportEachLanguage(
        project: CaptionProject,
        snapshot: CaptionTranscriptSnapshot,
        languages: [String],
        options: CaptionExportOptions,
        directory: URL?
    ) async throws -> [String: Any] {
        let root = directory ?? ProjectStorage.for(model: project).mediaDir(.captions)
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        } catch {
            throw MCPToolError.underlying(error)
        }

        var files: [[String: Any]] = []
        for language in languages {
            var languageOptions = options
            languageOptions.translationLanguage = language
            languageOptions.translationMode = language.isEmpty
                ? .originalOnly
                : (options.translationMode == .originalOnly ? .bilingual : options.translationMode)

            let data: Data
            do {
                data = try await CaptionExporter.render(snapshot, options: languageOptions)
            } catch {
                throw MCPToolError.underlying(error)
            }

            let url = root.appendingPathComponent(
                CaptionExporter.defaultFilename(
                    projectName: project.name,
                    options: languageOptions,
                    languageCode: language.isEmpty ? snapshot.sourceLanguage : language
                )
            )
            do {
                try data.write(to: url)
            } catch {
                throw MCPToolError.underlying(error)
            }

            files.append([
                "language": language.isEmpty ? snapshot.sourceLanguage : language,
                "path": url.path,
                "bytes": data.count,
                "cues": CaptionExporter.cues(from: snapshot, options: languageOptions).count,
            ])
        }

        return MCPToolRegistry.jsonResult([
            "directory": root.path,
            "format": options.format.rawValue,
            "files": files,
        ])
    }

    // MARK: - Search

    /// Keyword search over the transcript.
    ///
    /// Exists so an agent with a small context window doesn't have to page
    /// through a 900-caption transcript to find the three lines it cares about.
    /// Matching goes through `CaptionTermMatching.tokens`, the same normalized
    /// form the aligner uses, so punctuation and case never cost a hit.
    private static func searchSegments(
        arguments: [String: Any],
        context: ModelContext
    ) throws -> [String: Any] {
        let project = try captionProject(from: arguments, context: context)
        guard let query = arguments["query"] as? String,
              !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw MCPToolError.invalidArguments("missing query")
        }

        let limit = min(max(intArg(arguments["limit"]) ?? 20, 1), 100)
        let padding = min(max(intArg(arguments["context"]) ?? 0, 0), 3)
        let needles = Set(CaptionTermMatching.tokens(query))
        guard !needles.isEmpty else {
            throw MCPToolError.invalidArguments("query has no searchable words")
        }

        let ordered = project.orderedSegments
        var matched: [Int] = []
        for (index, segment) in ordered.enumerated() {
            let tokens = Set(CaptionTermMatching.tokens(segment.text))
            if !tokens.isDisjoint(with: needles) { matched.append(index) }
        }

        // Neighbours are unioned in *after* the cap so a large context window
        // can't crowd out matches.
        let capped = Array(matched.prefix(limit))
        var wanted = Set(capped)
        if padding > 0 {
            for index in capped {
                for offset in 1...padding {
                    if index - offset >= 0 { wanted.insert(index - offset) }
                    if index + offset < ordered.count { wanted.insert(index + offset) }
                }
            }
        }

        let includeTranslations = (arguments["include_translations"] as? Bool) ?? true
        let resolver = CaptionTermResolver(terms: project.usableTerms)
        let entries = wanted.sorted().map { index -> [String: Any] in
            let segment = ordered[index]
            var entry: [String: Any] = [
                "index": index,
                "startMs": segment.startMs,
                "endMs": segment.endMs,
                "text": segment.text,
                "speaker": project.speakerLabel(segment.speakerId),
                "isMatch": capped.contains(index),
            ]
            if includeTranslations {
                attachTranslations(to: &entry, of: segment, resolver: resolver)
            }
            return entry
        }

        return MCPToolRegistry.jsonResult([
            "captionId": project.projectUUID.uuidString,
            "total": matched.count,
            "returned": entries.count,
            "truncated": matched.count > capped.count,
            "segments": entries,
        ])
    }

    // MARK: - Proposals

    /// Queues changes for the user to approve, instead of applying them.
    ///
    /// This is the only caption-mutating surface offered to a command-line
    /// agent. `caption_update_segment` writes immediately, which is right for a
    /// scripted workflow but wrong for a conversational one — an agent acting on
    /// "fix the spelling" should not be able to rewrite a transcript unattended.
    /// The proposal lands in the caption assistant, where each change is
    /// approved individually.
    private static func proposeEdits(
        arguments: [String: Any],
        context: ModelContext
    ) throws -> [String: Any] {
        let project = try captionProject(from: arguments, context: context)
        guard let raw = arguments["edits"] as? [[String: Any]], !raw.isEmpty else {
            throw MCPToolError.invalidArguments("edits must be a non-empty array")
        }

        let transcript = project.snapshot()
        let ordered = transcript.segments

        var operations: [CaptionEditOperation] = []
        var reasons: [UUID: String] = [:]
        var rejected: [[String: Any]] = []

        func reject(_ index: Any?, _ why: String) {
            rejected.append(["index": index ?? NSNull(), "reason": why])
        }

        for edit in raw {
            guard let index = intArg(edit["index"]) else {
                reject(edit["index"], "missing index")
                continue
            }
            guard ordered.indices.contains(index) else {
                reject(index, "index is out of range (0..<\(ordered.count))")
                continue
            }
            guard let kind = edit["kind"] as? String else {
                reject(index, "missing kind")
                continue
            }
            let segment = ordered[index]

            switch kind {
            case "replace_text":
                guard let text = (edit["text"] as? String)?
                    .trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
                    reject(index, "replace_text needs a non-empty text")
                    continue
                }
                operations.append(.replaceText(segment: segment.id, newText: text))

            case "split":
                let pieces = ((edit["pieces"] as? [Any])?.compactMap { $0 as? String } ?? [])
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                guard pieces.count >= 2 else {
                    reject(index, "split needs at least two pieces")
                    continue
                }
                operations.append(.split(segment: segment.id, pieces: pieces))

            case "merge_with_next":
                guard index + 1 < ordered.count else {
                    reject(index, "this is the last caption, so there is nothing to merge into it")
                    continue
                }
                operations.append(.merge(segment: segment.id, withNext: ordered[index + 1].id))

            case "delete":
                operations.append(.delete(segment: segment.id))

            case "retime":
                // Either bound alone is a valid nudge — "start it 200 ms
                // earlier" shouldn't require restating the end.
                let start = intArg(edit["start_ms"]) ?? segment.startMs
                let end = intArg(edit["end_ms"]) ?? segment.endMs
                guard intArg(edit["start_ms"]) != nil || intArg(edit["end_ms"]) != nil else {
                    reject(index, "retime needs start_ms, end_ms, or both")
                    continue
                }
                guard end > start, start >= 0 else {
                    reject(index, "end_ms must be greater than start_ms, and start_ms can't be negative")
                    continue
                }
                operations.append(.retime(segment: segment.id, startMs: start, endMs: end))

            case "set_translation":
                guard let language = (edit["language"] as? String)?
                    .trimmingCharacters(in: .whitespacesAndNewlines), !language.isEmpty else {
                    reject(index, "set_translation needs a language")
                    continue
                }
                // Unlike replace_text, an empty string is meaningful here: it
                // clears the translation so the next pass regenerates it.
                guard let text = edit["text"] as? String else {
                    reject(index, "set_translation needs a text (use \"\" to clear the translation)")
                    continue
                }
                operations.append(
                    .setTranslation(segment: segment.id, language: language, text: text)
                )

            default:
                reject(
                    index,
                    "kind must be one of: replace_text, split, merge_with_next, delete, retime, set_translation"
                )
                continue
            }

            if let reason = edit["reason"] as? String, !reason.isEmpty {
                reasons[segment.id] = reason
            }
        }

        guard !operations.isEmpty else {
            return MCPToolRegistry.jsonResult([
                "captionId": project.projectUUID.uuidString,
                "accepted": 0,
                "rejected": rejected,
                "message": "No edits could be applied to this transcript.",
            ])
        }

        let summaryText = (arguments["summary"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        // A batch task running against this project judges its own proposals —
        // a split run may not change words. Otherwise this is a conversational
        // edit: the user asked for it in their own words, so validation checks
        // applicability only.
        let batchPolicy = CaptionProposalInbox.policy(for: project.projectUUID)
        let proposal = CaptionProposalBuilder.build(
            operations: operations,
            transcript: transcript,
            terms: project.usableTerms,
            policy: batchPolicy ?? .free,
            maxRunes: CaptionSettings.shared.maxCueRunes,
            summary: summaryText.isEmpty
                ? "\(operations.count) change\(operations.count == 1 ? "" : "s") to review"
                : summaryText,
            engine: CaptionProposalInbox.engineLabel(for: project.projectUUID),
            reasons: reasons
        )

        // Claimed by a batch task: this call *is* that task's result, so hand it
        // over rather than posting it to the assistant window, where nothing is
        // waiting for it.
        if CaptionProposalInbox.deliver(proposal, for: project.projectUUID) {
            return MCPToolRegistry.jsonResult([
                "captionId": project.projectUUID.uuidString,
                "accepted": proposal.items.count,
                "rejected": rejected,
                "message": "Queued for the user to review.",
            ])
        }

        // Park the proposal against the project. Keyed by project rather than
        // by thread because this handler is reached two ways — the in-process
        // runtime and a CLI agent over HTTP — and the project id is the only
        // thing both paths know. `AgentController` turns it into a reviewable
        // row in whichever thread made the call, and the agent window opens the
        // review sheet from it.
        AgentController.shared.setPendingProposal(
            proposal,
            forProjectUUID: project.projectUUID
        )

        return MCPToolRegistry.jsonResult([
            "captionId": project.projectUUID.uuidString,
            "accepted": proposal.items.count,
            "flagged": proposal.items.count - proposal.okCount,
            "rejected": rejected,
            "message": "Sent to the user for review. Nothing has been changed yet.",
            "items": proposal.items.map { item -> [String: Any] in
                [
                    "index": item.displayIndex - 1,
                    "before": item.before,
                    "after": item.after,
                    "ok": item.verdict.isOK,
                    "note": item.verdict.message,
                ]
            },
        ])
    }

    // MARK: - Helpers

    /// Compact item state. Never includes the caption list — use
    /// `caption_list_segments` for that.
    static func summary(_ project: CaptionProject) -> [String: Any] {
        var out: [String: Any] = [
            "id": project.projectUUID.uuidString,
            "kind": FootageKind.caption.rawValue,
            "name": project.name,
            "folderId": project.groupID.map { $0.uuidString as Any } ?? NSNull(),
            // What sequence_add_clip takes, once there is something to show.
            "sourceId": project.activeSegmentCount > 0
                ? DocumentMediaResolver.sourceID(.caption, project.projectUUID) as Any
                : NSNull(),
            "source": project.sourceKindEnum.rawValue,
            "hasAudio": project.hasAudio,
            "audioDurationMs": project.audioDurationMs,
            "segmentCount": project.activeSegmentCount,
            "provider": project.provider.isEmpty ? "default" : project.provider,
            // The recognizer hint, which may be empty on an auto-detect project.
            // `version.language` below is what the captions actually are.
            "language": project.languageHint,
            "versionCount": project.versions.count,
            "diarizationEnabled": project.diarizationEnabled,
            "maxSpeakers": project.maxSpeakers,
            "speakers": project.speakers.map {
                ["id": $0.id.uuidString, "label": $0.label] as [String: Any]
            },
            "createdAt": isoDate(project.createdAt),
            "updatedAt": isoDate(project.updatedAt),
        ]
        if let version = project.activeVersion {
            out["version"] = versionPayload(version, in: project)
            out["sourceLanguage"] = project.sourceLanguageCode
        }
        if project.isNarrativeSourced {
            out["narrativeName"] = project.sourceNarrativeName
            out["referenceParagraphs"] = project.referenceUnits.count
            out["alignmentQuality"] = project.activeAlignmentQuality.rawValue
            out["alignmentMatchRatio"] = project.activeAlignmentMatchRatio
        }
        // The glossary is small and changes what a correction should look like,
        // so it rides along rather than needing a second call.
        if !project.usableTerms.isEmpty {
            out["terms"] = project.usableTerms.map { term -> [String: Any] in
                var entry: [String: Any] = [
                    "text": term.text,
                    // Spelled out rather than left implicit: this is the string
                    // a translation is expected to contain, and an agent writing
                    // one should not have to infer the syntax.
                    "placeholder": CaptionTermPlaceholder.wrap(term.text),
                ]
                if !term.note.isEmpty { entry["note"] = term.note }
                if !term.variants.isEmpty { entry["variants"] = term.variants }
                if !term.translations.isEmpty { entry["translations"] = term.translations }
                return entry
            }
        }
        // The active take's caveat, not the last run's — the two differ the
        // moment the user switches versions.
        if !project.activeWarning.isEmpty { out["warning"] = project.activeWarning }
        if !project.lastProviderName.isEmpty { out["lastProvider"] = project.lastProviderName }
        if let date = project.lastTranscribedAt { out["lastTranscribedAt"] = isoDate(date) }
        return out
    }

    /// Attaches a caption's translations to a payload entry.
    ///
    /// `translations` is rendered — an agent proofreading a language has to see
    /// what the viewer sees, and must not "correct" a `{{term}}` it can't
    /// interpret. `translationsRaw` appears only when the two differ, so an
    /// agent that deliberately works with placeholders still has the stored
    /// form, and a project with no glossary pays nothing for the feature.
    private static func attachTranslations(
        to entry: inout [String: Any],
        of segment: CaptionSegment,
        resolver: CaptionTermResolver
    ) {
        guard !segment.translations.isEmpty else { return }
        let rendered = segment.translationMap(resolvedBy: resolver)
        entry["translations"] = rendered
        let raw = segment.translationMap
        if raw != rendered { entry["translationsRaw"] = raw }
    }

    private static func setTranslations(
        arguments: [String: Any],
        context: ModelContext
    ) throws -> [String: Any] {
        let project = try captionProject(from: arguments, context: context)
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
        guard let entries = arguments["translations"] as? [[String: Any]] else {
            throw MCPToolError.invalidArguments("missing translations array")
        }
        let segments = project.orderedSegments
        let engine = (arguments["engine"] as? String) ?? "Agent"
        let model = (arguments["model"] as? String) ?? ""
        var written = 0
        var skipped: [Int] = []
        for entry in entries {
            guard let idx = intArg(entry["index"]), segments.indices.contains(idx),
                  let text = entry["text"] as? String else {
                if let idx = intArg(entry["index"]) { skipped.append(idx) }
                continue
            }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                segments[idx].removeTranslation(code)
            } else {
                segments[idx].setTranslation(trimmed, language: code, engine: engine, model: model, isUserEdited: false)
                written += 1
            }
        }
        project.recordTranslationRun(language: code, engine: engine, model: model)
        project.refreshTranslationSummary()
        if arguments["activate"] as? Bool == true || project.displayedTranslationLanguage.isEmpty {
            project.displayedTranslationLanguage = code
        }
        project.updatedAt = Date()
        try context.save()
        let counts = CaptionTranslationService.counts(for: code, in: project)
        return MCPToolRegistry.jsonResult([
            "ok": true,
            "footage_id": project.projectUUID.uuidString,
            "language": code,
            "written": written,
            "skipped": skipped,
            "translated": counts.translated,
            "total": counts.total
        ] as [String: Any])
    }

    static func fetchCaption(id: String, context: ModelContext) throws -> CaptionProject {
        guard let uuid = UUID(uuidString: id) else {
            throw MCPToolError.invalidArguments("footage_id is not a valid id: \(id)")
        }
        let descriptor = FetchDescriptor<CaptionProject>(
            predicate: #Predicate { $0.projectUUID == uuid }
        )
        guard let project = try context.fetch(descriptor).first else {
            throw MCPToolError.notFound(id)
        }
        return project
    }

    private static func captionProject(
        from arguments: [String: Any],
        context: ModelContext
    ) throws -> CaptionProject {
        guard let id = arguments["footage_id"] as? String else {
            throw MCPToolError.invalidArguments("missing footage_id")
        }
        let project = try fetchCaption(id: id, context: context)
        // An item last written before versioning has no version record. Every
        // entry point backfills lazily so an agent never sees the legacy shape.
        project.ensureVersioned()
        return project
    }

    /// Accepts either a speaker id or a label, since an agent is far more likely
    /// to have the label to hand.
    private static func resolveSpeaker(_ raw: String, in project: CaptionProject) -> UUID? {
        if let uuid = UUID(uuidString: raw), project.speakers.contains(where: { $0.id == uuid }) {
            return uuid
        }
        return project.speakers.first {
            $0.label.compare(raw, options: .caseInsensitive) == .orderedSame
        }?.id
    }

    private static func intArg(_ value: Any?) -> Int? {
        if let n = value as? Int { return n }
        if let n = value as? Double { return Int(n) }
        return nil
    }

    private static func isoDate(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }
}
