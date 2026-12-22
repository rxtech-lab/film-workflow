import Foundation
import SwiftData

/// Progress reported while generating narration audio. Azure synthesis is split into batches
/// (see `AzureTTSClient`), so the UI can show how many chunks have been synthesized and when the
/// chunks are being stitched into the final file.
enum NarrativeGenerationProgress: Sendable {
    /// `completed` chunks have finished synthesizing; `inFlight` are currently being generated in
    /// parallel (up to the concurrency cap). `total` is the chunk count for the whole transcript.
    case synthesizing(completed: Int, total: Int, inFlight: Int)
    case stitching
    /// Captions are being generated for the audio that was just synthesized.
    case captioning(CaptionProgress)
}

/// Shared narrative generation flow used by `NarrativeTabView` and the MCP server.
@MainActor
enum NarrativeGenerationService {
    /// Runs TTS, persists the audio, and inserts a `GeneratedNarrative` into the supplied
    /// model context. Returns the inserted record (already linked to the project).
    ///
    /// `onProgress`, when supplied, is called on the main actor as synthesis advances — currently
    /// only the Azure provider reports progress (it batches long text); Gemini runs in one shot.
    @discardableResult
    static func generate(
        project: NarrativeProject,
        language: String? = nil,
        context: ModelContext,
        config: AppConfig,
        onProgress: (@MainActor (NarrativeGenerationProgress) -> Void)? = nil
    ) async throws -> GeneratedNarrative {
        #if !FILM_CORE
        if let remote = RemoteGeneration(context) {
            let generated = try await remote.take("generate.narration", id: project.id,
                language: language ?? project.activeLanguage, type: GeneratedNarrative.self, key: \.id) { fraction in
                    onProgress?(.synthesizing(completed: Int(fraction * 100), total: 100, inFlight: fraction < 1 ? 1 : 0))
                }
            if generated.languageCode.isEmpty {
                await generateCaptionsIfEnabled(for: generated, project: project, context: context,
                                               config: config, onProgress: onProgress)
            }
            return generated
        }
        #endif
        let targetLanguage = language ?? project.activeLanguage
        let speakers = project.effectiveSpeakers(for: targetLanguage)
        let paragraphs = project.effectiveParagraphs(for: targetLanguage)
        let scene = project.effectiveSceneDescription(for: targetLanguage)
        let notes = project.effectiveNotes(for: targetLanguage)
        let narrativeContext = project.effectiveContext(for: targetLanguage)
        let summary = speakerSummary(for: project, speakers: speakers)

        switch project.providerEnum {
        case .gemini:
            let transcript = NarrativePromptBuilder.build(
                speakers: speakers,
                paragraphs: paragraphs,
                scene: scene,
                notes: notes,
                context: narrativeContext
            )
            try AIRoute.requireSubscription()
            let response = try await BackendSpeechClient.generateGemini(
                transcript: transcript,
                speakers: speakers
            )
            // Write the (potentially large) audio off the main actor so the UI doesn't freeze.
            let audioData = response.audioData
            let storage = ProjectStorage.forContainer(context.container)
            let relativePath = try await Task.detached {
                try storage.saveAudio(audioData, extension: "wav", kind: .narration)
            }.value
            let generated = GeneratedNarrative(
                audioFilePath: relativePath,
                transcriptText: transcript,
                project: project,
                providerName: project.providerEnum.displayName,
                speakerSummary: summary,
                languageCode: targetLanguage
            )
            generated.durationSeconds = await AudioProbe.durationSeconds(of: storage.absoluteURL(for: relativePath))
            if let id = FlowcyRequest.takeID { generated.id = id }
            context.insert(generated)
            project.updatedAt = Date()
            #if !FILM_CORE
            if targetLanguage.isEmpty {
                await generateCaptionsIfEnabled(
                    for: generated, project: project, context: context,
                    config: config, onProgress: onProgress
                )
            }
            #endif
            return generated

        case .azure:
            #if !FILM_CORE
            try await validateAzureVoices(speakers: speakers)
            #endif
            try AIRoute.requireSubscription()
            let response = try await BackendSpeechClient.generateAzure(
                speakers: speakers,
                paragraphs: paragraphs,
                format: project.azureOutputFormatEnum,
                onProgress: onProgress
            )
            // Write the (potentially large) audio off the main actor so the UI doesn't freeze.
            let audioData = response.audioData
            let fileExtension = response.fileExtension
            let storage = ProjectStorage.forContainer(context.container)
            let relativePath = try await Task.detached {
                try storage.saveAudio(audioData, extension: fileExtension, kind: .narration)
            }.value
            let generated = GeneratedNarrative(
                audioFilePath: relativePath,
                transcriptText: response.ssml,
                project: project,
                providerName: project.providerEnum.displayName,
                speakerSummary: summary,
                languageCode: targetLanguage
            )
            generated.durationSeconds = await AudioProbe.durationSeconds(of: storage.absoluteURL(for: relativePath))
            if let id = FlowcyRequest.takeID { generated.id = id }
            context.insert(generated)
            project.updatedAt = Date()
            #if !FILM_CORE
            if targetLanguage.isEmpty {
                await generateCaptionsIfEnabled(
                    for: generated, project: project, context: context,
                    config: config, onProgress: onProgress
                )
            }
            #endif
            return generated
        }
    }

