import Foundation
import Observation
#if os(macOS)
import RxAgentManagement
#endif
import SwiftData

/// Orchestrates agent-driven translations for Remotion clips, Narratives, Captions, and Sequences.
///
/// Each run creates a real `AgentThread` pinned to the user's chosen agent, model, and thinking
/// level so tool calls and transcripts remain inspectable in the Agent window, while exposing a
/// lightweight status model for the editor's live overlay.
@MainActor
@Observable
final class TranslationCoordinator {
    static let shared = TranslationCoordinator()

    struct Request: Sendable {
        let target: ProjectTranslationTarget
        let targetName: String
        let targetLanguage: String
        let sequenceScope: SequenceTranslationScope
        let backend: AgentBackend
        let model: String?
        let effort: String?
        #if os(macOS)
        let acpClient: ManagedACPClient?

        init(
            target: ProjectTranslationTarget,
            targetName: String,
            targetLanguage: String,
            sequenceScope: SequenceTranslationScope = SequenceTranslationScope(),
            backend: AgentBackend,
            model: String? = nil,
            effort: String? = nil,
            acpClient: ManagedACPClient? = nil
        ) {
            self.target = target
            self.targetName = targetName
            self.targetLanguage = targetLanguage
            self.sequenceScope = sequenceScope
            self.backend = backend
            self.model = model
            self.effort = effort
            self.acpClient = acpClient
        }
        #else
        init(
            target: ProjectTranslationTarget,
            targetName: String,
            targetLanguage: String,
            sequenceScope: SequenceTranslationScope = SequenceTranslationScope(),
            backend: AgentBackend,
            model: String? = nil,
            effort: String? = nil
        ) {
            self.target = target
            self.targetName = targetName
            self.targetLanguage = targetLanguage
            self.sequenceScope = sequenceScope
            self.backend = backend
            self.model = model
            self.effort = effort
        }
        #endif
    }

    struct ActiveJob: Identifiable, Equatable {
        let id: UUID
        let documentID: UUID
        let target: ProjectTranslationTarget
        let targetName: String
        let targetLanguage: String
        let sequenceScope: SequenceTranslationScope?
        /// Library items directly affected by this job (the target itself, plus any
        /// Remotion, Narrative, or Caption clips included in a sequence translation scope).
        let affectedItemIDs: Set<LibraryItemID>
        let threadID: UUID
        let agentLabel: String
        let thinkingLabel: String?
        var statusText: String
        var isRunning: Bool
        var errorMessage: String?
        var completedSummary: String?
    }

    private(set) var jobsByDocument: [UUID: [ActiveJob]] = [:]
    // Menus track language availability independently of the overlay's live status text.
    private var pendingByDocument: [UUID: [LibraryItemID: [String]]] = [:]
    private(set) var selectedJobIDByDocument: [UUID: UUID] = [:]
    @ObservationIgnored private var observerTasks: [UUID: Task<Void, Never>] = [:]

    /// All active, completed, or failed translation jobs currently shown for `documentID`.
    func jobs(for documentID: UUID) -> [ActiveJob] {
        jobsByDocument[documentID] ?? []
    }

    /// The job currently focused in the editor's status overlay.
    func selectedJob(for documentID: UUID) -> ActiveJob? {
        let list = jobs(for: documentID)
        guard !list.isEmpty else { return nil }
        if let selectedID = selectedJobIDByDocument[documentID],
           let match = list.first(where: { $0.id == selectedID }) {
            return match
        }
        return list.last(where: \.isRunning) ?? list.last
    }

    /// Backward-compatible accessor returning the focused job for `documentID`.
    func job(for documentID: UUID) -> ActiveJob? {
        selectedJob(for: documentID)
    }

    func runningJobCount(for documentID: UUID) -> Int {
        jobs(for: documentID).filter(\.isRunning).count
    }

    func isTranslating(documentID: UUID) -> Bool {
        runningJobCount(for: documentID) > 0
    }

