import Foundation

nonisolated enum CaptionTimingError: LocalizedError {
    case nonPositiveDuration
    case negativeOffset(phraseIndex: Int, offsetMs: Int)
    case nonPositivePhraseDuration(phraseIndex: Int, durationMs: Int)
    case nonMonotonicOffset(phraseIndex: Int, offsetMs: Int, previousOffsetMs: Int)
    case exceedsAudioDuration(phraseIndex: Int)
    case empty

    var errorDescription: String? {
        switch self {
        case .nonPositiveDuration:
            return "The audio duration could not be determined."
        case .negativeOffset(let i, let ms):
            return "Phrase \(i) has a negative offset (\(ms) ms)."
        case .nonPositivePhraseDuration(let i, let ms):
            return "Phrase \(i) has a non-positive duration (\(ms) ms)."
        case .nonMonotonicOffset(let i, let ms, let previous):
            return "Phrase \(i) starts at \(ms) ms, before the previous phrase at \(previous) ms."
        case .exceedsAudioDuration(let i):
            return "Phrase \(i) ends after the audio ends."
        case .empty:
            return "The provider returned no phrases."
        }
    }
}

nonisolated enum CaptionTranscriptValidator {

    /// Rejects provider output that cannot safely own subtitle timing.
    ///
    /// Port of `debate-bot/internal/stt/validate.go`. Generative models
    /// (Gemini) return fluent text alongside a timestamp sequence that can jump
    /// backwards; publishing that makes every following caption point at
    /// unrelated audio. Callers respond by retrying on the timing-fallback
    /// provider.
    static func validateTiming(_ transcript: CaptionTranscript) throws {
        guard transcript.durationMs > 0 else { throw CaptionTimingError.nonPositiveDuration }
        guard !transcript.phrases.isEmpty else { throw CaptionTimingError.empty }

        var previousOffset = -1
        for (index, phrase) in transcript.phrases.enumerated() {
            if phrase.offsetMs < 0 {
                throw CaptionTimingError.negativeOffset(phraseIndex: index, offsetMs: phrase.offsetMs)
            }
            if phrase.durationMs <= 0 {
                throw CaptionTimingError.nonPositivePhraseDuration(
                    phraseIndex: index, durationMs: phrase.durationMs
                )
            }
            if phrase.offsetMs < previousOffset {
                throw CaptionTimingError.nonMonotonicOffset(
                    phraseIndex: index, offsetMs: phrase.offsetMs, previousOffsetMs: previousOffset
                )
            }
            if phrase.durationMs > transcript.durationMs - phrase.offsetMs {
                throw CaptionTimingError.exceedsAudioDuration(phraseIndex: index)
            }
            previousOffset = phrase.offsetMs
        }
    }
}

extension CaptionTranscriptionService {
    /// Runs the primary provider and, if its timings can't be trusted, retries
    /// on the fallback.
    ///
    /// Port of `debate-bot/internal/server/transcribe_task.go`
    /// `transcribeWithTimingFallback`. This exists because generative
    /// transcription (Gemini) returns fluent text with timestamps that can jump
    /// backwards; publishing that makes every later caption point at unrelated
    /// audio.
    static func transcribeWithTimingFallback(
        primary: CaptionProvider,
        fallback: CaptionProvider?,
        request: CaptionTranscribeRequest,
        config: AppConfig,
        options: CaptionProviderOptions,
        fallbackOptions: CaptionProviderOptions?,
        onProgress: (@MainActor @Sendable (CaptionProgress) -> Void)?
    ) async throws -> (CaptionTranscript, CaptionProvider, String?) {
        let transcript = try await CaptionTranscriberFactory.transcribe(
            provider: primary,
            request: request,
            config: config,
            options: options,
            onProgress: onProgress
        )

        do {
            try CaptionTranscriptValidator.validateTiming(transcript)
            return (transcript, primary, nil)
        } catch let timingError {
            guard let fallback, fallback != primary else {
                // No usable fallback. Rather than refusing to produce anything,
                // repair the timings and say so — the user can fix them in the
                // retimer, which beats an error and an empty editor.
                let repaired = repairTiming(transcript)
                return (
                    repaired,
                    primary,
                    "\(primary.displayName) returned inconsistent timings, so they were adjusted "
                        + "automatically. Check them in the editor. (\(timingError.localizedDescription))"
                )
            }

            onProgress?(.preparing(detail: "Retrying with \(fallback.displayName) for timings"))
            let fallbackTranscript = try await CaptionTranscriberFactory.transcribe(
                provider: fallback,
                request: request,
                config: config,
                options: fallbackOptions ?? .init(),
                onProgress: onProgress
            )
            try CaptionTranscriptValidator.validateTiming(fallbackTranscript)
            return (
                fallbackTranscript,
                fallback,
                "\(primary.displayName) returned inconsistent timings, so \(fallback.displayName) "
                    + "was used instead."
            )
        }
    }

    /// Forces monotonic, in-bounds timings. Last resort when no fallback
    /// provider is configured. Pure, so it needn't be main-actor bound.
    nonisolated static func repairTiming(_ transcript: CaptionTranscript) -> CaptionTranscript {
        var phrases = transcript.phrases.sorted { $0.offsetMs < $1.offsetMs }
        let duration = max(transcript.durationMs, 1)
        var cursor = 0

        for index in phrases.indices {
            var phrase = phrases[index]
            phrase.offsetMs = max(phrase.offsetMs, cursor)
            if phrase.offsetMs >= duration { phrase.offsetMs = max(duration - 1, 0) }
            if phrase.durationMs <= 0 { phrase.durationMs = 1 }
            if phrase.durationMs > duration - phrase.offsetMs {
                phrase.durationMs = max(duration - phrase.offsetMs, 1)
            }
            cursor = phrase.offsetMs
            phrases[index] = phrase
        }

        var repaired = transcript
        repaired.phrases = phrases
        return repaired
    }

    /// Non-fatal caveats worth surfacing about the provider that ran.
    nonisolated static func providerCaveat(
        _ provider: CaptionProvider,
        transcript: CaptionTranscript
    ) -> String {
        if !provider.supportsDiarization {
            return "\(provider.displayName) doesn't separate speakers, so every caption is "
                + "unassigned. Use the editor to assign speakers."
        }
        if !transcript.hasWordTimings {
            return "\(provider.displayName) returned no word timings, so word-level export will "
                + "be approximated."
        }
        return ""
    }
}
