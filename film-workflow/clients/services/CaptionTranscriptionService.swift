import Foundation
import SwiftData

/// The single entry point for producing captions, shared by the UI and MCP.
///
/// Mirrors `NarrativeGenerationService`: a `@MainActor enum` that snapshots what
/// it needs, hands the heavy work to `@concurrent` code, then writes results
/// back on the main actor.
@MainActor
enum CaptionTranscriptionService {

    /// Transcribes a project's audio into a **new transcript version**, which
    /// becomes the active one. Earlier versions and their translations are kept.
    /// Returns the number of segments written.
    @discardableResult
    static func transcribe(
        project: CaptionProject,
        context: ModelContext,
        config: AppConfig,
        onProgress: (@MainActor @Sendable (CaptionProgress) -> Void)? = nil
    ) async throws -> Int {
        if let remote = RemoteGeneration(context) {
            return try await remote.transcribe(project, config: config, onProgress: onProgress)
        }
        guard project.hasAudio else {
            throw CaptionTranscriberError.unsupportedAudio("No audio has been chosen yet.")
        }
        let audioURL = project.audioURL
        guard FileManager.default.fileExists(atPath: audioURL.path) else {
            throw CaptionTranscriberError.unsupportedAudio(
                "The audio file is missing: \(project.audioFilePath)"
            )
        }

        let settings = CaptionSettings.shared
        let provider = project.providerOverride ?? settings.defaultProvider

        onProgress?(.preparing(detail: "Reading audio"))
        let durationMs = try await resolveDuration(project: project, url: audioURL)

        let request = CaptionTranscribeRequest(
            audioURL: audioURL,
            mimeType: AudioProbe.mimeType(for: audioURL),
            sizeBytes: AudioProbe.fileSizeBytes(of: audioURL),
            durationMs: durationMs,
            languageHint: project.languageHint,
            maxSpeakers: project.maxSpeakers,
            diarizationEnabled: project.diarizationEnabled && provider.supportsDiarization,
            wordTimestampsEnabled: project.wordTimestampsEnabled
        )

        let (transcript, usedProvider, warning) = try await transcribeWithTimingFallback(
            primary: provider,
            fallback: settings.timingFallbackProvider,
            request: request,
            config: config,
            options: options(for: provider, config: config, settings: settings, project: project),
            fallbackOptions: settings.timingFallbackProvider.map {
                options(for: $0, config: config, settings: settings, project: project)
            },
            onProgress: onProgress
        )

        onProgress?(.buildingCues)
        let built = await CaptionCueBuilder.sentenceCues(
            from: transcript,
            maxRunes: cueBuildingLimit(settings: settings)
        )
        guard !built.isEmpty else { throw CaptionTranscriberError.noSpeechFound }

        let cues = await refineSplits(
            built,
            settings: settings,
            project: project,
            config: config,
            onProgress: onProgress
        )
        guard !cues.isEmpty else { throw CaptionTranscriberError.noSpeechFound }

        syncSpeakers(of: project, from: transcript)
        let caveat = warning ?? providerCaveat(usedProvider, transcript: transcript)
        writeSegments(
            of: project,
            with: cues,
            context: context,
            provider: usedProvider,
            warning: caveat
        )

        project.audioDurationMs = max(transcript.durationMs, durationMs)
        project.lastTranscribedAt = Date()
        project.lastProviderName = usedProvider.rawValue
        project.alignmentQualityEnum = .none
        project.alignmentMatchRatio = 0
        project.warning = caveat
        project.updatedAt = Date()

        try context.save()
        return cues.count
    }

