import Foundation
import SwiftData

#if FILM_CORE
@MainActor enum CaptionTranscriptionService {}
#endif

extension CaptionTranscriptionService {
    /// Explains a degraded alignment in terms the user can act on.
    nonisolated static func narrativeWarning(
        quality: CaptionAlignmentQuality,
        matchRatio: Double,
        provider: CaptionProvider,
        hasWordTimings: Bool,
        providerWarning: String?
    ) -> String {
        var parts: [String] = []
        if let providerWarning, !providerWarning.isEmpty {
            parts.append(providerWarning)
        }

        switch quality {
        case .wordAligned, .none:
            break
        case .sentenceAnchored:
            parts.append(
                "Only \(Int(matchRatio * 100))% of your script matched what "
                + "\(provider.displayName) heard, so timings are aligned per sentence rather than "
                + "per word."
            )
        case .estimated:
            if !hasWordTimings {
                parts.append(
                    "\(provider.displayName) returned no word timings, so caption times are "
                    + "estimated from text length. Use on-device Whisper for word timings."
                )
            } else {
                parts.append(
                    "Your script and the audio didn't match closely enough to align "
                    + "(\(Int(matchRatio * 100))%), so caption times are estimated from text length."
                )
            }
        }
        return parts.joined(separator: " ")
    }

    // MARK: - Writing results

    /// Writes a transcription run as a **new version**, leaving earlier versions
    /// and their translations in place.
    ///
    /// Deliberately additive where this used to delete: re-transcribing is now
    /// "record another take", so a user who re-runs with a different provider can
    /// compare the two and switch back to the one they had already hand-edited.
    /// Old rows stay on `project.segments` but out of `activeSegments`, so
    /// nothing that reads the transcript sees them.
    @discardableResult
    static func writeSegments(
        of project: CaptionProject,
        with cues: [CaptionCue],
        context: ModelContext,
        provider: CaptionProvider,
        alignmentQuality: CaptionAlignmentQuality = .none,
        alignmentMatchRatio: Double = 0,
        note: String = "",
        warning: String = ""
    ) -> CaptionTranscriptVersion {
        project.ensureVersioned()

        // Capture the outgoing take before switching — `activeSegments` follows
        // `activeVersionID`, so reading it after the switch would return nothing.
        let previousSegments = project.activeSegments

        // The hint is what we asked for; `cue.locale` is what the provider
        // actually heard. Prefer the explicit hint, fall back to detection, so a
        // version always carries a language even on an auto-detect project.
        let detected = cues.first { !$0.locale.isEmpty }?.locale ?? ""
        let version = CaptionTranscriptVersion(
            number: project.nextVersionNumber,
            languageCode: project.languageHint.isEmpty ? detected : project.languageHint,
            provider: provider.rawValue,
            sourceKind: project.sourceKind,
            alignmentQuality: alignmentQuality.rawValue,
            alignmentMatchRatio: alignmentMatchRatio,
            segmentCount: cues.count,
            note: note,
            warning: warning
        )
        project.versions.append(version)
        project.activeVersionID = version.id

        for (index, cue) in cues.enumerated() {
            let speakerId = cue.speakerId
                ?? project.speakers.first { $0.providerSpeakerNumber == cue.speaker }?.id

            let segment = CaptionSegment(
                orderIndex: index,
                startMs: cue.startMs,
                endMs: cue.endMs,
                text: cue.text,
                speakerId: speakerId,
                providerSpeakerNumber: cue.speaker,
                locale: cue.locale,
                confidence: cue.confidence,
                isEstimatedTiming: cue.isEstimatedTiming,
                words: cue.words
            )
            segment.versionID = version.id
            segment.project = project
            context.insert(segment)
        }

        inheritTranslations(into: project, from: previousSegments)
        project.refreshTranslationSummary()
        return project.activeVersion ?? version
    }

