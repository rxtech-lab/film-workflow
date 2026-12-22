import CoreGraphics
import FilmCoreProtocol
import Foundation
import MLXVideoProtocol
import Observation

/// What the user sees for a local render, including the app-side stages that
/// follow the worker (encoding and saving).
nonisolated enum LocalRenderStage: String, Sendable, Equatable {
    case preparing, loading, encodingPrompt, generating, decoding, writing, encoding, saving, finished

    init(_ stage: MLXVideoStage) {
        switch stage {
        case .preparing: self = .preparing
        case .loading: self = .loading
        case .encodingPrompt: self = .encodingPrompt
        case .generating: self = .generating
        case .decoding: self = .decoding
        case .writing: self = .writing
        }
    }

    var title: String {
        switch self {
        case .preparing: return String(localized: "Checking model and available memory")
        case .loading: return String(localized: "Loading model")
        case .encodingPrompt: return String(localized: "Understanding prompt")
        case .generating: return String(localized: "Generating video")
        case .decoding: return String(localized: "Preparing video frames")
        case .writing: return String(localized: "Preparing video frames")
        case .encoding: return String(localized: "Saving video")
        case .saving: return String(localized: "Saving video")
        case .finished: return String(localized: "Video ready")
        }
    }
}

/// Everything needed to start one local render and to find who owns it.
struct LocalRenderJob: Sendable {
    let jobID: String
    let documentID: UUID?
    let videoProjectID: UUID
    let projectName: String
    let model: LocalVideoModelDescriptor
    let installation: InstalledLocalModel
    let preset: LocalVideoPreset
    let prompt: String
    let steps: Int
    let seed: UInt64
    var image: URL?
    var motion: URL?
}

/// The render in progress. Observed by the inspector, the progress sheet and
/// MCP status; there is at most one per app.
struct ActiveLocalRender: Identifiable, Equatable {
    let id: String
    let documentID: UUID?
    let videoProjectID: UUID
    let projectName: String
    let modelID: String
    let prompt: String
    let totalFrames: Int
    let startedAt: Date
    var stage: LocalRenderStage = .preparing
    var step: Int = 0
    var totalSteps: Int
    var stepStartedAt: [Date] = []
    var preview: CGImage?
    var previewsEnabled = true
    var peakMemoryBytes: Int64 = 0
    var isCancelling = false

    var elapsed: TimeInterval { Date().timeIntervalSince(startedAt) }

    /// Measured, never guessed: only once at least two steps have completed.
    var estimatedRemaining: TimeInterval? {
        guard stage == .generating, stepStartedAt.count >= 3 else { return nil }
        let recent = Array(stepStartedAt.suffix(6))
        let average = recent.last!.timeIntervalSince(recent.first!) / Double(recent.count - 1)
        return average * Double(max(0, totalSteps - step))
    }

    var stepFraction: Double? {
        guard stage == .generating, totalSteps > 0 else { return nil }
        return min(1, Double(step) / Double(totalSteps))
    }

    static func == (lhs: ActiveLocalRender, rhs: ActiveLocalRender) -> Bool {
        lhs.id == rhs.id && lhs.stage == rhs.stage && lhs.step == rhs.step && lhs.preview === rhs.preview
            && lhs.previewsEnabled == rhs.previewsEnabled && lhs.isCancelling == rhs.isCancelling
            && lhs.peakMemoryBytes == rhs.peakMemoryBytes
    }
}

/// The handle a running render body uses to drive the worker and to learn
/// whether its result is still wanted.
@MainActor
final class LocalRenderTicket {
    let job: LocalRenderJob
    fileprivate let renderer = MLXVideoRenderer()
    fileprivate unowned let queue: LocalVideoGenerationQueue
    let jobDirectory: URL

    fileprivate init(job: LocalRenderJob, queue: LocalVideoGenerationQueue, jobDirectory: URL) {
        self.job = job
        self.queue = queue
        self.jobDirectory = jobDirectory
    }

    var isCancelled: Bool { queue.cancelledJobIDs.contains(job.jobID) }
    /// The film closed or the item was deleted: the result must not be imported.
    var isInvalidated: Bool { queue.invalidatedJobIDs.contains(job.jobID) }

    func checkStillWanted() throws {
        if isInvalidated { throw LocalVideoGenError.destinationGone }
        try Task.checkCancellation()
        if isCancelled { throw CancellationError() }
    }

