import Foundation
import SwiftData

/// The one place video generation happens, shared by the Video tab and the MCP
/// `video_generate` tool.
///
/// Split into submit and wait because a video job is expensive and slow: the
/// provider's handle is written to the store the instant it is issued, so
/// cancelling, crashing, or quitting costs the user nothing but time. Anything
/// that abandons the wait leaves `pendingJob*` in place for `resume` to pick up;
/// only success and a hard provider failure clear it.
@MainActor
enum VideoGenerationService {
    @discardableResult
    static func generate(
        project: VideoGenProject,
        context: ModelContext,
        config: AppConfig,
        onProgress: VideoProgressHandler? = nil
    ) async throws -> GeneratedVideo {
        #if !FILM_CORE
        if let remote = RemoteGeneration(context) {
            return try await remote.video(project, onProgress: onProgress)
        }
        #endif
        // Routed before any cloud code runs: a local render makes no backend
        // request, needs no subscription and leaves a pending cloud job alone.
        if project.generationLocationEnum == .local {
            return try await generateLocally(project: project, context: context, onProgress: onProgress)
        }
        let job = try await start(project: project, context: context, config: config, onProgress: onProgress)
        return try await finish(job: job, project: project, context: context, config: config, onProgress: onProgress)
    }

    /// Reconnects to a cloud job a previous run submitted. Returns nil when the
    /// project has nothing pending. Cloud only: interrupted local renders are
    /// restarted with `restartLocal`, never resumed here.
    @discardableResult
    static func resume(
        project: VideoGenProject,
        context: ModelContext,
        config: AppConfig,
        onProgress: VideoProgressHandler? = nil
    ) async throws -> GeneratedVideo? {
        guard let id = project.pendingJobID, !id.isEmpty else { return nil }
        #if !FILM_CORE
        if let remote = RemoteGeneration(context) {
            return try await remote.video(project, resume: true, onProgress: onProgress)
        }
        #endif
        // A job submitted by a bring-your-own-key build is a Google operation
        // name, and the server knows nothing about it. Nothing can be
        // recovered, so stop offering to resume it.
        guard !id.hasPrefix("models/") else {
            project.clearPendingJob()
            project.updatedAt = Date()
            try? context.save()
            throw VideoGenError.legacyJob
        }
        // Builds that predate `pendingJobProvider` only ever submitted to
        // Google, so a missing value still means Google. An unrecognised value
        // is refused rather than polled against the wrong endpoint.
        let provider: VideoProvider
        if let stored = project.pendingJobProvider, !stored.isEmpty {
            guard let known = VideoProvider(rawValue: stored) else { throw VideoGenError.unsupportedPendingProvider(stored) }
            provider = known
        } else {
            provider = .google
        }
        let job = VideoGenJob(id: id, provider: provider)
        return try await finish(job: job, project: project, context: context, config: config, onProgress: onProgress)
    }

    /// Forgets a pending job without waiting for it. The provider may still
    /// finish and bill it; this only stops the app from tracking it.
    static func abandonPendingJob(_ project: VideoGenProject, context: ModelContext) {
        project.clearPendingJob()
        project.updatedAt = Date()
        try? context.save()
    }

    // MARK: - Phases

    private static func start(
        project: VideoGenProject,
        context: ModelContext,
        config: AppConfig,
        onProgress: VideoProgressHandler?
    ) async throws -> VideoGenJob {
        let storage = ProjectStorage.forContainer(context.container)
        onProgress?(.submitting)

        guard !project.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw VideoGenError.missingConfig
        }

        try AIRoute.requireSubscription()

        let selectedModel = FlowcyRequest.model ?? project.googleModel
        let prompt = project.prompt
        guard !selectedModel.isEmpty else {
            throw VideoGenError.missingConfig
        }
        let family = VeoModelFamily.from(selectedModel)
        let job = try await BackendVideoClient.start(
            prompt: project.prompt,
            negativePrompt: project.negativePrompt,
            model: selectedModel,
            aspectRatio: project.googleAspectRatioEnum,
            resolution: project.googleResolutionEnum,
            duration: project.googleDurationEnum,
            personGeneration: project.googlePersonGenerationEnum,
            numberOfVideos: project.googleNumberOfVideos,
            generateAudio: project.googleGenerateAudio,
            seed: project.useSeed ? project.seed : nil,
            firstFrame: project.googleFirstFrameImagePath.flatMap { VideoInputImage(relativePath: $0, storage: storage) },
            lastFrame: project.googleLastFrameImagePath.flatMap { VideoInputImage(relativePath: $0, storage: storage) },
            referenceImages: family.supportsReferenceImages
                ? project.googleReferenceImagePaths.compactMap { VideoInputImage(relativePath: $0, storage: storage) }
                : [],
            // Scoped to the project so a retried submit re-attaches to the
            // credit hold the first attempt took out.
            idempotencyKey: FlowcyRequest.key ?? "video:\(project.id.uuidString):\(UUID().uuidString)",
            onProgress: onProgress
        )

        // Persisted before anything blocks: from here on the job survives a
        // quit, and resuming it is free where re-submitting would not be.
        project.pendingJobID = job.id
        project.pendingJobProvider = job.provider.rawValue
        project.provider = job.provider.rawValue
        project.pendingJobModel = selectedModel
        project.pendingJobPrompt = prompt
        project.pendingJobStartedAt = Date()
        project.updatedAt = Date()
        try context.save()
        try FlowcyRequest.videoStarted?(job.id)

        return job
    }

    private static func finish(
        job: VideoGenJob,
        project: VideoGenProject,
        context: ModelContext,
        config: AppConfig,
        onProgress: VideoProgressHandler?
    ) async throws -> GeneratedVideo {
        let startedAt = project.pendingJobStartedAt ?? Date()
        let prompt = project.pendingJobPrompt ?? project.prompt
        let model = project.pendingJobModel ?? project.googleModel

        let result: VideoGenResult
        do {
            result = try await BackendVideoClient.awaitCompletion(
                handle: job,
                startedAt: startedAt,
                onProgress: onProgress
            )
        } catch let error as VideoGenError {
            // The provider said no — the job will never produce anything, so
            // stop offering to resume it. A timeout is deliberately not in this
            // list: that job is still running.
            switch error {
            case .jobFailed, .noVideoInResponse:
                project.clearPendingJob()
                try? context.save()
            default:
                break
            }
            throw error
        }

        onProgress?(.saving)

        let storage = ProjectStorage.forContainer(context.container)
        let relativePath = try storage.importVideo(
            movingFrom: result.fileURL,
            fileExtension: result.fileExtension
        )
        let videoURL = storage.absoluteURL(for: relativePath)

        let thumbnailPath = await VideoThumbnailer.generate(for: videoURL, storage: storage)
        let probed = await VideoThumbnailer.probe(url: videoURL)

        let generated = GeneratedVideo(
            videoFilePath: relativePath,
            thumbnailFilePath: thumbnailPath,
            prompt: prompt,
            modelID: model,
            providerName: job.provider.rawValue,
            durationSeconds: probed?.duration ?? 0,
            width: probed?.width ?? 0,
            height: probed?.height ?? 0,
            project: project
        )
        if let id = FlowcyRequest.takeID { generated.id = id }
        context.insert(generated)

        project.clearPendingJob()
        project.updatedAt = Date()
        try context.save()

        return generated
    }

}
