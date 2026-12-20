import Foundation
import SwiftData

/// One "generate" tool per generator kind. Each runs the same flow the
/// inspector's Generate button runs and keeps the result as a new take on the
/// item, so the library, the viewer and the timeline see it immediately.
@MainActor
enum MCPGenerateHandlers {
    static let descriptors: [MCPToolDescriptor] = [
        MCPToolDescriptor(
            name: "narration_generate",
            description: "Speak a narration item's paragraphs with its speakers' voices (Gemini or Azure TTS, per the item's provider) and keep the audio and transcript as a new take. Pass `language` (BCP-47, e.g. 'zh-Hans') to synthesize a saved translation saved via podcast_set_translation; omit for the original script.",
            inputSchema: [
                "type": "object",
                "properties": [
                    "footage_id": ["type": "string", "description": "A narration item's id."] as [String: Any],
                    "language": ["type": "string", "description": "Optional BCP-47 language code to synthesize a translated variant. Omit or empty for the original script."] as [String: Any]
                ],
                "required": ["footage_id"]
            ]
        ),
        MCPToolDescriptor(
            name: "music_generate",
            description: "Generate a music item's track (Lyria) from its prompt, genre, structure and lyrics settings, and keep it as a new take.",
            inputSchema: [
                "type": "object",
                "properties": [
                    "footage_id": ["type": "string", "description": "A music item's id."] as [String: Any]
                ],
                "required": ["footage_id"]
            ]
        ),
        MCPToolDescriptor(
            name: "image_generate",
            description: "Generate an image item's picture with its configured provider, model and prompt, and keep it as a new take.",
            inputSchema: [
                "type": "object",
                "properties": [
                    "footage_id": ["type": "string", "description": "An image item's id."] as [String: Any]
                ],
                "required": ["footage_id"]
            ]
        ),
        MCPToolDescriptor(
            name: "video_generate",
            description: "Generate a video item's clip at its configured generationLocation, and keep it as a new take. cloud: Flowcy with the configured model; blocks for several minutes; if the call times out the job keeps running, so check video_job_status and collect it with video_resume rather than generating again. local: renders on this Mac with the installed MLX model (localModelId, localPresetId, localSampleSteps, localSeed); uses no cloud credits; can take an hour or more; only one local render runs at a time across the app, and a request while one is running fails and names the active item. A failed local render is never retried in the cloud.",
            inputSchema: [
                "type": "object",
                "properties": [
                    "footage_id": ["type": "string", "description": "A video item's id."] as [String: Any]
                ],
                "required": ["footage_id"]
            ]
        ),
        MCPToolDescriptor(
            name: "video_job_status",
            description: "A video item's generation state without waiting: `cloud` (a job still running with the provider, resumable with video_resume), `local` (a render running on this Mac with stage, step and timing, or an interrupted local render that video_generate restarts), and `generationLocation`. Top-level pending/stale/pendingJobId describe the cloud job only.",
            inputSchema: [
                "type": "object",
                "properties": [
                    "footage_id": ["type": "string", "description": "A video item's id."] as [String: Any]
                ],
                "required": ["footage_id"]
            ]
        ),
        MCPToolDescriptor(
            name: "video_resume",
            description: "Wait for a video item's already-submitted cloud generation and keep the result as a new take. Use after video_generate timed out. Never starts a new generation, so it cannot bill twice. Cloud jobs only: local renders cannot be resumed.",
            inputSchema: [
                "type": "object",
                "properties": [
                    "footage_id": ["type": "string", "description": "A video item's id."] as [String: Any]
                ],
                "required": ["footage_id"]
            ]
        )
    ]

    static let toolNames: Set<String> = Set(descriptors.map(\.name))

    static func canHandle(_ name: String) -> Bool { toolNames.contains(name) }

