import SwiftData
import Foundation
import UniformTypeIdentifiers

@MainActor
struct StoryboardCoordinator {
    let document: ProjectDocument
    let project: StoryboardProject
    var media: StoryboardMediaResolver { .init(document: document) }
    var context: ModelContext { document.container.mainContext }

    // Inject the provider boundary so integration tests run without spending credits.
    var chat: @MainActor (Data) async throws -> Data = { body in
        try AIRoute.requireSubscription()
        return try await FlowcyChatTransport.complete(body)
    }
    var generateImage: @MainActor (String, String, Int, Int) async throws -> ImageGenResult = {
        try await BackendImageClient.storyboard(prompt: $0, model: $1, width: $2, height: $3)
    }
    var generateVideo: @MainActor (VideoGenProject, ModelContext, VideoProgressHandler?) async throws -> GeneratedVideo = {
        try await VideoGenerationService.generate(project: $0, context: $1, config: AppConfig.loadFromKeychain(), onProgress: $2)
    }

    struct Proposal: Decodable {
        var summary: String?
        var designs: [World]?
        var scenes: [Shot]?
        var prompt: String?
        struct World: Decodable {
            var id: UUID?
            var name: String
            var kind: String
            var description: String
            var characterID: UUID?
        }
        struct Shot: Decodable {
            var id: UUID?
            var title: String?
            var seconds: Double?
            var action: String?
            var camera: String?
            var method: String?
            var references: [String]?
            var prompt: String?
            var medium: String?
            var imageModel: String?
            var videoModel: String?
            var trim: Double?
            var source: UUID?
            var audio: Bool?
            var composition: String?

            func fields(frames: Int?) -> [StoryboardScene.Field: String] {
                let fields: [StoryboardScene.Field: String?] = [
                    .title: title, .action: action, .camera: camera, .method: method,
                    .references: references?.joined(separator: ","), .prompt: prompt, .medium: medium,
                    .imageModel: imageModel, .videoModel: videoModel, .source: source?.uuidString,
                    .trim: trim.map { String($0) }, .audio: audio.map { String($0) }, .frames: frames.map { String($0) }
                ]
                return fields.compactMapValues { $0 }
            }
        }
    }

    private func direct(_ instructions: String, model: String, images: [String]) async throws -> Proposal {
        var parts: [[String: Any]] = [["type": "text", "text": instructions]]
        for path in images {
            let url = document.storage.absoluteURL(for: path)
            let mime = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "image/jpeg"
            let encoded = try Data(contentsOf: url).base64EncodedString()
            parts.append(["type": "image_url", "image_url": ["url": "data:\(mime);base64,\(encoded)"]])
        }
        let payload: [String: Any] = ["model": model, "stream": false, "messages": [
            ["role": "system", "content": "You are the film director. Return only a JSON object. Preserve all supplied UUIDs. Never invent an ID."],
            ["role": "user", "content": parts]
        ] as [[String: Any]]]
        let response = try await chat(JSONSerialization.data(withJSONObject: payload))
        let object = try JSONSerialization.jsonObject(with: response) as? [String: Any]
        guard let choices = object?["choices"] as? [[String: Any]], let message = choices.first?["message"] as? [String: Any],
              let text = message["content"] as? String, let start = text.firstIndex(of: "{"), let end = text.lastIndex(of: "}"), start <= end
        else { throw BoardError("The director returned no usable proposal.") }
        return try JSONDecoder().decode(Proposal.self, from: Data(text[start...end].utf8))
    }

    private func image(_ prompt: String, model: String, board: StoryboardBoard) async throws -> String {
        let result = try await generateImage(prompt, model, board.width, board.height)
        return try document.storage.saveImage(result.imageData, fileExtension: result.fileExtension)
    }

