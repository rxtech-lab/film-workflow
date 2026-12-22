import Foundation
import SwiftData

@Model
final class VideoGenProject: GroupableProject {
    /// Stable identity for MCP, agent targets and timeline references.
    /// A `PersistentIdentifier` is neither stable across launches nor
    /// representable in a scene payload.
    var id: UUID = UUID()

    var name: String
    var createdAt: Date
    var updatedAt: Date
    var groupID: UUID?

    var provider: String = VideoProvider.flowcy.rawValue
    var prompt: String = ""
    /// Google only — the OpenAI-compatible video API has no equivalent field.
    var negativePrompt: String = ""
    var useSeed: Bool = false
    var seed: Int = 0

    // MARK: - Google / Veo parameters

    var googleModel: String = ""
    var googleAspectRatio: String = VideoAspectRatio.r16x9.rawValue
    var googleResolution: String = VideoResolution.r720p.rawValue
    var googleDuration: String = VideoDuration.s8.rawValue
    var googlePersonGeneration: String = VideoPersonGeneration.allowAll.rawValue
    var googleNumberOfVideos: Int = 1
    var googleGenerateAudio: Bool = true
    /// Relative `images/…` paths, same convention as `GeneratedImage.imageFilePath`,
    /// so a still from the Image Gen tab can be handed straight to Veo.
    var googleFirstFrameImagePath: String?
    var googleLastFrameImagePath: String?
    var googleReferenceImagePaths: [String] = []

    // MARK: - Generation location
    //
    // Local (MLX) settings are kept apart from the cloud ones above so that
    // switching back and forth never loses either configuration, and so the
    // cloud clamp (`VeoModelFamily.clamp`) never touches a local setting.

    /// `VideoGenerationLocation` raw value. Existing films decode `cloud`.
    var generationLocation: String = VideoGenerationLocation.cloud.rawValue
    /// `LocalVideoModelCatalog` id. Empty picks the catalog default.
    var localModelID: String = ""
    var localPresetID: String = ""
    var localSampleSteps: Int = 30
    var localUseSeed: Bool = false
    var localSeed: Int = 0
    var localImagePath: String?
    var localMotionPath: String?
    /// JSON-encoded `LocalRenderRecord` for a local render that started and
    /// has not finished. Survives a quit or a closed film so the inspector can
    /// offer Restart with the same settings. Never shares fields with the
    /// cloud `pendingJob*` handle.
    var localRenderRecordData: Data?

    // MARK: - In-flight job
    //
    // Veo runs for minutes and bills on submission, so the operation handle is
    // persisted the moment the provider accepts it. Quitting mid-generation
    // then costs nothing: the tab resumes polling the same job on reopen
    // instead of paying for a second render.

    /// Job ID returned by the service that accepted the submission.
    var pendingJobID: String?
    var pendingJobProvider: String?
    var pendingJobModel: String?
    var pendingJobPrompt: String?
    var pendingJobStartedAt: Date?

    @Relationship(deleteRule: .cascade, inverse: \GeneratedVideo.project)
    var generatedFiles: [GeneratedVideo]

    init(name: String) {
        self.name = name
        self.createdAt = Date()
        self.updatedAt = Date()
        self.groupID = nil
        self.provider = VideoProvider.flowcy.rawValue
        self.prompt = ""
        self.negativePrompt = ""
        self.useSeed = false
        self.seed = 0
        self.googleModel = ""
        self.googleAspectRatio = VideoAspectRatio.r16x9.rawValue
        self.googleResolution = VideoResolution.r720p.rawValue
        self.googleDuration = VideoDuration.s8.rawValue
        self.googlePersonGeneration = VideoPersonGeneration.allowAll.rawValue
        self.googleNumberOfVideos = 1
        self.googleGenerateAudio = true
        self.googleReferenceImagePaths = []
        self.generatedFiles = []
    }

    // MARK: - Enum accessors

    var googleAspectRatioEnum: VideoAspectRatio {
        get { VideoAspectRatio(rawValue: googleAspectRatio) ?? .r16x9 }
        set { googleAspectRatio = newValue.rawValue }
    }

    var googleResolutionEnum: VideoResolution {
        get { VideoResolution(rawValue: googleResolution) ?? .r720p }
        set { googleResolution = newValue.rawValue }
    }

    var googleDurationEnum: VideoDuration {
        get { VideoDuration(rawValue: googleDuration) ?? .s8 }
        set { googleDuration = newValue.rawValue }
    }

    var googlePersonGenerationEnum: VideoPersonGeneration {
        get { VideoPersonGeneration(rawValue: googlePersonGeneration) ?? .allowAll }
        set { googlePersonGeneration = newValue.rawValue }
    }

    // MARK: - Derived

    var veoFamily: VeoModelFamily { .from(googleModel) }

    var hasPendingJob: Bool {
        !(pendingJobID ?? "").isEmpty
    }

    /// A job old enough that resuming is more likely to hang than to succeed.
    /// Google keeps operations around for roughly two days; a day is a
    /// comfortable margin for offering "discard" instead.
    var pendingJobIsStale: Bool {
        guard let startedAt = pendingJobStartedAt else { return false }
        return Date().timeIntervalSince(startedAt) > 24 * 60 * 60
    }

    var generationLocationEnum: VideoGenerationLocation {
        get { VideoGenerationLocation(rawValue: generationLocation) ?? .cloud }
        set { generationLocation = newValue.rawValue }
    }

    var localRenderRecord: LocalRenderRecord? {
        get { localRenderRecordData.flatMap { try? JSONDecoder().decode(LocalRenderRecord.self, from: $0) } }
        set { localRenderRecordData = newValue.flatMap { try? JSONEncoder().encode($0) } }
    }

    func clearPendingJob() {
        pendingJobID = nil
        pendingJobProvider = nil
        pendingJobModel = nil
        pendingJobPrompt = nil
        pendingJobStartedAt = nil
    }
}

/// The settings a local render was started with. Written before the worker
/// launches and cleared only once the take is saved, so an interrupted render
/// (quit, closed film, crash) can be restarted exactly.
nonisolated struct LocalRenderRecord: Codable, Equatable, Sendable {
    /// Unique per attempt. Also stamped on the resulting `GeneratedVideo`, so
    /// a retried save can never create a second take for the same render.
    var jobID: String
    var prompt: String
    var modelID: String
    var modelRevision: String
    var presetID: String
    var steps: Int
    var seed: Int
    var startedAt: Date
    var imagePath: String?
    var motionPath: String?
    /// Relative path of a video already imported into the film whose take
    /// record failed to save. Removed (or adopted) on the next attempt.
    var importedVideoPath: String?
    var importedThumbnailPath: String?
    /// Last failure, shown next to Retry.
    var failureMessage: String?
}

#if os(macOS)
extension VideoGenProject {
    /// Take a private copy, including when the agent points to another take.
    @MainActor
    func replaceLocalInput(with url: URL?, motion: Bool, storage: ProjectStorage) throws {
        let previous = motion ? localMotionPath : localImagePath
        let path = try url.map {
            try storage.copyFile(from: $0, kind: motion ? .videos : .images, fallbackExtension: motion ? "mp4" : "png")
        }
        if motion { localMotionPath = path } else { localImagePath = path }
        updatedAt = Date()
        if let previous, previous != localRenderRecord?.imagePath, previous != localRenderRecord?.motionPath,
           let old = try? VideoGenerationService.localInput(previous, required: true, storage: storage) {
            try? FileManager.default.removeItem(at: old)
        }
    }
}
#endif
