import FilmCoreProtocol
import Foundation
import SwiftData

/// A generation is recorded before the first billable request. Keep this
/// journal adjacent to Library.store so v2 films keep the exact SwiftData
/// schema. The take UUID joins it to the committed result even after a crash
/// between the SwiftData save and the final journal write.
private struct GenerationReceipt: Codable {
    let key: String
    let footageID: UUID
    let method: String
    let model: String
    let language: String
    let takeID: UUID
    var musicJobID: String?
    var videoJobID: String?
    var submittingVideo: Bool?
    var failure: String?
    var complete = false
}

@MainActor
private final class GenerationJournal {
    private let file: URL
    private(set) var receipts: [String: GenerationReceipt]

    init(_ context: ModelContext) throws {
        file = ProjectStorage.forContainer(context.container).packageURL.appending(path: ".core-jobs.json")
        if FileManager.default.fileExists(atPath: file.path) {
            receipts = try JSONDecoder().decode([String: GenerationReceipt].self, from: Data(contentsOf: file))
        } else { receipts = [:] }
    }

    func record(_ receipt: GenerationReceipt) throws {
        var next = receipts
        if receipt.submittingVideo == true {
            for (key, entry) in receipts where entry.footageID == receipt.footageID && entry.submittingVideo == true {
                next[key]?.submittingVideo = nil
            }
        }
        next[receipt.key] = receipt
        try JSONEncoder().encode(next).write(to: file, options: .atomic)
        receipts = next
    }

    func pending(for id: UUID, video: VideoGenProject?) -> GenerationReceipt? {
        let candidates = receipts.values.filter { $0.footageID == id && !$0.complete && $0.failure == nil }
        guard let video else { return candidates.first { $0.musicJobID != nil } }
        guard let job = video.pendingJobID, !job.isEmpty else { return nil }
        if let saved = candidates.first(where: { $0.videoJobID == job }) { return saved }
        // SwiftData saves the accepted handle before the journal receives the
        // callback. A kill between those writes must keep the original key.
        return candidates.first { $0.submittingVideo == true }
    }
}

@MainActor
final class GenerationService {
    typealias Notify = @MainActor (String, JSONValue) -> Void
    typealias Params = [String: JSONValue]
    private var sessions: [String: FlowcySession] = [:]
    private var active: Set<UUID> = []
    private var journal: GenerationJournal?

    func disconnect(_ clientID: String) { sessions[clientID] = nil }

    /// While submission or polling is suspended the same actor can process
    /// other requests. Keep the source project alive and its inputs stable.
    func requireIdle(_ ids: Set<String>) throws {
        if !active.isEmpty, ids.contains(where: { UUID(uuidString: $0).map(active.contains) == true }) {
            throw RPCError(-32014, "job.busy")
        }
    }