    static func handle(
        name: String,
        arguments: [String: Any],
        context: ModelContext
    ) async throws -> [String: Any] {
        guard let footageID = arguments["footage_id"] as? String else {
            throw MCPToolError.invalidArguments("missing footage_id")
        }
        let config: AppConfig
        do {
            config = try AppConfig.loadFromKeychain()
        } catch {
            throw MCPToolError.underlying(error)
        }

        switch name {
        case "narration_generate":
            let project = try MCPLibraryHandlers.fetchNarration(id: footageID, context: context)
            let language: String
            if let rawLang = arguments["language"] as? String, !rawLang.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                do {
                    language = try CaptionLanguage.normalized(rawLang)
                } catch {
                    throw MCPToolError.invalidArguments("invalid language code: \(rawLang)")
                }
            } else {
                language = ""
            }
            let generated = try await NarrativeGenerationService.generate(
                project: project, language: language, context: context, config: config
            )
            try context.save()
            return MCPToolRegistry.jsonResult([
                "ok": true,
                "sourceId": DocumentMediaResolver.sourceID(.narration, generated.id),
                "language": generated.languageCode,
                "audioPath": generated.audioFilePath,
                "transcript": generated.transcriptText,
                "provider": generated.providerName,
                "durationSeconds": generated.durationSeconds
            ] as [String: Any])
        case "music_generate":
            let project = try MCPLibraryHandlers.fetchMusic(id: footageID, context: context)
            let generated = try await MusicGenerationService.generate(
                project: project, context: context, config: config
            )
            try context.save()
            return MCPToolRegistry.jsonResult([
                "ok": true,
                "sourceId": DocumentMediaResolver.sourceID(.music, generated.id),
                "audioPath": generated.audioFilePath,
                "lyrics": generated.lyricsText as Any,
                "durationSeconds": generated.durationSeconds
            ] as [String: Any])
        case "image_generate":
            let project = try MCPLibraryHandlers.fetchImage(id: footageID, context: context)
            let generated = try await ImageGenerationService.generate(
                project: project, context: context, config: config
            )
            try context.save()
            return MCPToolRegistry.jsonResult([
                "ok": true,
                "sourceId": DocumentMediaResolver.sourceID(.image, generated.id),
                "imagePath": generated.imageFilePath,
                "prompt": generated.prompt
            ] as [String: Any])
        case "video_generate":
            let project = try MCPLibraryHandlers.fetchVideo(id: footageID, context: context)
            let generated = try await VideoGenerationService.generate(
                project: project, context: context, config: config
            )
            try context.save()
            return MCPToolRegistry.jsonResult(videoResult(generated))
        case "video_job_status":
            let project = try MCPLibraryHandlers.fetchVideo(id: footageID, context: context)
            let iso = ISO8601DateFormatter()
            let cloud: [String: Any] = [
                "pending": project.hasPendingJob,
                "stale": project.pendingJobIsStale,
                "pendingJobId": project.pendingJobID as Any,
                "provider": project.pendingJobProvider as Any,
                "startedAt": project.pendingJobStartedAt.map { iso.string(from: $0) } as Any
            ]
            return MCPToolRegistry.jsonResult([
                "ok": true,
                "generationLocation": project.generationLocation,
                // Kept at the top level for agents written before local generation.
                "pending": project.hasPendingJob,
                "stale": project.pendingJobIsStale,
                "pendingJobId": project.pendingJobID as Any,
                "startedAt": project.pendingJobStartedAt.map { iso.string(from: $0) } as Any,
                "cloud": cloud,
                "local": localStatus(project)
            ] as [String: Any])
        case "video_resume":
            let project = try MCPLibraryHandlers.fetchVideo(id: footageID, context: context)
            guard let generated = try await VideoGenerationService.resume(
                project: project, context: context, config: config
            ) else {
                return MCPToolRegistry.jsonResult([
                    "ok": false,
                    "error": "No generation is pending for this item."
                ] as [String: Any])
            }
            try context.save()
            return MCPToolRegistry.jsonResult(videoResult(generated))
        default:
            throw MCPToolError.invalidArguments("unrecognized: \(name)")
        }
    }

    static func localStatus(_ project: VideoGenProject) -> [String: Any] {
        let queue = LocalVideoGenerationQueue.shared
        var status: [String: Any] = ["running": false]
        if let render = queue.render(for: project.id) {
            status["running"] = true
            status["jobId"] = render.id
            status["stage"] = render.stage.rawValue
            status["stageTitle"] = render.stage.title
            status["step"] = render.step
            status["totalSteps"] = render.totalSteps
            status["elapsedSeconds"] = Int(render.elapsed)
            status["estimatedRemainingSeconds"] = render.estimatedRemaining.map { Int($0) } as Any
            status["cancelling"] = render.isCancelling
        } else if let other = queue.active {
            status["otherRenderActive"] = ["footageId": other.videoProjectID.uuidString, "name": other.projectName] as [String: Any]
        }
        if let record = project.localRenderRecord, queue.render(for: project.id) == nil {
            status["interrupted"] = [
                "jobId": record.jobID,
                "prompt": record.prompt,
                "modelId": record.modelID,
                "modelRevision": record.modelRevision,
                "presetId": record.presetID,
                "steps": record.steps,
                "seed": record.seed,
                "startedAt": ISO8601DateFormatter().string(from: record.startedAt),
                "failure": record.failureMessage as Any
            ] as [String: Any]
        }
        return status
    }

    private static func videoResult(_ generated: GeneratedVideo) -> [String: Any] {
        [
            "ok": true,
            "sourceId": DocumentMediaResolver.sourceID(.video, generated.id),
            "videoPath": generated.videoFilePath,
            "thumbnailPath": generated.thumbnailFilePath as Any,
            "prompt": generated.prompt,
            "model": generated.modelID,
            "generationLocation": generated.generationLocation,
            "durationSeconds": generated.durationSeconds,
            "width": generated.width,
            "height": generated.height
        ] as [String: Any]
    }
}