    func plan(_ batch: BoardBatch) async throws -> String {
        let board = batch.snapshot
        let director = try batch.model(board.director, capability: "chat")
        if let design = batch.design, let version = batch.version {
            let proposal = try await direct("Return {\"prompt\":\"...\"} for an illustration preserving all identity and visual details in these references. \(board.style) \(version.description)", model: director, images: board.references + version.images)
            guard let prompt = proposal.prompt else { throw BoardError("No design prompt.") }
            try Task.checkCancellation()
            let path = try await image(prompt, model: batch.model(board.imageModel, capability: "image"), board: board)
            try project.edit { data in
                guard let i = data.designs.firstIndex(where: { $0.id == design.id }) else { throw BoardError("Design removed.") }
                data.designs[i].versions.append(.init(description: version.description, images: [path]))
            }
            return "New artwork ready for review."
        }
        let world = board.designs.map { "\($0.id) \($0.name) \(($0.approved ?? $0.versions.last)?.description ?? "")" }
        let shots = board.scenes.map { "\($0.id) \($0.title) \($0.action) \($0.camera) \($0.frames) frames \($0.method.rawValue)" }
        let structure = batch.isPlanningDesigns
            ? "Return {summary, designs:[{name,kind,description}]}. Propose Characters, Backgrounds, Items and Art direction. Use those exact kinds. Include id only when revising an existing entry."
            : "Return {summary, scenes:[{title,seconds,action,camera,method,medium,prompt,references}]}. Use UUID strings of approved designs for references. Use Generate, Remotion, Video or Sequence for method. Use image or video for medium. Include id when updating existing shots. Optional imageModel/videoModel must be from \(batch.catalog.map(\.id))."
        let instructions = """
        \(structure)
        Film: \(board.brief) Script: \(board.script) Style: \(board.style)
        Target: \(board.target) seconds (0 means flexible), \(board.fps) fps.
        Designs: \(world). Current shots: \(shots).
        Direction: \(batch.instruction ?? "")
        """
        let proposal = try await direct(instructions, model: director, images: board.references)
        try Task.checkCancellation()
        try project.edit { current in
            if batch.isPlanningDesigns {
                guard let designs = proposal.designs, !designs.isEmpty else { throw BoardError("No designs proposed.") }
                for design in designs {
                    guard let kind = StoryboardDesign.Kind(rawValue: design.kind) else { throw BoardError("Unrecognized design category.") }
                    let version = StoryboardDesign.Version(description: design.description)
                    if let id = design.id {
                        guard let i = current.designs.firstIndex(where: { $0.id == id }) else { throw BoardError("Unknown design ID.") }
                        current.designs[i].versions.append(version)
                    } else {
                        current.designs.append(.init(kind: kind, name: design.name, characterID: design.characterID, versions: [version]))
                    }
                }
            } else {
                guard let scenes = proposal.scenes, !scenes.isEmpty else { throw BoardError("No shots proposed.") }
                let lengths = try StoryboardTiming.frames(scenes.map { $0.seconds ?? 4 }, fps: current.fps)
                for (shot, frames) in zip(scenes, lengths) {
                    if let id = shot.id {
                        guard let i = current.scenes.firstIndex(where: { $0.id == id }) else { throw BoardError("Unknown scene ID.") }
                        current.scenes[i].proposals.merge(shot.fields(frames: frames)) { _, value in value }
                    } else {
                        var scene = StoryboardScene(title: shot.title ?? "Scene", frames: frames)
                        let fields = shot.fields(frames: frames)
                        for field in StoryboardScene.Field.allCases {
                            if let value = fields[field] { try scene.apply(field, value: value, board: current, suggestion: true) }
                        }
                        current.scenes.append(scene)
                    }
                }
            }
        }
        return proposal.summary ?? "Proposals ready for review."
    }