    /// Copies translations forward onto captions that came out word-for-word
    /// identical to the previous take.
    ///
    /// Re-transcribing the same audio usually changes a handful of lines, so
    /// starting from zero would mean re-translating nine hundred captions to fix
    /// three. Matching is on `CaptionTranslation.fingerprint` — normalized and
    /// punctuation-blind — and the fingerprint is carried across unchanged, so a
    /// later edit to the new caption still flags the inherited translation stale.
    ///
    /// Ambiguity is resolved by consuming matches in order: a phrase repeated
    /// five times in the audio hands its five translations to the five new
    /// captions that match it, rather than giving them all the first one.
    private static func inheritTranslations(
        into project: CaptionProject,
        from previousSegments: [CaptionSegment]
    ) {
        guard previousSegments.contains(where: { !$0.translations.isEmpty }) else { return }

        var pool: [String: [[CaptionTranslation]]] = [:]
        for segment in previousSegments.sorted(by: { $0.startMs < $1.startMs })
        where !segment.translations.isEmpty {
            pool[CaptionTranslation.fingerprint(of: segment.text), default: []]
                .append(segment.translations)
        }

        for segment in project.orderedSegments {
            let key = CaptionTranslation.fingerprint(of: segment.text)
            guard var bucket = pool[key], !bucket.isEmpty else { continue }
            segment.translations = bucket.removeFirst()
            pool[key] = bucket
        }
    }

    /// Deletes a version and every caption in it.
    ///
    /// Segments are only reachable through the project relationship, so dropping
    /// the version record alone would orphan them inside `project.segments`
    /// forever. Refuses on the last remaining version — a project with captions
    /// but no version would read as legacy and show every take at once.
    @discardableResult
    static func deleteVersion(
        _ versionID: UUID,
        from project: CaptionProject,
        context: ModelContext
    ) -> Bool {
        guard project.versions.count > 1,
              project.versions.contains(where: { $0.id == versionID })
        else { return false }

        // Detached from the relationship as well as deleted: SwiftData only
        // prunes the array on save, and everything here reads `project.segments`
        // synchronously right afterwards.
        let doomed = project.segments.filter { $0.versionID == versionID }
        project.segments = project.segments.filter { $0.versionID != versionID }
        for segment in doomed {
            context.delete(segment)
        }
        project.versions.removeAll { $0.id == versionID }

        if project.activeVersionID == versionID {
            project.activeVersionID = project.orderedVersions.first?.id
            project.refreshTranslationSummary()
        }
        project.updatedAt = Date()
        return true
    }

    /// Switches which take the editor and every export see.
    @discardableResult
    static func activateVersion(_ versionID: UUID, in project: CaptionProject) -> Bool {
        guard project.versions.contains(where: { $0.id == versionID }) else { return false }
        project.activeVersionID = versionID
        project.refreshTranslationSummary()
        project.updatedAt = Date()
        return true
    }

    /// Adds a `CaptionSpeaker` for every diarization id the provider used,
    /// preserving labels the user already edited.
    static func syncSpeakers(of project: CaptionProject, from transcript: CaptionTranscript) {
        let numbers = transcript.speakerNumbers.filter { $0 > 0 }

        // Undiarized output: one unnamed speaker is friendlier than none, since
        // the editor's speaker picker then has something to assign.
        guard !numbers.isEmpty else {
            if project.speakers.isEmpty {
                project.speakers = [CaptionSpeaker(label: "Speaker 1", providerSpeakerNumber: 0)]
            }
            return
        }

        var speakers = project.speakers
        for number in numbers where !speakers.contains(where: { $0.providerSpeakerNumber == number }) {
            speakers.append(CaptionSpeaker(
                label: "Speaker \(number)",
                providerSpeakerNumber: number,
                colorIndex: speakers.count
            ))
        }
        project.speakers = speakers
    }

    // MARK: - Duration

    static func resolveDuration(project: CaptionProject, url: URL) async throws -> Int {
        if project.audioDurationMs > 0 { return project.audioDurationMs }
        let ms = try await AudioProbe.durationMs(of: url)
        project.audioDurationMs = ms
        return ms
    }
}