    /// Produces captions for a narration: **timings from the speech service,
    /// text from the author's script**.
    ///
    /// The transcription hypothesis is used purely as a clock. It's aligned
    /// against the shortcode-stripped paragraph text, the timings are transferred
    /// onto the reference tokens, and the hypothesis is then thrown away — so a
    /// mis-heard word never reaches the caption. Speakers come from the
    /// narrative's own speaker list, so diarization is neither used nor needed.
    ///
    /// Returns the number of captions written.
    @discardableResult
    static func alignNarrative(
        project: CaptionProject,
        context: ModelContext,
        config: AppConfig,
        onProgress: (@MainActor @Sendable (CaptionProgress) -> Void)? = nil
    ) async throws -> Int {
        if let remote = RemoteGeneration(context) {
            return try await remote.transcribe(project, config: config, onProgress: onProgress)
        }
        guard project.hasAudio else {
            throw CaptionTranscriberError.unsupportedAudio("No audio has been chosen yet.")
        }
        guard !project.referenceUnits.isEmpty else {
            throw CaptionTranscriberError.unsupportedAudio(
                "This narration has no script text to align against."
            )
        }
        let audioURL = project.audioURL
        guard FileManager.default.fileExists(atPath: audioURL.path) else {
            throw CaptionTranscriberError.unsupportedAudio(
                "The narration audio is missing: \(project.audioFilePath)"
            )
        }

        let settings = CaptionSettings.shared
        let provider = project.providerOverride ?? settings.narrativeProvider

        onProgress?(.preparing(detail: "Reading audio"))
        let durationMs = try await resolveDuration(project: project, url: audioURL)

        let request = CaptionTranscribeRequest(
            audioURL: audioURL,
            mimeType: AudioProbe.mimeType(for: audioURL),
            sizeBytes: AudioProbe.fileSizeBytes(of: audioURL),
            durationMs: durationMs,
            languageHint: project.languageHint,
            maxSpeakers: 2,
            // Speakers are already known from the script.
            diarizationEnabled: false,
            wordTimestampsEnabled: true
        )

        let (transcript, usedProvider, providerWarning) = try await transcribeWithTimingFallback(
            primary: provider,
            fallback: settings.timingFallbackProvider,
            request: request,
            config: config,
            options: options(for: provider, config: config, settings: settings, project: project),
            fallbackOptions: settings.timingFallbackProvider.map {
                options(for: $0, config: config, settings: settings, project: project)
            },
            onProgress: onProgress
        )

        // Snapshot into Sendable values before crossing to the aligner.
        let units = project.orderedReferenceUnits
        let referenceTokens = CaptionTokenizer.tokenizeReference(units)
        let timings = transcript.allWords
        let hypothesisTokens = CaptionTokenizer.tokenizeHypothesis(timings)
        let audioDuration = max(transcript.durationMs, durationMs)
        let maxRunes = cueBuildingLimit(settings: settings)
        let minConfidence = settings.narrativeAlignmentMinConfidence

        onProgress?(.aligning(fraction: 0))
        let result = await CaptionAligner.align(
            reference: referenceTokens,
            hypothesis: hypothesisTokens,
            hypothesisTimings: timings,
            audioDurationMs: audioDuration,
            minConfidence: minConfidence,
            onProgress: { fraction in onProgress?(.aligning(fraction: fraction)) }
        )
        try Task.checkCancellation()

        onProgress?(.buildingCues)
        let built = CaptionAligner.cues(
            from: result,
            maxRunes: maxRunes,
            audioDurationMs: audioDuration
        )
        guard !built.isEmpty else { throw CaptionTranscriberError.noSpeechFound }

        let cues = await refineSplits(
            built,
            settings: settings,
            project: project,
            config: config,
            onProgress: onProgress
        )
        guard !cues.isEmpty else { throw CaptionTranscriberError.noSpeechFound }

        let caveat = narrativeWarning(
            quality: result.quality,
            matchRatio: result.matchRatio,
            provider: usedProvider,
            hasWordTimings: transcript.hasWordTimings,
            providerWarning: providerWarning
        )
        writeSegments(
            of: project,
            with: cues,
            context: context,
            provider: usedProvider,
            alignmentQuality: result.quality,
            alignmentMatchRatio: result.matchRatio,
            note: "Aligned to script",
            warning: caveat
        )

        project.audioDurationMs = audioDuration
        project.lastTranscribedAt = Date()
        project.lastProviderName = usedProvider.rawValue
        project.alignmentQualityEnum = result.quality
        project.alignmentMatchRatio = result.matchRatio
        project.warning = caveat
        project.updatedAt = Date()

        try context.save()
        return cues.count
    }

    /// Finds or creates the caption project for a narration and points it at
    /// the narration's audio and script. **Nothing is transcribed.**
    ///
    /// Reuses an existing project when one is already linked, so re-generating
    /// captions doesn't leave orphans piling up in the Caption tab.
    ///
    /// Split out of ``captionProject(for:narrative:context:config:onProgress:)``
    /// so the editor can hand the user captions that are ready to transcribe
    /// without starting a provider run on their behalf.
    @discardableResult
    static func prepareNarrativeProject(
        for generated: GeneratedNarrative,
        narrative: NarrativeProject,
        context: ModelContext
    ) throws -> CaptionProject {
        let project: CaptionProject
        if let existingID = generated.captionProjectID,
           let existing = try? context.fetch(
                FetchDescriptor<CaptionProject>(
                    predicate: #Predicate { $0.projectUUID == existingID }
                )
           ).first {
            project = existing
        } else {
            project = CaptionProject(name: "\(narrative.name) captions")
            context.insert(project)
        }

        project.audioFilePath = generated.audioFilePath
        // Reference the narration's file in place; never copy a large audio file.
        project.ownsAudioFile = false
        project.sourceKindEnum = .generatedNarrative
        project.sourceNarrativeID = generated.captionSourceID
        project.sourceNarrativeName = narrative.name
        // The narration measured this file when it was generated; the same
        // number saves the transcriber a probe, and lets the library show a
        // length before there is a single cue.
        project.audioDurationMs = generated.durationSeconds > 0 ? Int((generated.durationSeconds * 1000).rounded()) : 0
        project.diarizationEnabled = false
        project.languageHint = CaptionSettings.shared.defaultLanguageHint

        if !narrative.captionProviderOverride.isEmpty {
            project.provider = narrative.captionProviderOverride
        }

        // Speakers first, then units — units resolve speaker ids against them.
        project.speakers = CaptionReferenceBuilder.speakers(for: narrative)
        project.referenceUnits = CaptionReferenceBuilder.units(for: narrative, project: project)

        guard !project.referenceUnits.isEmpty else {
            throw CaptionTranscriberError.unsupportedAudio(
                "This narrative has no spoken text to align against."
            )
        }

        project.updatedAt = Date()
        return project
    }