    func setStage(_ stage: LocalRenderStage) { queue.update(job.jobID) { $0.stage = stage } }

    func renderFrames() async throws -> LocalRenderFrames {
        let request = MLXVideoRequest(
            jobID: job.jobID,
            modelName: job.model.workerModelName,
            modelDirectory: job.installation.directory.path,
            prompt: job.prompt,
            negativePrompt: MLXVideoRequest.defaultNegativePrompt,
            width: job.preset.width,
            height: job.preset.height,
            frames: job.preset.frames,
            steps: job.steps,
            seed: job.seed,
            outputDirectory: jobDirectory.path,
            previewsEnabled: !queue.memoryPressureElevated,
            parentPID: ProcessInfo.processInfo.processIdentifier
        )
        let jobID = job.jobID
        let queue = queue
        let progress = FlowcyRequest.progress
        let forward = LocalVideoGenerationQueue.forwardEvent
        return try await renderer.run(request, jobDirectory: jobDirectory, runtime: job.model.pythonRuntime, image: job.image, motion: job.motion) { event in
            Task { @MainActor in
                queue.apply(event, to: jobID)
                forward?(event)
                if case .step(let step, let total) = event, total > 0 {
                    progress?(0.1 + 0.8 * Double(step) / Double(total))
                }
            }
        }
    }
}

/// One local video render at a time, across every open film and MCP.
///
/// Owns the worker process for the render's whole life: the inspector view
/// that started it can disappear (the user switches items) without stopping
/// it, closing a film or deleting the item cancels it, and the result of a
/// cancelled or invalidated job is never imported.
@MainActor
@Observable
final class LocalVideoGenerationQueue {
    static let shared = LocalVideoGenerationQueue()
    @TaskLocal static var forwardEvent: (@MainActor @Sendable (MLXVideoEvent) -> Void)?

    private(set) var active: ActiveLocalRender?
    /// True while the system reports memory pressure; previews stay off.
    private(set) var memoryPressureElevated = false

    @ObservationIgnored fileprivate var invalidatedJobIDs: Set<String> = []
    @ObservationIgnored fileprivate var cancelledJobIDs: Set<String> = []
    @ObservationIgnored private var ticket: LocalRenderTicket?
    @ObservationIgnored private var pressureSource: DispatchSourceMemoryPressure?
    @ObservationIgnored private var lastPreviewUpdate = Date.distantPast
    @ObservationIgnored private var cancelRemote: (() -> Void)?