    #if !FILM_CORE
    /// Creates a linked caption project when the narrative has captions enabled.
    ///
    /// Deliberately non-throwing: a caption failure must never lose the audio the
    /// user just paid to synthesize. The reason is recorded on the
    /// `GeneratedNarrative` so the UI can surface it without an alert.
    private static func generateCaptionsIfEnabled(
        for generated: GeneratedNarrative,
        project: NarrativeProject,
        context: ModelContext,
        config: AppConfig,
        onProgress: (@MainActor (NarrativeGenerationProgress) -> Void)?
    ) async {
        guard project.captionsEnabled else { return }
        do {
            let caption = try await CaptionTranscriptionService.captionProject(
                for: generated,
                narrative: project,
                context: context,
                config: config,
                onProgress: { captionProgress in
                    onProgress?(.captioning(captionProgress))
                }
            )
            generated.captionProjectID = caption.projectUUID
            generated.captionWarning = caption.warning
        } catch {
            generated.captionWarning = error.localizedDescription
            print("[NarrativeGenerationService] caption generation failed: \(error)")
        }
    }

    /// Guards against the most common Azure TTS failure: a `<voice name>` that does not
    /// exist in the account's region. The real-time `/cognitiveservices/v1` endpoint
    /// rejects an unknown voice with an **empty-body HTTP 400** (no detail at all), so we
    /// check the speakers' voices against the live voice list first and fail with a
    /// message that names the offending voice and suggests close matches.
    ///
    /// Only enforced when the voice list is actually available — if it can't be loaded
    /// (offline, missing credentials) we fall through and let Azure do the validating.
    private static func validateAzureVoices(speakers: [NarrativeSpeaker]) async throws {
        let store = AzureVoiceStore.shared
        await store.fetchIfNeeded()
        guard !store.voices.isEmpty else { return }

        // The SSML builder sends `speaker.voice` as the `<voice name>`, so validate that.
        let used = Set(speakers.map { $0.voice }.filter { !$0.isEmpty })
        let missing = used.filter { store.voice(forShortName: $0) == nil }.sorted()
        guard !missing.isEmpty else { return }

        let allNames = store.voices.map { $0.shortName }
        let details = missing.map { name -> String in
            let suggestions = suggestVoices(for: name, from: allNames)
            return suggestions.isEmpty
                ? "• \(name) — not available in this region"
                : "• \(name) — not found; did you mean \(suggestions.joined(separator: ", "))?"
        }
        throw AzureTTSError.detailedHTTPError(
            "These speaker voices aren't available in your Azure region, so synthesis would "
            + "fail with an empty HTTP 400:\n"
            + details.joined(separator: "\n")
            + "\nOpen the speaker's settings and pick a voice from the list."
        )
    }

    /// Suggest real voices that look like the (invalid) `name` — same given-name, e.g.
    /// "zh-CN-Xiaochen:DragonHDFlashLatestNeural" → "zh-CN-Xiaochen:DragonHDLatestNeural".
    private static func suggestVoices(for name: String, from all: [String], limit: Int = 4) -> [String] {
        let segments = name.split(separator: "-")
        let localePrefix = segments.count >= 2 ? "\(segments[0])-\(segments[1])-".lowercased() : ""
        var base = name.lowercased()
        if !localePrefix.isEmpty, base.hasPrefix(localePrefix) {
            base = String(base.dropFirst(localePrefix.count))
        }
        if let colon = base.firstIndex(of: ":") { base = String(base[..<colon]) }
        base = base.replacingOccurrences(of: "neural", with: "")
        guard base.count >= 2 else { return [] }

        let matches = all.filter { $0.lowercased().contains(base) && $0.lowercased() != name.lowercased() }
        return Array(matches.prefix(limit))
    }

    #endif

    static func speakerSummary(for project: NarrativeProject, speakers: [NarrativeSpeaker]? = nil) -> String {
        (speakers ?? project.speakers)
            .map { speaker -> String in
                let voiceName: String
                switch project.providerEnum {
                case .azure: voiceName = speaker.azureVoice
                case .gemini: voiceName = speaker.geminiVoice.isEmpty ? speaker.voice : speaker.geminiVoice
                }
                return voiceName.isEmpty ? speaker.displayName : "\(speaker.displayName) \(voiceName)"
            }
            .filter { !$0.isEmpty }
            .joined(separator: ", ")
    }
}
