import Foundation
import SwiftData

/// Local (MLX) generation. Reached from `VideoGenerationService.generate`
/// when a project's location is `.local`, so the inspector, MCP and the
/// marketplace all share it.
///
/// Never touches the cloud `pendingJob*` fields, never calls the backend and
/// never falls back to cloud generation on failure.
extension VideoGenerationService {
    static func generateLocally(
        project: VideoGenProject,
        context: ModelContext,
        restartFrom record: LocalRenderRecord? = nil,
        onProgress: VideoProgressHandler? = nil
    ) async throws -> GeneratedVideo {
        let queue = LocalVideoGenerationQueue.shared
        let manager = LocalVideoModelManager.shared
        let storage = ProjectStorage.forContainer(context.container)

        // A previous attempt that imported a file but failed to save its take
        // leaves the file behind; adopt nothing, just remove it.
        if let stale = project.localRenderRecord {
            discardOrphan(stale, project: project, storage: storage)
        }

        let requestedID = record?.modelID ?? project.localModelID
        if (requestedID.hasPrefix("hf-") || requestedID.hasPrefix("local-")),
           LocalVideoModelCatalog.model(id: requestedID) == nil {
            throw LocalVideoGenError.modelNotReady(requestedID)
        }
        LocalVideoSettings.clamp(project)
        let prompt = (record?.prompt ?? project.prompt).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { throw VideoGenError.missingConfig }

        let model = LocalVideoModelCatalog.resolved(id: record?.modelID ?? project.localModelID)
        if let issue = manager.compatibilityIssue(for: model) { throw LocalVideoGenError.unsupportedMac(issue) }
        if manager.configuringID != nil { throw LocalModelDownloadError.modelInUse }
        if manager.setupRequired(model) {
            throw LocalVideoGenError.workerFailed(String(localized: "Finish local video setup in Settings → Models before rendering."))
        }
        guard let installation = manager.readyInstallation(for: model) else {
            throw LocalVideoGenError.modelNotReady(model.displayName)
        }
        let imagePath = model.pythonRuntime?.acceptsImage == true ? (record == nil ? project.localImagePath : record?.imagePath) : nil
        let motionPath = model.pythonRuntime?.needsMotion == true ? (record == nil ? project.localMotionPath : record?.motionPath) : nil
        let image = try localInput(imagePath, required: model.pythonRuntime?.requiresImage == true, storage: storage)
        let motion = try localInput(motionPath, required: model.pythonRuntime?.needsMotion == true, storage: storage)
        let preset = model.preset(id: record?.presetID ?? project.localPresetID) ?? model.defaultPreset
        try checkMemory(for: preset, model: model, hardware: manager.hardware)

        let steps = min(max(record?.steps ?? project.localSampleSteps, model.stepRange.lowerBound), model.stepRange.upperBound)
        let seed = record?.seed ?? (project.localUseSeed ? project.localSeed : Int.random(in: 0...Int(Int32.max)))
        let jobID = UUID().uuidString
        #if FILM_CORE
        let documentID: UUID? = nil
        #else
        let documentID = ProjectDocumentController.shared.document(forContainer: context.container)?.id
        #endif

        // Written before the worker starts: a quit, a closed film or a crash
        // from here on leaves enough behind to restart with the same settings.
        var pending = LocalRenderRecord(jobID: jobID, prompt: prompt, modelID: model.id,
                                        modelRevision: installation.revision, presetID: preset.id,
                                        steps: steps, seed: seed, startedAt: Date(), imagePath: imagePath, motionPath: motionPath)
        project.localRenderRecord = pending
        project.updatedAt = Date()
        try? context.save()

        let job = LocalRenderJob(jobID: jobID, documentID: documentID, videoProjectID: project.id,
                                 projectName: project.name, model: model, installation: installation,
                                 preset: preset, prompt: prompt, steps: steps, seed: UInt64(seed), image: image, motion: motion)

        do {
            return try await queue.perform(job) { ticket in
                onProgress?(.processing(percent: nil, elapsedSeconds: 0))
                let frames = try await ticket.renderFrames()
                try ticket.checkStillWanted()

                ticket.setStage(.encoding)
                let mp4 = ticket.jobDirectory.appendingPathComponent("\(jobID).mp4")
                try await LocalVideoEncoder.encode(frames, to: mp4)
                try await LocalVideoEncoder.validate(mp4, expecting: .init(
                    width: frames.width, height: frames.height, fps: frames.fps, frames: frames.count))
                try ticket.checkStillWanted()
                guard project.modelContext != nil, !project.isDeleted else {
                    throw LocalVideoGenError.destinationGone
                }

                ticket.setStage(.saving)
                onProgress?(.saving)
                return try await saveTake(from: mp4, record: &pending, project: project, context: context,
                                          storage: storage, model: model)
            }
        } catch {
            handleLocalFailure(error, record: pending, project: project, context: context)
            throw error
        }
    }

    /// Restarts an interrupted local render with the settings it was started
    /// with. A fresh render: nothing is resumed mid-way.
    static func restartLocal(project: VideoGenProject, context: ModelContext,
                             onProgress: VideoProgressHandler? = nil) async throws -> GeneratedVideo {
        #if !FILM_CORE
        if let remote = RemoteGeneration(context) {
            return try await remote.video(project, restart: true, onProgress: onProgress)
        }
        #endif
        let record = project.localRenderRecord
        return try await generateLocally(project: project, context: context, restartFrom: record, onProgress: onProgress)
    }

