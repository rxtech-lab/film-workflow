import FilmCoreProtocol
import Foundation
import SwiftData

nonisolated enum CaptionTranslationAvailability {
    static func displayName(_ code: String) -> String {
        Locale.current.localizedString(forIdentifier: code) ?? code
    }
}

@MainActor
enum FlowcyCaptions {
    static func perform(_ method: String, params: GenerationService.Params, id: UUID, context: ModelContext,
                        config: CoreModelPreferences, progress: @escaping @MainActor @Sendable (Double) -> Void)
        async throws -> JSONValue {
        guard let project = try context.fetch(FetchDescriptor<CaptionProject>()).first(where: { $0.projectUUID == id })
        else { throw RPCError.invalidParams("Unknown caption footageID") }
        let language = try CaptionLanguage.normalized(params["language"]?.string ?? "")
        if method == "caption.translate" {
            guard !language.isEmpty else { throw RPCError.invalidParams("Missing translation language") }
            var model = params["model"]?.string ?? config.values["translation"] ?? ""
            if model.isEmpty {
                let choices = try await BackendModelCatalog.shared.models(capability: .chat)
                model = (choices.first(where: \.isPreferred) ?? choices.first)?.id ?? ""
            }
            guard !model.isEmpty else { throw RPCError.invalidParams("Select a translation model") }
            return try await translate(project, language, model, params, context, progress)
        }

        func resolve(_ requested: String) throws -> CaptionProvider {
            guard let chosen = CaptionProvider.allCases.first(where: {
                $0.rawValue.lowercased() == requested.lowercased() || $0.flowcyProvider == requested.lowercased()
            }) else { throw RPCError.invalidParams("Unknown transcription provider") }
            return chosen
        }
        let primary = try params["provider"]?.string.map(resolve) ?? project.providerOverride ?? .openAI
        let fallback = try params["fallbackProvider"]?.string.map(resolve)
        let url = project.audioURL
        let originalVersion = project.activeVersionID
        guard project.hasAudio, FileManager.default.fileExists(atPath: url.path) else {
            throw RPCError.invalidParams("Select source audio for this caption project first")
        }
        let narrative = project.isNarrativeSourced
        if narrative && project.referenceUnits.isEmpty {
            throw RPCError.invalidParams("Narration has no script text")
        }
        let duration = try await AudioProbe.durationMs(of: url)
        let hint = language.isEmpty ? project.languageHint : language
        let request = CaptionTranscribeRequest(audioURL: url, mimeType: AudioProbe.mimeType(for: url),
            sizeBytes: AudioProbe.fileSizeBytes(of: url), durationMs: duration, languageHint: hint,
            maxSpeakers: narrative ? 2 : project.maxSpeakers,
            diarizationEnabled: !narrative && project.diarizationEnabled && primary.supportsDiarization,
            wordTimestampsEnabled: narrative || project.wordTimestampsEnabled)
        func options(for provider: CaptionProvider, key: String) -> CaptionProviderOptions {
            let saved: String
            switch provider {
            case .whisperLocal: saved = project.whisperVariantOverride
            case .openAI: saved = project.openAITranscriptionModelOverride
            default: saved = ""
            }
            let model = params[key]?.string ?? (saved.isEmpty ? config.subscriptionTranscriptionModel : saved)
            return CaptionProviderOptions(model: model, termsHint: params["termsHint"]?.string ??
                project.usableTerms.map(\.text).joined(separator: ", "))
        }
        let (transcript, provider, caveat) = try await CaptionTranscriptionService.transcribeWithTimingFallback(
            primary: primary, fallback: fallback, request: request, config: config,
            options: options(for: primary, key: "model"),
            fallbackOptions: fallback.map { options(for: $0, key: "fallbackModel") }
        ) { phase in
            if let fraction = phase.fraction {
                if case .uploading = phase { progress(0.1 * fraction) }
                else { progress(0.1 + 0.85 * fraction) }
            }
        }
        let limit = min(2000, max(1, params["maxRunes"]?.int ?? 80))
        let cues: [CaptionCue]
        var quality = CaptionAlignmentQuality.none
        var matchRatio = 0.0
        var warning = ""
        if narrative {
            let units = project.orderedReferenceUnits
            let timings = transcript.allWords
            let audioDuration = max(transcript.durationMs, duration)
            let alignment = await CaptionAligner.align(reference: CaptionTokenizer.tokenizeReference(units),
                hypothesis: CaptionTokenizer.tokenizeHypothesis(timings), hypothesisTimings: timings,
                audioDurationMs: audioDuration, minConfidence: params["minConfidence"]?.double ?? 0.75,
                onProgress: { fraction in progress(0.95 + 0.04 * fraction) })
            cues = CaptionAligner.cues(from: alignment, maxRunes: limit, audioDurationMs: audioDuration)
            quality = alignment.quality
            matchRatio = alignment.matchRatio
            warning = CaptionTranscriptionService.narrativeWarning(quality: quality, matchRatio: matchRatio,
                provider: provider, hasWordTimings: transcript.hasWordTimings, providerWarning: caveat)
        } else {
            cues = await CaptionCueBuilder.sentenceCues(from: transcript, maxRunes: limit)
            warning = caveat ?? CaptionTranscriptionService.providerCaveat(provider, transcript: transcript)
        }
        try Task.checkCancellation()
        guard !cues.isEmpty else { throw CaptionTranscriberError.noSpeechFound }
        guard project.modelContext != nil, !project.isDeleted, project.activeVersionID == originalVersion,
              project.audioURL == url else { throw RPCError(-32015, "caption.conflict") }
        project.languageHint = hint
        if !project.isNarrativeSourced { CaptionTranscriptionService.syncSpeakers(of: project, from: transcript) }
        let version = CaptionTranscriptionService.writeSegments(of: project, with: cues, context: context, provider: provider,
            alignmentQuality: quality, alignmentMatchRatio: matchRatio,
            note: narrative ? "Aligned to script" : "", warning: warning)
        project.audioDurationMs = max(duration, transcript.durationMs)
        project.lastTranscribedAt = Date()
        project.lastProviderName = provider.rawValue
        project.alignmentQualityEnum = quality
        project.alignmentMatchRatio = matchRatio
        project.warning = warning
        project.updatedAt = Date()
        try context.save()
        return .object(["versionID": .string(version.id.uuidString), "segmentCount": .int(cues.count)])
    }