    init() {
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                let elevated = source.data.contains(.warning) || source.data.contains(.critical)
                self.memoryPressureElevated = elevated
                if elevated {
                    self.ticket?.renderer.send(.disablePreviews)
                    self.active?.previewsEnabled = false
                    self.active?.preview = nil
                }
            }
        }
        source.resume()
        pressureSource = source
    }

    // MARK: - Queries

    var isBusy: Bool { active != nil }

    func isRendering(videoProjectID: UUID) -> Bool { active?.videoProjectID == videoProjectID }

    func isUsingModel(_ modelID: String) -> Bool { active?.modelID == modelID }

    func render(for videoProjectID: UUID) -> ActiveLocalRender? {
        active?.videoProjectID == videoProjectID ? active : nil
    }

    // MARK: - Running

    #if !FILM_CORE
    /// Keep the inspector attached to its render across selection changes.
    /// The child process owns the worker, files and machine-wide lock.
    func performRemote(_ render: ActiveLocalRender,
                       operation: @escaping @MainActor () async throws -> GeneratedVideo) async throws -> GeneratedVideo {
        if let active { throw LocalVideoGenError.busy(projectName: active.projectName) }
        active = render
        // Keep the SwiftData object confined to the main actor. Only the
        // cancellable task handle crosses isolation.
        var generated: GeneratedVideo?
        let task = Task { @MainActor in generated = try await operation() }
        cancelRemote = { task.cancel() }
        defer { cancelRemote = nil; active = nil }
        try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        guard let generated else { throw LocalVideoGenError.destinationGone }
        return generated
    }

    func receiveProgress(_ payload: JSONValue, documentID: UUID) {
        guard cancelRemote != nil, let render = active, render.documentID == nil || render.documentID == documentID,
              payload["footageID"]?.string == render.videoProjectID.uuidString,
              payload["jobID"]?.string == render.id,
              let event = try? payload["localEvent"]?.decode(MLXVideoEvent.self) else { return }
        if case .finished = event {
            update(render.id) { $0.stage = .encoding }
        } else {
            apply(event, to: render.id)
        }
    }
    #endif

    /// Takes the app's single render slot for the duration of `body`. Throws
    /// `.busy` straight away when another render holds it: callers report the
    /// active job rather than wait silently.
    func perform<T>(_ job: LocalRenderJob, body: (LocalRenderTicket) async throws -> T) async throws -> T {
        if let active { throw LocalVideoGenError.busy(projectName: active.projectName) }
        let directory = FileStorage.tempDir.appendingPathComponent("mlx-\(job.jobID)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let ticket = LocalRenderTicket(job: job, queue: self, jobDirectory: directory)
        self.ticket = ticket
        active = ActiveLocalRender(
            id: job.jobID, documentID: job.documentID, videoProjectID: job.videoProjectID,
            projectName: job.projectName, modelID: job.model.id, prompt: job.prompt,
            totalFrames: job.preset.frames, startedAt: Date(), totalSteps: job.steps,
            previewsEnabled: job.model.pythonRuntime == nil && !memoryPressureElevated
        )
        defer {
            // Frames, previews and any half-written MP4 go with the job.
            try? FileManager.default.removeItem(at: directory)
            if self.ticket === ticket { self.ticket = nil }
            if active?.id == job.jobID { active = nil }
            cancelledJobIDs.remove(job.jobID)
        }
        return try await body(ticket)
    }

    // MARK: - Cancellation

    /// User-requested cancel. The project keeps nothing from this attempt.
    func cancel(jobID: String) {
        if let cancelRemote, active?.id == jobID {
            active?.isCancelling = true
            cancelRemote()
            return
        }
        guard let ticket, ticket.job.jobID == jobID else { return }
        cancelledJobIDs.insert(jobID)
        active?.isCancelling = true
        ticket.renderer.cancel()
    }

    /// The film is closing: stop its render and refuse any late result.
    func cancelRenders(documentID: UUID) {
        if active?.documentID == documentID { cancelRemote?() }
        guard let ticket, ticket.job.documentID == documentID else { return }
        invalidate(ticket)
    }

    /// The video item is being deleted.
    func cancelRenders(videoProjectID: UUID) {
        if active?.videoProjectID == videoProjectID { cancelRemote?() }
        guard let ticket, ticket.job.videoProjectID == videoProjectID else { return }
        invalidate(ticket)
    }

    /// App termination.
    func cancelAll() {
        cancelRemote?()
        guard let ticket else { return }
        invalidate(ticket)
    }

    private func invalidate(_ ticket: LocalRenderTicket) {
        invalidatedJobIDs.insert(ticket.job.jobID)
        cancelledJobIDs.insert(ticket.job.jobID)
        active?.isCancelling = true
        ticket.renderer.cancel()
    }

    func setPreviewsEnabled(_ enabled: Bool) {
        if cancelRemote != nil {
            active?.previewsEnabled = enabled && !memoryPressureElevated
            if active?.previewsEnabled == false { active?.preview = nil }
            return
        }
        guard let ticket else { return }
        let allowed = enabled && !memoryPressureElevated && ticket.job.model.pythonRuntime == nil
        ticket.renderer.send(allowed ? .enablePreviews : .disablePreviews)
        active?.previewsEnabled = allowed
        if !allowed { active?.preview = nil }
    }

    // MARK: - Events

    fileprivate func update(_ jobID: String, _ change: (inout ActiveLocalRender) -> Void) {
        guard var current = active, current.id == jobID else { return }
        change(&current)
        active = current
    }

    fileprivate func apply(_ event: MLXVideoEvent, to jobID: String) {
        update(jobID) { render in
            switch event {
            case .stage(let stage):
                render.stage = LocalRenderStage(stage)
                if stage == .generating, render.stepStartedAt.isEmpty { render.stepStartedAt = [Date()] }
            case .step(let index, let total):
                render.stage = .generating
                render.step = index
                render.totalSteps = total
                render.stepStartedAt.append(Date())
            case .preview(let path, let width, let height):
                guard render.previewsEnabled else { return }
                if let image = MLXVideoRenderer.image(fromRGBFile: URL(fileURLWithPath: path), width: width, height: height) {
                    render.preview = image
                }
            case .memory(_, let peak):
                render.peakMemoryBytes = max(render.peakMemoryBytes, peak)
            case .frames, .failed, .finished:
                break
            }
        }
    }
}