    func handle(_ method: String, params: Params, context: ModelContext?, clientID: String,
                notify: @escaping Notify) async throws -> JSONValue {
        if method == "initialize" {
            sessions[clientID] = try FlowcySession(params)
            return .object([:])
        }
        guard let session = sessions[clientID] else { throw RPCError.invalidParams("Call initialize first") }
        do {
            switch method {
            case "auth.setToken":
                try session.setToken(params["accessToken"]?.string)
                return .object(["ok": .bool(true)])
            case "auth.login":
                guard session.mode == .standalone else { throw RPCError.invalidParams("Use standalone mode to log in") }
                try await StandaloneAuth.shared.login()
                return .object(["ok": .bool(true), "mode": .string("standalone")])
            case "models.list":
                let models = try await session.catalog.models(forceRefresh: true)
                let capability = params["capability"]?.string
                return .object(["models": try .encode(models.filter { capability == nil || capability == $0.capability })])
            default: break
            }

            guard let context, let raw = params["footageID"]?.string, let id = UUID(uuidString: raw) else {
                throw RPCError.invalidParams("Open a film and provide footageID")
            }
            if method == "generate.status" {
                let project = try context.fetch(FetchDescriptor<VideoGenProject>()).first { $0.id == id }
                let pending = try generationJournal(context).pending(for: id, video: project)
                let handle = project?.pendingJobID ?? pending?.musicJobID
                let provider = project?.pendingJobProvider ?? pending?.musicJobID.map { _ in "flowcy" }
                return .object(["running": .bool(active.contains(id)),
                                "pendingJobID": handle.map(JSONValue.string) ?? .null,
                                "provider": provider.map(JSONValue.string) ?? .null])
            }
            guard active.insert(id).inserted else { throw RPCError(-32014, "job.busy") }
            defer { active.remove(id) }
            var last = -1.0
            let progress: @MainActor @Sendable (Double) -> Void = { value in
                guard value.isFinite, value > last, last < 1 else { return }
                last = min(value, 1)
                notify("job.progress", .object(["footageID": .string(raw), "method": .string(method),
                                                "fraction": .number(last)]))
            }
            try FileManager.default.createDirectory(at: FileStorage.tempDir, withIntermediateDirectories: true)
            return try await FlowcyRequest.$client.withValue(session.client) {
                try await FlowcyRequest.$catalog.withValue(session.catalog) {
                    if method.hasPrefix("caption.") {
                        let key = params["idempotencyKey"]?.string ?? UUID().uuidString
                        guard !key.isEmpty, key.utf8.count <= 128, key.utf8.allSatisfy({ (33...126).contains($0) }) else {
                            throw RPCError.invalidParams("Provide a printable caption idempotencyKey up to 128 bytes")
                        }
                        progress(0)
                        let result = try await FlowcyRequest.$key.withValue(key) {
                            try await FlowcyCaptions.perform(method, params: params, id: id, context: context,
                                                             config: session.preferences, progress: progress)
                        }
                        progress(1)
                        return result
                    }
                    if method == "generate.video", let key = params["idempotencyKey"]?.string {
                        return try await LocalVideoGenerationQueue.$forwardEvent.withValue({ event in
                            guard let payload = try? JSONValue.encode(event) else { return }
                            notify("job.progress", .object(["footageID": .string(raw), "method": .string(method),
                                "jobID": .string(key), "localEvent": payload]))
                        }) {
                            try await self.generate(method, params, id, context, session, progress)
                        }
                    }
                    return try await self.generate(method, params, id, context, session, progress)
                }
            }
        } catch { throw session.translate(error) }
    }

    private func generationJournal(_ context: ModelContext) throws -> GenerationJournal {
        if let journal { return journal }
        let loaded = try GenerationJournal(context)
        journal = loaded
        return loaded
    }

