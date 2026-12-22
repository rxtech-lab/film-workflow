import Foundation
import FilmCoreProtocol
import SwiftData

/// The model context in an editor is a local projection. Use its container
/// only to identify the film and resolve the take after accepting the snapshot.
@MainActor
struct RemoteGeneration {
    private let session: any FilmDocumentSession
    private let context: ModelContext

    init?(_ context: ModelContext) {
        guard let session = ProjectStorage.forContainer(context.container).session else { return nil }
        self.session = session
        self.context = context
    }

    func take<T: PersistentModel>(_ method: String, id: UUID, model: String = "", language: String = "",
                                  restartLocal: Bool = false, requestID: String = UUID().uuidString,
                                  type: T.Type, key: KeyPath<T, UUID>,
                                  progress: @escaping @MainActor (Double) -> Void = { _ in }) async throws -> T {
        let stop = session.observeJob(footageID: id, onProgress: progress)
        defer { stop() }
        var params: [String: JSONValue] = ["footageID": .string(id.uuidString)]
        if method != "generate.resume" { params["idempotencyKey"] = .string(requestID) }
        if !model.isEmpty { params["model"] = .string(model) }
        if !language.isEmpty { params["language"] = .string(language) }
        if restartLocal { params["restartLocal"] = .bool(true) }
        let result = try await session.call(method, params: params)
        guard let raw = result["takeID"]?.string, let takeID = UUID(uuidString: raw),
              let take = try context.fetch(FetchDescriptor<T>()).first(where: { $0[keyPath: key] == takeID })
        else { throw RPCError(-32015, "The generated take was not found in the updated film.") }
        return take
    }

    func video(_ project: VideoGenProject, resume: Bool = false, restart: Bool = false,
               onProgress: VideoProgressHandler?) async throws -> GeneratedVideo {
        if !resume, restart || project.generationLocationEnum == .local {
            let queue = LocalVideoGenerationQueue.shared
            let record = restart ? project.localRenderRecord : nil
            let model = LocalVideoModelCatalog.resolved(id: record?.modelID ?? project.localModelID)
            let preset = model.preset(id: record?.presetID ?? project.localPresetID) ?? model.defaultPreset
            let document = ProjectDocumentController.shared.document(forContainer: context.container)
            let render = ActiveLocalRender(id: UUID().uuidString, documentID: document?.id,
                videoProjectID: project.id, projectName: project.name, modelID: model.id,
                prompt: record?.prompt ?? project.prompt, totalFrames: preset.frames, startedAt: Date(),
                totalSteps: record?.steps ?? project.localSampleSteps,
                previewsEnabled: model.pythonRuntime == nil && !queue.memoryPressureElevated)
            return try await queue.performRemote(render) {
                try await self.take("generate.video", id: project.id, restartLocal: restart, requestID: render.id,
                                    type: GeneratedVideo.self, key: \.id) { fraction in
                    onProgress?(.processing(percent: fraction * 100, elapsedSeconds: Int(render.elapsed)))
                }
            }
        }
        let start = Date()
        return try await take(resume ? "generate.resume" : "generate.video", id: project.id,
                              restartLocal: restart, type: GeneratedVideo.self, key: \.id) { fraction in
            onProgress?(.processing(percent: fraction * 100, elapsedSeconds: Int(Date().timeIntervalSince(start))))
        }
    }