    private static func translate(_ project: CaptionProject, _ language: String, _ model: String,
                                  _ params: GenerationService.Params, _ context: ModelContext, _ progress: @escaping @MainActor @Sendable (Double) -> Void)
        async throws -> JSONValue {
        let selected = params["segmentIDs"]?.array.map { Set($0.compactMap { $0.string?.uppercased() }) }
        let overwrite = params["overwrite"]?.bool == true
        let pending = project.orderedSegments.filter { segment in
            (selected?.contains(segment.uuid.uuidString) ?? true) && !segment.text.isEmpty &&
                (overwrite || (segment.needsTranslation(language) && segment.translation(language)?.isUserEdited != true))
        }
        guard !pending.isEmpty else { return .object(["translated": .int(0)]) }
        var version = project.activeVersionID
        let terms = params["respectGlossary"]?.bool == false ? "" : CaptionTermMatching.translationPromptBlock(project.usableTerms, target: language)
        let requestKey = FlowcyRequest.key ?? UUID().uuidString
        var written = 0
        for start in stride(from: 0, to: pending.count, by: 30) {
            try Task.checkCancellation()
            let batch = pending[start..<min(start + 30, pending.count)]
            let lines = batch.map(\.text)
            let previous = batch.map { $0.translation(language) }
            let instruction = """
            Translate each caption into \(language). Return only a JSON array of \(lines.count) strings,
            one per input line in the same order. Preserve any {{placeholders}}.
            \(terms)
            """
            let prompt = String(decoding: try JSONEncoder().encode(lines), as: UTF8.self)
            let body: JSONValue = .object(["model": .string(model), "stream": .bool(false), "messages": .array([
                .object(["role": .string("system"), "content": .string(instruction)]),
                .object(["role": .string("user"), "content": .string(prompt)])
            ])])
            let result = try await BackendClient.flowcy.data("api/v1/chat/completions", method: "POST",
                body: JSONEncoder().encode(body), contentType: "application/json",
                idempotencyKey: "translate:\(requestKey):\(pending[start].uuid.uuidString)")
            let response = try JSONDecoder().decode(JSONValue.self, from: result)
            guard let content = response["choices"]?.array?.first?["message"]?["content"]?.string,
                  let rendered = try? JSONDecoder().decode([String].self, from: Data(content.utf8)),
                  rendered.count == lines.count,
                  rendered.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
            else { throw BackendError.badRequest("Flowcy returned an incomplete caption translation") }
            try Task.checkCancellation()
            guard project.modelContext != nil, !project.isDeleted, version == project.activeVersionID,
                  batch.allSatisfy({ !$0.isDeleted && $0.modelContext != nil }), lines == batch.map(\.text),
                  previous == batch.map({ $0.translation(language) }) else {
                throw RPCError(-32015, "caption.conflict")
            }
            // A cancelled run or a top-up midway must retain already paid-for
            // batches. The next missing-or-stale pass starts at the first gap.
            if version == nil { version = project.ensureVersioned()?.id }
            let engine = CaptionTranslationEngineKind.aiBackend.rawValue
            for (segment, text) in zip(batch, rendered) {
                segment.setTranslation(text, language: language, engine: engine, model: model)
            }
            if project.displayedTranslationLanguage.isEmpty { project.displayedTranslationLanguage = language }
            project.recordTranslationRun(language: language, engine: engine, model: model)
            project.refreshTranslationSummary()
            project.updatedAt = Date()
            try context.save()
            written += rendered.count
            progress(0.95 * Double(written) / Double(pending.count))
        }
        return .object(["translated": .int(written), "language": .string(language)])
    }
}