    private func generate(_ operation: String, _ params: Params, _ id: UUID, _ context: ModelContext,
                          _ session: FlowcySession, _ progress: @escaping @MainActor @Sendable (Double) -> Void)
        async throws -> JSONValue {
        let journal = try generationJournal(context)
        let isResume = operation == "generate.resume"
        let video = try context.fetch(FetchDescriptor<VideoGenProject>()).first { $0.id == id }
        let pending = journal.pending(for: id, video: video)
        let legacyKey = video?.pendingJobID.map { "resume:\($0)" }
        let key = params["idempotencyKey"]?.string ?? (isResume ? pending?.key ?? legacyKey : nil) ?? ""
        let prior = journal.receipts[key]
        let method = isResume ? prior?.method ?? "generate.video" : operation
        let language = try CaptionLanguage.normalized(params["language"]?.string ?? prior?.language ?? "")
        let estimate = params["estimate"]?.bool == true
        guard estimate || (!key.isEmpty && key.utf8.count <= 200 && key.utf8.allSatisfy({ (33...126).contains($0) }))
        else { throw RPCError.invalidParams("Provide a printable idempotencyKey up to 200 bytes") }
        if let prior {
            guard prior.footageID == id, prior.method == method, prior.language == language,
                  params["model"]?.string.map({ $0 == prior.model }) ?? true else {
                throw RPCError.invalidParams("idempotencyKey already belongs to another request")
            }
        }

        let restartLocal = params["restartLocal"]?.bool == true
        let target = try GenerationTarget(method, id: id, video: video, restartLocal: restartLocal, context: context)
        if !estimate, var receipt = prior {
            if target.hasTake(receipt.takeID) {
                if !receipt.complete {
                    receipt.complete = true
                    try journal.record(receipt)
                }
                return target.result(receipt.takeID, reused: true)
            }
            if receipt.complete { throw RPCError.invalidParams("The take for this key was deleted. Use a new key.") }
            if let failure = receipt.failure { throw BackendError.jobFailed(failure) }
        }
        if restartLocal, video?.localRenderRecord == nil {
            throw RPCError.invalidParams("No interrupted local render to restart")
        }
        // The inspector chooses where to start a new take. Retrying the key of
        // a submitted job must still poll that job after a switch to Local.
        let resumeVideo = method == "generate.video" && video?.hasPendingJob == true &&
            (isResume || !target.local || pending?.key == key)
        let resumeMusic = prior?.musicJobID != nil
        if isResume && !resumeVideo && !resumeMusic { throw RPCError.invalidParams("No resumable job for footageID") }
        if !estimate && ((resumeVideo && prior == nil && !isResume) ||
                         (pending != nil && pending?.key != key && (resumeVideo || pending?.musicJobID != nil))) {
            throw RPCError.invalidParams("A job is pending. Use generate.resume with its original key")
        }

        let budget = try session.budget(params["maxCredits"])
        let selection = prior?.model ?? params["model"]?.string ?? target.preferred(session.preferences)
        var model = selection
        let needsPrice = estimate || budget != nil
        let requiresModel = model.isEmpty && target.capability != .speech
        var credits = 0
        if !resumeVideo && !resumeMusic && !target.local && (needsPrice || requiresModel) {
            let catalog = try await session.catalog.models(capability: target.capability, forceRefresh: true)
            let choice = target.choose(catalog, model: model)
            guard let choice else { throw BackendError.modelUnavailable(model: model, capability: target.capability) }
            model = choice.id
            if needsPrice {
                guard let price = choice.estimate else { throw BackendError.priceUnavailable(model) }
                credits = try target.estimate(price, language: language)
            }
        }
        if estimate {
            return .object(["credits": .int(credits), "model": .string(model), "submitted": .bool(false)])
        }
        guard journal.receipts[key]?.footageID == prior?.footageID else {
            throw RPCError.invalidParams("idempotencyKey already belongs to another request")
        }
        var receipt = prior ?? GenerationReceipt(key: key, footageID: id, method: method,
                                                  model: model, language: language, takeID: UUID())
        if resumeVideo {
            receipt.videoJobID = video?.pendingJobID
            receipt.submittingVideo = nil
        } else if method == "generate.video", !target.local {
            receipt.submittingVideo = true
        }
        let newReservation = try !resumeVideo && !resumeMusic && session.reserve(key, credits: credits, limit: budget)
        do { try journal.record(receipt) }
        catch {
            if newReservation { session.release(key) }
            throw error
        }
        var synthesizedAudio = false
        progress(0)
        do {
            try await FlowcyRequest.$takeID.withValue(receipt.takeID) {
                try await FlowcyRequest.$model.withValue(model.isEmpty ? nil : model) {
                    try await FlowcyRequest.$key.withValue(key) {
                        try await target.run(context: context, config: session.preferences, language: language,
                                             resumeVideo: resumeVideo, restartLocal: restartLocal,
                                             journal: journal, receipt: receipt,
                                             didSynthesize: { synthesizedAudio = true },
                                             progress: progress)
                    }
                }
            }
        } catch {
            // A refused or interrupted poll is resumable. A provider's final
            // failure retires this key without blocking another take forever.
            switch error {
            case BackendError.jobFailed, VideoGenError.jobFailed, VideoGenError.noVideoInResponse, VideoGenError.legacyJob:
                var failed = journal.receipts[key] ?? receipt
                failed.failure = error.localizedDescription
                failed.submittingVideo = nil
                try journal.record(failed)
            default: break
            }
            // A 401/402 on a later Azure batch does not refund earlier batches.
            // Retain that reservation so only this key can reuse its budget.
            if newReservation, !synthesizedAudio,
               case let rpc as RPCError = session.translate(error), [-32010, -32011].contains(rpc.code),
               video?.hasPendingJob != true, journal.receipts[key]?.musicJobID == nil { session.release(key) }
            throw error
        }
        try context.save()
        receipt = journal.receipts[key] ?? receipt
        receipt.complete = true
        try journal.record(receipt)
        progress(1)
        return target.result(receipt.takeID, reused: false)
    }
}