    /// Sorted BCP-47 language codes currently being translated for `item` in `documentID`.
    func pendingLanguages(for item: LibraryItemID, in documentID: UUID) -> [String] {
        pendingByDocument[documentID]?[item] ?? []
    }

    private func setJobs(_ jobs: [ActiveJob], for documentID: UUID) {
        jobsByDocument[documentID] = jobs.isEmpty ? nil : jobs

        var codes: [LibraryItemID: Set<String>] = [:]
        for job in jobs where job.isRunning {
            for item in job.affectedItemIDs {
                codes[item, default: []].insert(job.targetLanguage)
            }
        }
        let pending = codes.mapValues { $0.sorted() }
        if pending != (pendingByDocument[documentID] ?? [:]) {
            pendingByDocument[documentID] = pending.isEmpty ? nil : pending
        }
    }

    /// Ignore identical polls and late progress from a cancelled job.
    func updateJob(_ job: ActiveJob) {
        var list = jobs(for: job.documentID)
        guard let index = list.firstIndex(where: { $0.id == job.id }),
              list[index] != job else { return }
        list[index] = job
        setJobs(list, for: job.documentID)
    }

    func selectJob(_ jobID: UUID, for documentID: UUID) {
        guard jobs(for: documentID).contains(where: { $0.id == jobID }) else { return }
        selectedJobIDByDocument[documentID] = jobID
    }

    func selectNextJob(for documentID: UUID) {
        let list = jobs(for: documentID)
        guard list.count > 1, let current = selectedJob(for: documentID),
              let idx = list.firstIndex(where: { $0.id == current.id }) else { return }
        let next = list[(idx + 1) % list.count]
        selectedJobIDByDocument[documentID] = next.id
    }

    func selectPreviousJob(for documentID: UUID) {
        let list = jobs(for: documentID)
        guard list.count > 1, let current = selectedJob(for: documentID),
              let idx = list.firstIndex(where: { $0.id == current.id }) else { return }
        let prev = list[(idx - 1 + list.count) % list.count]
        selectedJobIDByDocument[documentID] = prev.id
    }

    /// Registers a job directly (used by tests and `start`).
    func registerJob(_ job: ActiveJob) {
        var list = jobsByDocument[job.documentID] ?? []
        // Replace any completed/failed entry for the exact same target & language.
        list.removeAll { !$0.isRunning && $0.target == job.target && $0.targetLanguage == job.targetLanguage }
        list.append(job)
        setJobs(list, for: job.documentID)
        selectedJobIDByDocument[job.documentID] = job.id
    }

    /// Launches a translation run using the user's chosen agent and thinking level.
    /// Multiple translations for different languages or items run concurrently.
    @discardableResult
    func start(
        _ request: Request,
        document: ProjectDocument,
        context: ModelContext
    ) -> ActiveJob {
        // If the exact same target + language is already running, focus it rather than duplicating.
        if let existing = jobs(for: document.id).first(where: {
            $0.isRunning && $0.target == request.target && $0.targetLanguage == request.targetLanguage
        }) {
            selectedJobIDByDocument[document.id] = existing.id
            return existing
        }

        let languageName = CaptionTranslationAvailability.displayName(request.targetLanguage)
        let threadContext = AppModelContainer.shared.mainContext
        let thread = AgentThread(
            title: String(localized: "Translate \(request.targetName) → \(languageName)"),
            target: request.target.agentTarget,
            backend: request.backend
        )
        thread.documentID = document.id
        thread.documentPath = document.packageURL.path
        thread.setModelOverride(request.model, for: request.backend)
        thread.setEffortOverride(request.effort, for: request.backend)
        #if os(macOS)
        if request.backend == .acp, let client = request.acpClient {
            try? thread.selectACPClient(client)
            thread.setModelOverride(request.model, for: .acp)
        }
        #endif
        threadContext.insert(thread)
        try? threadContext.save()
        AgentSettings.shared.rememberPick(from: thread)

        let instruction = Self.buildInstruction(request: request, context: context)
        let agentLabel = Self.agentDisplayLabel(for: request)
        let thinkingLabel = request.effort.flatMap { $0.isEmpty ? nil : $0.capitalized }
        let affected = Self.affectedItems(for: request, context: context)

        let job = ActiveJob(
            id: UUID(),
            documentID: document.id,
            target: request.target,
            targetName: request.targetName,
            targetLanguage: request.targetLanguage,
            sequenceScope: {
                if case .sequence = request.target { return request.sequenceScope }
                return nil
            }(),
            affectedItemIDs: affected,
            threadID: thread.id,
            agentLabel: agentLabel,
            thinkingLabel: thinkingLabel,
            statusText: String(localized: "Starting \(languageName) translation…"),
            isRunning: true,
            errorMessage: nil,
            completedSummary: nil
        )
        registerJob(job)

        let controller = AgentController.shared
        controller.send(
            instruction: instruction,
            thread: thread,
            context: threadContext,
            container: document.container
        )

        observerTasks[job.id] = Task { @MainActor [weak self] in
            await self?.observe(
                jobID: job.id,
                thread: thread,
                request: request,
                document: document
            )
        }
        return job
    }

