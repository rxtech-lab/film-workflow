import Foundation
import FilmCoreProtocol
import SwiftData

/// The single entry point for translating captions, shared by the UI and MCP.
///
/// Mirrors `CaptionTranscriptionService`: a `@MainActor enum` that snapshots
/// what it needs, hands the work to a runner, then writes results back on the
/// main actor. Translations always attach to the **active** version, which is
/// what makes "translate, re-transcribe, translate again" behave sensibly.
@MainActor
enum CaptionTranslationService {

    /// Which captions a run should cover.
    enum Scope: Sendable {
        /// Everything, including translations the user hand-edited.
        case all
        /// Untranslated captions, plus ones whose original changed afterwards.
        case missingOrStale
        /// Just these segment uuids, subject to the same missing-or-stale rule.
        case selection(Set<UUID>)
    }

    /// What a run wrote, and what it couldn't.
    nonisolated struct Outcome: Sendable {
        var written = 0
        /// Captions the engine failed on. They keep no translation, so the
        /// default `.missingOrStale` scope picks up exactly these on a re-run.
        var failed = 0
    }

    /// Translates the active version into the runner's target language.
    ///
    /// `.missingOrStale` is the default because a re-run after fixing three
    /// lines should cost three requests, not nine hundred. It also never
    /// overwrites a translation the user typed — only `.all` does that.
    ///
    /// Each batch is written and saved as it arrives rather than all at the end.
    /// A nine-hundred-caption run is minutes long, and the user may cancel it or
    /// the engine may give out partway; either way the captions already
    /// translated are on disk and paid for.
    @discardableResult
    static func translate(
        project: CaptionProject,
        runner: any CaptionTranslationRunner,
        scope: Scope = .missingOrStale,
        context: ModelContext,
        onProgress: (@MainActor @Sendable (CaptionProgress) -> Void)? = nil
    ) async throws -> Outcome {
        project.ensureVersioned()

        let language = runner.targetLanguage
        guard !language.isEmpty else { return Outcome() }

        let candidates = segments(of: project, in: scope, language: language)
        guard !candidates.isEmpty else { return Outcome() }

        let languageName = CaptionTranslationAvailability.displayName(language)
        onProgress?(.translating(done: 0, total: candidates.count, language: languageName))

        if let ai = runner as? AICaptionTranslationRunner, ai.engine.backend == .subscription,
           let session = ProjectStorage.forContainer(context.container).session {
            let stop = session.observeJob(footageID: project.projectUUID) { fraction in
                onProgress?(.translating(done: Int(Double(candidates.count) * fraction),
                                         total: candidates.count, language: languageName))
            }
            defer { stop() }
            let overwrite: Bool
            if case .all = scope { overwrite = true } else { overwrite = false }
            let result = try await session.call("caption.translate", params: [
                "idempotencyKey": .string(UUID().uuidString),
                "footageID": .string(project.projectUUID.uuidString), "model": .string(runner.modelLabel),
                "language": .string(language), "overwrite": .bool(overwrite), "respectGlossary": .bool(!ai.terms.isEmpty),
                "segmentIDs": .array(candidates.map { .string($0.uuid.uuidString) })
            ])
            return Outcome(written: result["translated"]?.int ?? 0, failed: 0)
        }

        let requests = candidates.map {
            CaptionTranslationRequest(segmentID: $0.uuid, text: $0.text)
        }

        // Index by uuid rather than walking `activeSegments` per result: a
        // nine-hundred-caption transcript would otherwise be quadratic.
        let byID = Dictionary(
            candidates.map { ($0.uuid, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        // Snapshotted once: the model is a property of the run, and reading it
        // per result inside the batch callback would be the same string every
        // time anyway.
        let model = runner.modelLabel

        var written = 0
        let run = try await runner.translate(
            requests,
            onBatch: { results in
                for result in results {
                    guard let segment = byID[result.segmentID] else { continue }
                    segment.setTranslation(
                        result.text,
                        language: language,
                        engine: runner.kind.rawValue,
                        model: model
                    )
                    written += 1
                }
                // A failed save must not take down a run that is otherwise
                // working; the next batch tries again, and the throw at the end
                // still reports a store that is genuinely broken.
                try? context.save()
            },
            onProgress: { progress in
                onProgress?(
                    .translating(
                        done: progress.done,
                        total: progress.total,
                        language: languageName,
                        inFlight: progress.inFlight
                    )
                )
            }
        )

        project.recordTranslationRun(
            language: language,
            engine: runner.kind.rawValue,
            model: model
        )
        if project.displayedTranslationLanguage.isEmpty, written > 0 {
            // First translation on this project: show it, otherwise the run
            // finishes with nothing visibly different.
            project.displayedTranslationLanguage = language
        }
        project.updatedAt = Date()
        try context.save()
        return Outcome(written: written, failed: run.failed)
    }

    /// Drops a language from every caption in the active version.
    static func removeTranslation(
        _ languageCode: String,
        from project: CaptionProject,
        context: ModelContext
    ) throws {
        guard !languageCode.isEmpty else { return }
        for segment in project.activeSegments {
            segment.removeTranslation(languageCode)
        }
        if let index = project.versions.firstIndex(where: { $0.id == project.activeVersionID }) {
            project.versions[index].translations.removeAll { $0.languageCode == languageCode }
        }
        if project.displayedTranslationLanguage == languageCode {
            project.displayedTranslationLanguage = ""
        }
        project.refreshTranslationSummary()
        project.updatedAt = Date()
        try context.save()
    }

    /// How complete one language is, for menu labels and the version list.
    static func counts(
        for languageCode: String,
        in project: CaptionProject
    ) -> (translated: Int, stale: Int, total: Int) {
        let rows = project.activeSegments
        var translated = 0
        var stale = 0
        for row in rows {
            guard let entry = row.translation(languageCode), !entry.isEmpty else { continue }
            translated += 1
            if row.isTranslationStale(languageCode) { stale += 1 }
        }
        return (translated, stale, rows.count)
    }

    /// Builds the AI runner for a project, resolving the backend the same way
    /// every other AI action does. The only runner MCP can use.
    static func makeAIRunner(
        project: CaptionProject,
        targetLanguage: String,
        config: AppConfig?,
        preferredBackend: AgentBackend? = nil
    ) throws -> AICaptionTranslationRunner {
        let availability = AgentBackendAvailability.shared
        let backend: AgentBackend
        if let preferredBackend {
            guard preferredBackend.supports(.translation) else {
                throw CaptionAIError.backendUnavailable(
                    preferredBackend,
                    "The selected AI provider doesn't support caption translation."
                )
            }
            guard availability.isConfigured(preferredBackend, config: config) else {
                throw CaptionAIError.backendUnavailable(
                    preferredBackend,
                    "The selected AI provider isn't available. Check its setup in Settings."
                )
            }
            // A provider chosen in the Translate sheet is an explicit request:
            // do not silently run the captions through a different model.
            backend = preferredBackend
        } else {
            backend = try availability.resolved(
                preferred: CaptionSettings.shared.aiBackend,
                config: config,
                for: .translation
            )
        }
        return AICaptionTranslationRunner(
            engine: try CaptionAIEngineFactory.make(
                backend: backend,
                config: config,
                for: .translation
            ),
            sourceLanguage: project.sourceLanguageCode,
            targetLanguage: targetLanguage,
            terms: CaptionSettings.shared.translationRespectsGlossary ? project.usableTerms : []
        )
    }

    // MARK: - Scope

    private static func segments(
        of project: CaptionProject,
        in scope: Scope,
        language: String
    ) -> [CaptionSegment] {
        let ordered = project.orderedSegments
        switch scope {
        case .all:
            return ordered.filter { !$0.text.trimmingCharacters(in: .whitespaces).isEmpty }
        case .missingOrStale:
            return ordered.filter { $0.needsTranslation(language) && !$0.text.isEmpty }
        case .selection(let ids):
            return ordered.filter {
                ids.contains($0.uuid) && $0.needsTranslation(language) && !$0.text.isEmpty
            }
        }
    }
}