@MainActor
private enum GenerationTarget {
    case image(ImageGenProject), video(VideoGenProject, local: Bool), narration(NarrativeProject), music(MusicProject)

    init(_ method: String, id: UUID, video: VideoGenProject?, restartLocal: Bool, context: ModelContext) throws {
        switch method {
        case "generate.image":
            if let row = try context.fetch(FetchDescriptor<ImageGenProject>()).first(where: { $0.id == id }) {
                self = .image(row); return
            }
        case "generate.video":
            // Restart is always on-device, even after switching the inspector
            // back to Cloud. Never bill the user for a local retry.
            if let video {
                self = .video(video, local: restartLocal || video.generationLocationEnum == .local)
                return
            }
        case "generate.narration":
            if let row = try context.fetch(FetchDescriptor<NarrativeProject>()).first(where: { $0.id == id }) {
                self = .narration(row); return
            }
        case "generate.music":
            if let row = try context.fetch(FetchDescriptor<MusicProject>()).first(where: { $0.id == id }) {
                self = .music(row); return
            }
        default: break
        }
        throw RPCError.invalidParams("Unknown footageID for \(method)")
    }

    func hasTake(_ id: UUID) -> Bool {
        switch self {
        case .image(let row): row.generatedFiles.contains { $0.id == id }
        case .music(let row): row.generatedFiles.contains { $0.id == id }
        case .narration(let row): row.generatedFiles.contains { $0.id == id }
        case .video(let row, _): row.generatedFiles.contains { $0.id == id }
        }
    }

    var capability: AICapability {
        switch self {
        case .image: .image
        case .music: .music
        case .narration: .speech
        case .video: .video
        }
    }

    var local: Bool {
        if case .video(_, let local) = self { return local }
        return false
    }

    func preferred(_ preferences: CoreModelPreferences) -> String {
        let configured: String
        switch self {
        case .image(let row): configured = row.subscriptionModel
        case .music(let row): configured = row.subscriptionModel
        case .narration: configured = ""
        case .video(let row, let local): configured = local ? row.localModelID : row.googleModel
        }
        return configured.isEmpty ? preferences.values[capability.rawValue] ?? "" : configured
    }

    func choose(_ catalog: [PickableModel], model: String) -> PickableModel? {
        let choices: [PickableModel]
        if case .narration(let row) = self {
            choices = catalog.filter { $0.provider.lowercased() == row.provider.lowercased() }
        } else { choices = catalog }
        if !model.isEmpty { return choices.first { $0.id == model } }
        return choices.first(where: \.isPreferred) ?? choices.first
    }