    /// Cancels a single translation job without disturbing other concurrent jobs.
    func cancel(jobID: UUID, documentID: UUID) {
        observerTasks[jobID]?.cancel()
        observerTasks[jobID] = nil
        var list = jobsByDocument[documentID] ?? []
        if let idx = list.firstIndex(where: { $0.id == jobID }) {
            let job = list.remove(at: idx)
            if job.isRunning {
                AgentController.shared.cancel(threadID: job.threadID)
            }
            setJobs(list, for: documentID)
            if selectedJobIDByDocument[documentID] == jobID {
                selectedJobIDByDocument[documentID] = list.isEmpty ? nil : list[min(idx, list.count - 1)].id
            }
        }
    }

    /// Dismisses a single translation job (cancelling it if still running).
    func dismiss(jobID: UUID, documentID: UUID) {
        cancel(jobID: jobID, documentID: documentID)
    }

    /// Cancels every running job for `documentID`.
    func cancelAll(documentID: UUID) {
        let list = jobsByDocument[documentID] ?? []
        for job in list {
            observerTasks[job.id]?.cancel()
            observerTasks[job.id] = nil
            if job.isRunning {
                AgentController.shared.cancel(threadID: job.threadID)
            }
        }
        setJobs([], for: documentID)
        selectedJobIDByDocument.removeValue(forKey: documentID)
    }

    /// Cancels or dismisses the currently focused job for `documentID`.
    func cancel(documentID: UUID) {
        if let current = selectedJob(for: documentID) {
            cancel(jobID: current.id, documentID: documentID)
        }
    }

    func dismiss(documentID: UUID) {
        if let current = selectedJob(for: documentID) {
            dismiss(jobID: current.id, documentID: documentID)
        }
    }