    /// Forgets an interrupted local render without restarting it.
    static func discardLocalRecord(_ project: VideoGenProject, context: ModelContext) {
        if let record = project.localRenderRecord {
            discardOrphan(record, project: project, storage: ProjectStorage.forContainer(context.container))
        }
        project.localRenderRecord = nil
        project.updatedAt = Date()
        try? context.save()
    }

    // MARK: - Steps

    static func localInput(_ path: String?, required: Bool, storage: ProjectStorage) throws -> URL? {
        if path == nil && !required { return nil }
        let base = storage.packageURL.resolvingSymlinksInPath()
        let media = base.appending(path: "Media").path + "/"
        guard let path, path.hasPrefix("Media/") else {
            throw LocalVideoGenError.workerFailed(String(localized: "Select the required image or driving video."))
        }
        let url = storage.absoluteURL(for: path).standardizedFileURL.resolvingSymlinksInPath()
        guard url.path.hasPrefix(media), url.path == base.appending(path: path).path, (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else {
            throw LocalVideoGenError.workerFailed(String(localized: "The source file is missing from this film. Choose it again."))
        }
        return url
    }

    private static func checkMemory(for preset: LocalVideoPreset, model: LocalVideoModelDescriptor,
                                    hardware: LocalVideoHardware) throws {
        // Leave room for macOS and the editor itself.
        let budget = Double(hardware.physicalMemoryGB) - 4
        guard preset.estimatedPeakMemoryGB > budget else { return }
        let smaller = model.presets
            .filter { $0.estimatedPeakMemoryGB <= budget }
            .max { $0.frames < $1.frames }
        throw LocalVideoGenError.insufficientMemory(required: preset.estimatedPeakMemoryGB + 4,
                                                    available: hardware.physicalMemoryGB,
                                                    suggestion: smaller?.displayName)
    }

    /// Imports the MP4 and saves the take. Reports success only after the
    /// store accepted it; on failure the imported files are removed so a retry
    /// cannot leave a duplicate.
    private static func saveTake(from mp4: URL, record: inout LocalRenderRecord, project: VideoGenProject,
                                 context: ModelContext, storage: ProjectStorage,
                                 model: LocalVideoModelDescriptor) async throws -> GeneratedVideo {
        // A take for this job already exists (an earlier save landed after
        // all): return it rather than inserting a second one.
        if let existing = project.generatedFiles.first(where: { $0.localJobID == record.jobID }) {
            project.localRenderRecord = nil
            try? context.save()
            return existing
        }

        let relativePath = try storage.importVideo(movingFrom: mp4, fileExtension: "mp4")
        record.importedVideoPath = relativePath
        project.localRenderRecord = record
        let videoURL = storage.absoluteURL(for: relativePath)
        let thumbnailPath = await VideoThumbnailer.generate(for: videoURL, storage: storage)
        record.importedThumbnailPath = thumbnailPath
        project.localRenderRecord = record
        let probed = await VideoThumbnailer.probe(url: videoURL)

        let generated = GeneratedVideo(
            videoFilePath: relativePath,
            thumbnailFilePath: thumbnailPath,
            prompt: record.prompt,
            modelID: model.id,
            providerName: model.pythonRuntime?.isDiffusers == true ? "diffusers" : "mlx",
            durationSeconds: probed?.duration ?? 0,
            width: probed?.width ?? 0,
            height: probed?.height ?? 0,
            project: project
        )
        generated.generationLocation = VideoGenerationLocation.local.rawValue
        generated.localJobID = record.jobID
        if let id = FlowcyRequest.takeID { generated.id = id }
        context.insert(generated)
        project.localRenderRecord = nil
        project.updatedAt = Date()
        do {
            try context.save()
        } catch {
            context.delete(generated)
            storage.deleteFile(at: relativePath)
            if let thumbnailPath { storage.deleteFile(at: thumbnailPath) }
            record.importedVideoPath = nil
            record.importedThumbnailPath = nil
            record.failureMessage = error.localizedDescription
            project.localRenderRecord = record
            try? context.save()
            throw LocalVideoGenError.saveFailed(error.localizedDescription)
        }
        return generated
    }

    /// Keeps or clears the restart record depending on why the render ended.
    private static func handleLocalFailure(_ error: Error, record: LocalRenderRecord, project: VideoGenProject,
                                           context: ModelContext) {
        guard project.modelContext != nil, !project.isDeleted else { return }
        switch error {
        case is CancellationError:
            // The user cancelled: nothing to restart.
            project.localRenderRecord = nil
        case LocalVideoGenError.destinationGone:
            // The film is closing: keep the settings for Restart on reopen.
            var kept = record
            kept.failureMessage = nil
            project.localRenderRecord = kept
        case LocalVideoGenError.busy:
            // Never started; don't leave a record suggesting otherwise.
            project.localRenderRecord = nil
        case LocalVideoGenError.saveFailed:
            return // saveTake already recorded what it needs.
        default:
            var failed = project.localRenderRecord ?? record
            failed.failureMessage = error.localizedDescription
            project.localRenderRecord = failed
        }
        project.updatedAt = Date()
        try? context.save()
    }

    /// Removes a file imported by an attempt whose take never saved.
    private static func discardOrphan(_ record: LocalRenderRecord, project: VideoGenProject, storage: ProjectStorage) {
        guard let path = record.importedVideoPath,
              !project.generatedFiles.contains(where: { $0.videoFilePath == path }) else { return }
        storage.deleteFile(at: path)
        if let thumb = record.importedThumbnailPath { storage.deleteFile(at: thumb) }
    }
}