    func transcribe(_ project: CaptionProject, config: AppConfig,
                    onProgress: (@MainActor @Sendable (CaptionProgress) -> Void)?) async throws -> Int {
        let settings = CaptionSettings.shared
        let provider = project.providerOverride ?? (project.isNarrativeSourced ? settings.narrativeProvider : settings.defaultProvider)
        let options = CaptionTranscriptionService.options(for: provider, config: config, settings: settings, project: project)
        let stop = session.observeJob(footageID: project.projectUUID) { fraction in
            onProgress?(.transcribing(chunk: 1, totalChunks: 1, fraction: fraction))
        }
        defer { stop() }
        var params: [String: JSONValue] = [
            "idempotencyKey": .string(UUID().uuidString),
            "footageID": .string(project.projectUUID.uuidString), "model": .string(options.model),
            "provider": .string(provider.rawValue), "language": .string(project.languageHint),
            "maxRunes": .int(CaptionTranscriptionService.cueBuildingLimit(settings: settings)),
            "termsHint": .string(options.termsHint),
            "minConfidence": .number(settings.narrativeAlignmentMinConfidence)
        ]
        if let fallback = settings.timingFallbackProvider, fallback != provider {
            let alternative = CaptionTranscriptionService.options(
                for: fallback, config: config, settings: settings, project: project)
            params["fallbackProvider"] = .string(fallback.rawValue)
            params["fallbackModel"] = .string(alternative.model)
        }
        let result = try await session.call("caption.transcribe", params: params)
        guard let count = result["segmentCount"]?.int else { throw RPCError.incompatible }
        // The agent chosen for AI line breaks belongs to the desktop. Start
        // from the durable transcript so interrupting refinement never loses
        // the paid transcription or creates an extra transcript version.
        guard settings.splitMode == .ai,
              let versionID = result["versionID"]?.string.flatMap(UUID.init(uuidString:)),
              project.activeVersionID == versionID else { return count }
        let originals = project.orderedSegments.compactMap { Self.refinableCue($0) }
        let refined = await CaptionTranscriptionService.refineSplits(
            originals, settings: settings, project: project, config: config, onProgress: onProgress)
        try Task.checkCancellation()
        return try Self.applySplits(refined, to: originals, versionID: versionID, project: project, context: context)
    }

    static func refinableCue(_ segment: CaptionSegment) -> CaptionCue? {
        guard !segment.isUserEdited, segment.translations.isEmpty else { return nil }
        var cue = CaptionCue(speaker: segment.providerSpeakerNumber, speakerId: segment.speakerId,
            startMs: segment.startMs, endMs: segment.endMs, text: segment.text, words: segment.words,
            isEstimatedTiming: segment.isEstimatedTiming, locale: segment.locale, confidence: segment.confidence)
        cue.originSegmentID = segment.uuid
        return cue
    }

    static func applySplits(_ refined: [CaptionCue], to originals: [CaptionCue], versionID: UUID,
                            project: CaptionProject, context: ModelContext) throws -> Int {
        guard project.modelContext != nil, !project.isDeleted, project.activeVersionID == versionID,
              let versionIndex = project.versions.firstIndex(where: { $0.id == versionID })
        else { throw RPCError(-32015, "caption.conflict") }
        let pieces = Dictionary(grouping: refined, by: \.originSegmentID)
        let current = Dictionary(uniqueKeysWithValues: project.orderedSegments.map { ($0.uuid, $0) })
        var changed = false
        for original in originals {
            guard let id = original.originSegmentID, let split = pieces[id], split.count > 1,
                  let row = current[id], refinableCue(row) == original else { continue }
            for (index, part) in split.enumerated() {
                if index == 0 {
                    row.startMs = part.startMs
                    row.endMs = part.endMs
                    row.isEstimatedTiming = part.isEstimatedTiming
                    row.text = part.text
                    row.words = part.words
                } else {
                    let extra = CaptionSegment(orderIndex: row.orderIndex + index, startMs: part.startMs,
                        endMs: part.endMs, text: part.text, speakerId: part.speakerId,
                        providerSpeakerNumber: part.speaker, locale: part.locale, confidence: part.confidence,
                        isEstimatedTiming: part.isEstimatedTiming, words: part.words)
                    extra.versionID = versionID
                    extra.project = project
                    context.insert(extra)
                }
            }
            changed = true
        }
        if changed {
            project.reindexSegments()
            project.versions[versionIndex].segmentCount = project.activeSegmentCount
            project.updatedAt = Date()
            try context.save()
        }
        return project.activeSegmentCount
    }
}