    func run(_ batch: BoardBatch, report: @escaping (String, Double?) -> Void) async throws {
        let needed = batch.entries.filter { !$0.director.isEmpty && $0.cached == nil }
        var revisions: [Proposal.Shot] = []
        var directorError: Error?
        if let first = needed.first {
            report("Directing \(needed.count) shots", nil)
            do {
                let assets = try context.fetch(FetchDescriptor<ImportedAsset>()).filter { $0.kindEnum == .video }.map { "\($0.id) \($0.name)" }
                let sequences = try context.fetch(FetchDescriptor<SequenceProject>()).filter { $0.storyboardID != project.id }.map { "\($0.id) \($0.name)" }
                var instructions = """
                Return {scenes:[{id,prompt}]} for every request. Keep each method.
                For Generate produce a complete revised prompt describing the references precisely.
                For Video or Sequence propose only trim (seconds), audio (bool), action, or source (UUID).
                For Remotion return composition containing the complete updated MyComposition TSX, keeping existing exports.
                Available movies \(assets). Sequences \(sequences).
                """
                for entry in needed {
                    let scene = entry.scene
                    instructions += "\n\(scene.id) \(scene.method.rawValue) \(scene.title) trim \(scene.source.trim) seconds, \(entry.images.count) following references. \(entry.prompt)"
                    if scene.method == .remotion, let id = scene.source.project {
                        let source = try context.fetch(FetchDescriptor<RemotionProject>(predicate: #Predicate { $0.id == id })).first
                        instructions += "\n" + (source?.compositionSource ?? "")
                    }
                }
                let result = try await direct(instructions, model: first.director, images: needed.flatMap(\.images))
                revisions = result.scenes ?? []
            } catch { directorError = error }
        }
        var errors: [String] = []
        for entry in batch.entries {
            try Task.checkCancellation()
            let scene = entry.scene
            let title = scene.title
            report(title, nil)
            var job = StoryboardJob(sceneID: scene.id, revision: batch.snapshot.revision, method: scene.method,
                                    model: entry.model, key: entry.key, request: entry.request)
            var settings = scene
            for method in Array(settings.sources.keys) { settings.sources[method]?.takes = [] }
            job.settings = settings
            job.submittedPrompt = entry.prompt
            job.output = [batch.snapshot.width, batch.snapshot.height, batch.snapshot.fps]
            try project.edit(checkpoint: false) { current in
                guard !current.jobs.contains(where: { $0.sceneID == scene.id && [.running, .uncertain].contains($0.state) })
                else { throw BoardError("Check existing work first.") }
                guard current.scenes.contains(where: { $0.id == scene.id }) else { throw BoardError("Scene removed. Review the remaining batch.") }
                current.jobs.append(job)
            }
            do {
                var take = entry.cached
                var proposals: [StoryboardScene.Field: String] = [:]
                var prompt = entry.prompt
                if take == nil, !entry.director.isEmpty {
                    if let directorError { throw directorError }
                    guard let revision = revisions.first(where: { $0.id == scene.id }) else { throw BoardError("Missing director response for this scene.") }
                    switch scene.method {
                    case .generate:
                        guard let updated = revision.prompt, !updated.isEmpty else { throw BoardError("Missing revised prompt.") }
                        prompt = updated
                    case .remotion:
                        guard let code = revision.composition, code.contains("MyComposition") else { throw BoardError("No animation returned.") }
                        proposals[.composition] = code
                    case .video, .sequence:
                        proposals = revision.fields(frames: nil).filter { [.source, .trim, .audio, .action].contains($0.key) }
                        guard !proposals.isEmpty else { throw BoardError("No source edits proposed.") }
                    }
                    if scene.method != .generate, scene.method != batch.snapshot.scenes.first(where: { $0.id == scene.id })?.method {
                        proposals[.method] = scene.method.rawValue
                    }
                }
                try Task.checkCancellation()
                job.submittedPrompt = prompt
                try update(job)
                if let cached = take { _ = try media.asset(cached.asset) }
                if take == nil && proposals.isEmpty {
                    if scene.method == .generate {
                        if scene.source.video {
                            let generator = VideoGenProject(name: title)
                            generator.googleModel = entry.model
                            generator.googleAspectRatio = batch.snapshot.width > batch.snapshot.height ? "16:9" : "9:16"
                            generator.googleDuration = String(scene.frames / batch.snapshot.fps)
                            generator.googleResolution = "720p"
                            generator.googleReferenceImagePaths = try entry.images.map {
                                guard let copy = document.storage.copyStoredFile(atRelative: $0) else { throw BoardError("Missing reference.") }
                                return copy
                            }
                            generator.prompt = prompt
                            context.insert(generator)
                            job.generationProject = generator.id
                            try update(job)
                            let movie = try await generateVideo(generator, context) {
                                report(title, $0.fraction)
                            }
                            take = try await media.preserve(movie.videoURL, name: title, render: movie.id)
                        } else {
                            let path = try await image(prompt, model: entry.model, board: batch.snapshot)
                            take = try await media.preserve(document.storage.absoluteURL(for: path), name: title, kind: .image)
                        }
                    } else {
                        take = try await media.render(scene, board: batch.snapshot, owner: project.id) { report(title, $0) }
                    }
                }
                try complete(job, take: take, proposals: proposals)
            } catch {
                let generator = try? generator(job)
                job.providerID = generator?.pendingJobID
                let unknown = job.providerID != nil || (job.method == .generate && (error is URLError || error is CancellationError))
                job.state = unknown ? .uncertain : error is CancellationError ? .cancelled : .failed
                job.error = unknown ? "Submission uncertain. Check existing work before retrying." : error.localizedDescription
                try update(job)
                errors.append("\(title) — \(job.error ?? "")")
            }
        }
        if !errors.isEmpty { throw BoardError(errors.joined(separator: "\n")) }
    }

    func generator(_ job: StoryboardJob) throws -> VideoGenProject? {
        guard let id = job.generationProject else { return nil }
        return try context.fetch(FetchDescriptor<VideoGenProject>(predicate: #Predicate { $0.id == id })).first
    }

    func recover(_ job: StoryboardJob, progress: @escaping (Double?) -> Void) async throws {
        guard let source = try generator(job) else { throw BoardError("No recoverable provider ID. Check the provider history before clearing this submission.") }
        var checking = job
        checking.providerID = source.pendingJobID
        try update(checking)
        var movie = source.generatedFiles.first
        if movie == nil {
            do {
                movie = try await VideoGenerationService.resume(project: source, context: context, config: AppConfig.loadFromKeychain()) { progress($0.fraction) }
            } catch {
                checking.state = source.pendingJobID == nil ? .failed : .uncertain
                checking.error = error.localizedDescription
                try update(checking)
                throw error
            }
        }
        guard let movie else { throw BoardError("No existing result found. Check provider history.") }
        let take = try await media.preserve(movie.videoURL, name: source.name, render: movie.id)
        try complete(job, take: take)
    }

    func update(_ job: StoryboardJob) throws {
        try project.edit(checkpoint: false) { data in
            if let i = data.jobs.firstIndex(where: { $0.id == job.id }) { data.jobs[i] = job }
        }
    }

    func complete(_ job: StoryboardJob, take: StoryboardTake?, proposals: [StoryboardScene.Field: String] = [:]) throws {
        try project.edit { data in
            guard let index = data.jobs.firstIndex(where: { $0.id == job.id }) else { throw BoardError("Unknown submission.") }
            data.jobs[index].state = .completed
            data.jobs[index].error = nil
            data.queue.removeAll { $0.id == job.request?.id }
            if var take {
                take.key = job.key
                take.revision = job.revision
                take.request = job.request
                data.jobs[index].result = take
                if let i = data.scenes.firstIndex(where: { $0.id == job.sceneID }) {
                    if !data.scenes[i].sources[job.method, default: .init()].takes.contains(where: { $0.id == take.id }) {
                        data.scenes[i].sources[job.method, default: .init()].takes.append(take)
                    }
                    if !data.scenes[i].candidates.contains(take.id) { data.scenes[i].candidates.append(take.id) }
                }
            }
            if let i = data.scenes.firstIndex(where: { $0.id == job.sceneID }) {
                data.scenes[i].proposals.merge(proposals) { _, new in new }
            }
        }
    }
}