    /// Finds or creates the caption project for a narration, then aligns it.
    @discardableResult
    static func captionProject(
        for generated: GeneratedNarrative,
        narrative: NarrativeProject,
        context: ModelContext,
        config: AppConfig,
        onProgress: (@MainActor @Sendable (CaptionProgress) -> Void)? = nil
    ) async throws -> CaptionProject {
        let project = try prepareNarrativeProject(for: generated, narrative: narrative, context: context)
        try await alignNarrative(
            project: project,
            context: context,
            config: config,
            onProgress: onProgress
        )
        return project
    }

    // MARK: - AI splitting

    /// Cue length limit handed to the builder.
    ///
    /// In AI mode the character split must *not* run first — the model can only
    /// pick a good break point if it sees the whole sentence. A generous ceiling
    /// still applies so a minutes-long unpunctuated run can't produce a cue too
    /// big for the model to read.
    static func cueBuildingLimit(settings: CaptionSettings) -> Int {
        switch settings.splitMode {
        case .characterLimit:
            return settings.maxCueRunes
        case .ai:
            return CaptionAISplitter.rawCueCeiling(maxRunes: settings.maxCueRunes)
        }
    }

    /// Runs the AI splitter over freshly built cues when the user asked for it.
    ///
    /// Never throws. Splitting is a refinement on top of captions that already
    /// exist and are usable; an unconfigured engine, a network failure or a
    /// cancelled task all fall back to the character split rather than losing a
    /// transcription that may have taken minutes.
    static func refineSplits(
        _ cues: [CaptionCue],
        settings: CaptionSettings,
        project: CaptionProject,
        config: AppConfig,
        onProgress: (@MainActor @Sendable (CaptionProgress) -> Void)?
    ) async -> [CaptionCue] {
        guard settings.splitMode == .ai else { return cues }

        let maxRunes = settings.maxCueRunes
        let engine: any CaptionAIEngine
        do {
            let backend = try AgentBackendAvailability.shared.resolved(
                preferred: settings.aiBackend,
                config: config,
                for: .cueRefinement
            )
            engine = try CaptionAIEngineFactory.make(backend: backend, config: config)
        } catch {
            return characterSplitFallback(cues, maxRunes: maxRunes)
        }

        let terms = project.usableTerms
        let languageHint = project.languageHint
        let label = engine.modelLabel

        return await CaptionAISplitter.refine(
            cues: cues,
            maxRunes: maxRunes,
            terms: terms,
            languageHint: languageHint,
            engine: engine,
            onProgress: { done, total in
                Task { @MainActor in
                    onProgress?(.reviewingWithAI(engine: label, done: done, total: total))
                }
            }
        )
    }

    /// The captions the character-limit mode would have produced, applied after
    /// the fact to cues built with the AI ceiling.
    nonisolated static func characterSplitFallback(
        _ cues: [CaptionCue],
        maxRunes: Int
    ) -> [CaptionCue] {
        cues.flatMap { CaptionAISplitter.characterSplit($0, maxRunes: maxRunes) }
    }

    // MARK: - Provider selection

    static func options(
        for provider: CaptionProvider,
        config: AppConfig,
        settings: CaptionSettings,
        project: CaptionProject? = nil
    ) -> CaptionProviderOptions {
        let hint = termsHint(for: project, settings: settings)

        switch provider {
        case .whisperLocal:
            // A per-project model wins over the app-wide choice.
            let override = project?.whisperVariantOverride ?? ""
            return CaptionProviderOptions(
                model: override.isEmpty ? settings.whisperVariant : override,
                termsHint: hint
            )
        case .openAI:
            // A per-project model wins over the app-wide choice.
            let override = project?.openAITranscriptionModelOverride ?? ""
            return CaptionProviderOptions(
                model: override.isEmpty ? config.subscriptionTranscriptionModel : override,
                termsHint: hint
            )
        case .gemini:
            return CaptionProviderOptions(
                model: config.subscriptionTranscriptionModel,
                termsHint: hint
            )
        case .azure:
            // Azure takes a phrase list as a separate request field rather than
            // a prompt; not wired up yet.
            return CaptionProviderOptions()
        }
    }

    /// The project glossary as a provider spelling hint.
    ///
    /// Capped because these ride in the prompt: a runaway glossary would eat the
    /// provider's own context and start degrading the transcription it is
    /// supposed to improve.
    static func termsHint(for project: CaptionProject?, settings: CaptionSettings) -> String {
        guard settings.termsBiasTranscription, let project else { return "" }
        let terms = project.usableTerms.map(\.text)
        guard !terms.isEmpty else { return "" }

        var out: [String] = []
        var length = 0
        for term in terms {
            let cost = term.count + 2
            if length + cost > 800 { break }
            out.append(term)
            length += cost
        }
        return out.joined(separator: ", ")
    }
}