    private static func affectedItems(for request: Request, context: ModelContext) -> Set<LibraryItemID> {
        var items: Set<LibraryItemID> = [request.target.libraryItemID]
        guard case .sequence(let id) = request.target,
              let sequence = try? context.fetch(FetchDescriptor<SequenceProject>(predicate: #Predicate { $0.id == id })).first else {
            return items
        }
        if request.sequenceScope.includeVideo {
            for p in sequence.referencedRemotionProjects(in: context) {
                items.insert(LibraryItemID(kind: .remotion, id: p.id))
            }
            for asset in sequence.referencedBlenderAssets(in: context) {
                items.insert(LibraryItemID(kind: .imported, id: asset.id))
            }
        }
        if request.sequenceScope.includeNarrative {
            for p in sequence.referencedNarrativeProjects(in: context) {
                items.insert(LibraryItemID(kind: .narration, id: p.id))
            }
        }
        if request.sequenceScope.includeCaption {
            for p in sequence.referencedCaptionProjects(in: context) {
                items.insert(LibraryItemID(kind: .caption, id: p.projectUUID))
            }
        }
        return items
    }

    // MARK: - Observation

    private func observe(
        jobID: UUID,
        thread: AgentThread,
        request: Request,
        document: ProjectDocument
    ) async {
        let controller = AgentController.shared
        let languageName = CaptionTranslationAvailability.displayName(request.targetLanguage)

        // Allow the send task a brief moment to enter the busy phase before polling for completion.
        for _ in 0..<25 {
            if Task.isCancelled { return }
            if controller.isRunning(thread.id) || controller.run(for: thread.id).errorMessage != nil {
                break
            }
            try? await Task.sleep(for: .milliseconds(80))
        }

        while !Task.isCancelled {
            guard var current = jobs(for: document.id).first(where: { $0.id == jobID }) else { return }
            let running = controller.isRunning(thread.id)
            if let toolLabel = controller.activeToolLabel(for: thread), !toolLabel.isEmpty {
                current.statusText = toolLabel
            } else if running {
                current.statusText = String(localized: "Translating to \(languageName)…")
            }

            if !running {
                let run = controller.run(for: thread.id)
                current.isRunning = false
                if let error = run.errorMessage, !error.isEmpty {
                    current.errorMessage = error
                    current.statusText = String(localized: "Translation failed")
                } else {
                    activateTranslatedLanguage(request: request, context: document.container.mainContext)
                    current.completedSummary = String(localized: "Translated \(request.targetName) to \(languageName).")
                    current.statusText = String(localized: "Translation complete")
                }
            }
            updateJob(current)
            if !running {
                observerTasks[jobID] = nil
                return
            }
            try? await Task.sleep(for: .milliseconds(300))
        }
    }

    private func activateTranslatedLanguage(request: Request, context: ModelContext) {
        let code = request.targetLanguage
        switch request.target {
        case .remotion(let id):
            if let project = try? context.fetch(FetchDescriptor<RemotionProject>(predicate: #Predicate { $0.id == id })).first,
               project.translation(for: code) != nil {
                project.activeLanguage = code
                project.updatedAt = Date()
                try? context.save()
                NotificationCenter.default.post(name: .remotionPreviewChanged, object: nil,
                                                userInfo: ["directory": project.projectDir.standardizedFileURL])
            }
        case .narrative(let id):
            if let project = try? context.fetch(FetchDescriptor<NarrativeProject>(predicate: #Predicate { $0.id == id })).first,
               project.supportedLanguages.contains(code) {
                project.activeLanguage = code
                project.updatedAt = Date()
                try? context.save()
            }
        case .caption(let id):
            if let project = try? context.fetch(FetchDescriptor<CaptionProject>(predicate: #Predicate { $0.projectUUID == id })).first,
               project.translatedLanguages.contains(code) {
                project.displayedTranslationLanguage = code
                project.updatedAt = Date()
                try? context.save()
            }
        case .blender(let id):
            if let asset = try? context.fetch(FetchDescriptor<ImportedAsset>(predicate: #Predicate { $0.id == id })).first,
               var link = asset.blenderLink, link.translation(code) != nil {
                link.activeLanguage = code
                try? asset.setBlenderLink(link)
                asset.updatedAt = Date()
                try? context.save()
            }
        case .sequence(let id):
            if let sequence = try? context.fetch(FetchDescriptor<SequenceProject>(predicate: #Predicate { $0.id == id })).first {
                sequence.setActiveLanguage(code)
                try? context.save()
                for remotion in sequence.referencedRemotionProjects(in: context) {
                    NotificationCenter.default.post(name: .remotionPreviewChanged, object: nil,
                                                    userInfo: ["directory": remotion.projectDir.standardizedFileURL])
                }
            }
        }
    }

    // MARK: - Instruction Builder

    static func buildInstruction(request: Request, context: ModelContext) -> String {
        let code = request.targetLanguage
        let languageName = CaptionTranslationAvailability.displayName(code)
        let engineName = request.backend.displayName
        let modelName = request.model ?? ""

        switch request.target {
        case .remotion(let id):
            return """
            Translate the Remotion composition “\(request.targetName)” (footage_id: \(id.uuidString)) into \(languageName) (BCP-47 code: "\(code)").

            Steps:
            1. Call `remotion_list_files` and `remotion_read_file` on the original source (omit `language`) to inspect every file under `src/`.
            2. Translate all user-visible text, headings, labels, and captions into natural, idiomatic \(languageName). Keep all animations, timings, exported constants (`COMPOSITION_WIDTH`, `COMPOSITION_HEIGHT`, `COMPOSITION_FPS`, `COMPOSITION_DURATION_IN_FRAMES`), imports, and `staticFile(...)` asset paths intact. Adjust typography or line-wrapping styles only if needed so \(languageName) fits cleanly without overflow.
            3. Save every modified source file using `remotion_write_file` or `remotion_edit_file` with `language: "\(code)"` so the original language remains untouched.
            4. Verify the translated layout with `remotion_take_screenshots(footage_id: "\(id.uuidString)", count: 3, language: "\(code)")` and fix any visual clipping or overlap.
            """

        case .narrative(let id):
            return """
            Translate the narration “\(request.targetName)” (footage_id: \(id.uuidString)) into \(languageName) (BCP-47 code: "\(code)") and synthesize audio for it.

            Steps:
            1. Call `footage_get(id: "\(id.uuidString)")` to read the speakers, scene description, notes, context, and paragraphs.
            2. Translate every paragraph's `content` into natural, spoken \(languageName), preserving the paragraph order, `id`, `speakerId`, `emotion`, and any inline delivery shortcodes (such as `@pause(...)` or `@emphasis(...)`) untouched. Also translate `sceneDescription`, `notes`, and `context` if non-empty.
            3. If the narration uses Azure TTS, check `podcast_list_speakers(backend: "Azure")` and supply appropriate \(languageName) speaker voices in `speakers` when saving the translation; for Gemini TTS, keep the existing speaker voices.
            4. Save the translated script with `podcast_set_translation(footage_id: "\(id.uuidString)", language: "\(code)", paragraphs: [...], activate: true)`.
            5. Call `narration_generate(footage_id: "\(id.uuidString)", language: "\(code)")` to generate the \(languageName) audio take. If audio synthesis fails due to account or voice settings, report the error clearly without deleting the saved translation.
            """

        case .caption(let id):
            return """
            Translate the captions “\(request.targetName)” (footage_id: \(id.uuidString)) into \(languageName) (BCP-47 code: "\(code)").

            Steps:
            1. Call `footage_get(id: "\(id.uuidString)")` to inspect glossary terms and metadata, then page through all captions with `caption_list_segments(footage_id: "\(id.uuidString)", offset: 0, limit: 200)`.
            2. Translate every caption segment accurately and concisely into natural \(languageName), preserving meaning, tone, and any `{{Term}}` glossary placeholders.
            3. Save all translated lines using `caption_set_translations(footage_id: "\(id.uuidString)", language: "\(code)", translations: [{index, text}, ...], activate: true, engine: "\(engineName)", model: "\(modelName)")`.
            """

        case .blender(let id):
            return """
            Translate the 3D film “\(request.targetName)” (footage_id: \(id.uuidString)) into \(languageName) (BCP-47 code: "\(code)").

            Steps:
            \(blenderSteps(id: id, code: code, languageName: languageName, engine: "\(engineName)", model: modelName))
            """

        case .sequence(let id):
            guard let sequence = try? context.fetch(FetchDescriptor<SequenceProject>(predicate: #Predicate { $0.id == id })).first else {
                return "Translate sequence \(id.uuidString) into \(languageName) (BCP-47: \"\(code)\") and register it via `sequence_set_language`."
            }
            let scope = request.sequenceScope
            var sections: [String] = []

            if scope.includeVideo {
                let remotions = sequence.referencedRemotionProjects(in: context)
                if !remotions.isEmpty {
                    let list = remotions.map { "- “\($0.name)” (footage_id: \($0.id.uuidString))" }.joined(separator: "\n")
                    sections.append("""
                    ### Video (Remotion clips)
                    Translate each Remotion clip below into \(languageName) (`language: "\(code)"`) using `remotion_list_files`, `remotion_read_file`, `remotion_write_file`/`remotion_edit_file` (with `language: "\(code)"`), and verify visually with `remotion_take_screenshots(language: "\(code)")`. Keep the original files untouched:
                    \(list)
                    """)
                }
                let films = sequence.referencedBlenderAssets(in: context)
                if !films.isEmpty {
                    let list = films.map { "- “\($0.name)” (footage_id: \($0.id.uuidString))" }.joined(separator: "\n")
                    sections.append("""
                    ### Video (3D films)
                    For each 3D film below, read its text objects with `blender_get_scene` (skip films without `kind: "text"` objects), translate every `text` into \(languageName) and save with `blender_set_translation(language: "\(code)", texts: [{id, text}, ...], engine: "\(engineName)", model: "\(modelName)")`. The app renders each language automatically:
                    \(list)
                    """)
                }
            }

            if scope.includeNarrative {
                let narratives = sequence.referencedNarrativeProjects(in: context)
                if !narratives.isEmpty {
                    let list = narratives.map { "- “\($0.name)” (footage_id: \($0.id.uuidString))" }.joined(separator: "\n")
                    sections.append("""
                    ### Narrative
                    For each narration below, read its script with `footage_get`, translate all paragraphs (preserving `id`, `speakerId`, `emotion`, and shortcodes) and scene/notes/context into spoken \(languageName), save with `podcast_set_translation(language: "\(code)")`, and synthesize its audio take with `narration_generate(language: "\(code)")`:
                    \(list)
                    """)
                }
            }

            if scope.includeCaption {
                let captions = sequence.referencedCaptionProjects(in: context)
                if !captions.isEmpty {
                    let list = captions.map { "- “\($0.name)” (footage_id: \($0.projectUUID.uuidString))" }.joined(separator: "\n")
                    sections.append("""
                    ### Captions
                    For each caption project below, read all segments via `caption_list_segments`, translate them into \(languageName) (preserving any `{{Term}}` placeholders), and save via `caption_set_translations(language: "\(code)", translations: [...], engine: "\(engineName)", model: "\(modelName)")`:
                    \(list)
                    """)
                }
            }

            let scopeSummary = scope.summaryParts.joined(separator: ", ")
            let body = sections.isEmpty
                ? "No matching clips were found for the selected categories (\(scopeSummary)). Register the language on the sequence anyway."
                : sections.joined(separator: "\n\n")

            return """
            Translate sequence “\(sequence.name)” (sequence_id: \(sequence.id.uuidString)) into \(languageName) (BCP-47 code: "\(code)").
            Selected components to translate: \(scopeSummary). Do NOT translate unselected components.

            \(body)

            ### Final Step
            Call `sequence_set_language(sequence_id: "\(sequence.id.uuidString)", language: "\(code)", activate: true)` so the sequence registers and switches to \(languageName).
            """
        }
    }

    private static func blenderSteps(id: UUID, code: String, languageName: String, engine: String, model: String) -> String {
        """
        1. Call `blender_get_scene(footage_id: "\(id.uuidString)")`. Text objects have `kind: "text"` and a `text` field. If there are none, stop and report that this 3D film has no text to translate.
        2. Translate each text object's `text` into natural, concise \(languageName). Keep line breaks, and keep brand names, numbers and code unchanged. Keep each line about as long as the original so it fits the camera framing.
        3. Save every translated text object with `blender_set_translation(footage_id: "\(id.uuidString)", language: "\(code)", texts: [{id, text}, ...], activate: true, engine: "\(engine)", model: "\(model)")`. Do not change the scene itself: the app renders the \(languageName) version automatically.
        """
    }

    private static func agentDisplayLabel(for request: Request) -> String {
        #if os(macOS)
        if request.backend == .acp, let client = request.acpClient {
            if let model = request.model, !model.isEmpty {
                return "\(client.name) · \(model)"
            }
            return client.name
        }
        #endif
        if let model = request.model, !model.isEmpty {
            let name = AgentModelCatalog.shared.displayName(for: model, backend: request.backend)
            return "\(request.backend.engineLabel) · \(name)"
        }
        return request.backend.engineLabel
    }
}