    func estimate(_ price: PickableModel.Estimate, language: String) throws -> Int {
        let count: Int
        let unit = price.unit.lowercased()
        switch (self, unit) {
        case (.video(let row, _), "second"), (.video(let row, _), "seconds"):
            count = row.googleDurationEnum.seconds * min(4, max(1, row.googleNumberOfVideos))
        case (.video(let row, _), "video"): count = min(4, max(1, row.googleNumberOfVideos))
        case (.music(let row), "second"), (.music(let row), "seconds"): count = row.musicLengthEnum.seconds
        case (.music(let row), "minute"): count = (row.musicLengthEnum.seconds + 59) / 60
        case (.narration(let row), _):
            let text = row.effectiveParagraphs(for: language)
            let speakers = row.effectiveSpeakers(for: language)
            let parts = row.providerEnum == .azure ? AzureSSMLBuilder.buildBatches(speakers: speakers, paragraphs: text)
                : [NarrativePromptBuilder.build(speakers: speakers, paragraphs: text,
                    scene: row.effectiveSceneDescription(for: language), notes: row.effectiveNotes(for: language),
                    context: row.effectiveContext(for: language))]
            switch unit {
            case "character", "characters": count = parts.reduce(0) { $0 + $1.unicodeScalars.count }
            case "1000_characters", "1k_characters": count = parts.reduce(0) { $0 + ($1.unicodeScalars.count + 999) / 1000 }
            case "request", "call", "generation": count = parts.count
            default: throw BackendError.priceUnavailable(unit)
            }
        case (_, "request"), (_, "generation"), (_, "call"), (.image, "image"), (.music, "track"): count = 1
        default: throw BackendError.priceUnavailable(unit)
        }
        let (credits, overflow) = price.pointsPerUnit.multipliedReportingOverflow(by: count)
        guard !overflow, credits >= 0 else { throw BackendError.priceUnavailable(unit) }
        return credits
    }

    func run(context: ModelContext, config: CoreModelPreferences, language: String, resumeVideo: Bool, restartLocal: Bool,
             journal: GenerationJournal, receipt: GenerationReceipt,
             didSynthesize: @escaping @MainActor () -> Void,
             progress: @escaping @MainActor @Sendable (Double) -> Void) async throws {
        switch self {
        case .image(let row):
            try await ImageGenerationService.generate(project: row, context: context, config: config)
        case .music(let row):
            let started: @MainActor @Sendable (String) throws -> Void = { job in
                var next = receipt
                next.musicJobID = job
                try journal.record(next)
            }
            _ = try await FlowcyRequest.$progress.withValue(progress) {
                try await FlowcyRequest.$musicJob.withValue(receipt.musicJobID) {
                    try await FlowcyRequest.$musicStarted.withValue(started) {
                        try await MusicGenerationService.generate(project: row, context: context, config: config)
                    }
                }
            }
        case .narration(let row):
            try await NarrativeGenerationService.generate(project: row, language: language, context: context,
                                                          config: config) { phase in
                if case let .synthesizing(done, total, _) = phase, total > 0 {
                    if done > 0 { didSynthesize() }
                    progress(0.95 * Double(done) / Double(total))
                }
            }
        case .video(let row, let local):
            let report: VideoProgressHandler = { phase in
                switch phase {
                case .submitting: progress(0.1)
                case .uploading: progress((phase.fraction ?? 0) / 10)
                case .processing: progress(0.1 + 0.8 * (phase.fraction ?? 0))
                case .downloading: progress(0.92)
                case .saving: progress(0.98)
                }
            }
            if local && !resumeVideo {
                _ = try await FlowcyRequest.$progress.withValue(progress) {
                    try await VideoGenerationService.generateLocally(project: row, context: context,
                        restartFrom: restartLocal ? row.localRenderRecord : nil, onProgress: report)
                }
            } else if resumeVideo {
                guard try await VideoGenerationService.resume(project: row, context: context, config: config,
                                                                onProgress: report) != nil else {
                    throw RPCError.invalidParams("The pending video job is no longer available")
                }
            } else {
                let started: @MainActor @Sendable (String) throws -> Void = { job in
                    var next = receipt
                    next.videoJobID = job
                    next.submittingVideo = nil
                    try journal.record(next)
                }
                _ = try await FlowcyRequest.$videoStarted.withValue(started) {
                    try await VideoGenerationService.generate(project: row, context: context, config: config,
                                                              onProgress: report)
                }
            }
        }
    }

    func result(_ id: UUID, reused: Bool) -> JSONValue {
        let kind = capability == .speech ? "narration" : capability.rawValue
        return .object(["takeID": .string(id.uuidString), "sourceID": .string("\(kind):\(id.uuidString)"),
                        "reused": .bool(reused)])
    }
}
