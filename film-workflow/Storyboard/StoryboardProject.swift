import Foundation
import SwiftData

struct BoardError: LocalizedError {
    var message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct StoryboardTiming: Equatable {
    struct Span: Identifiable, Equatable {
        let id: UUID
        let start: Int
        let frames: Int
        var end: Int { start + frames }
    }

    let spans: [Span]
    var total: Int { spans.last?.end ?? 0 }
    func at(_ frame: Int) -> Span? { spans.first { frame >= $0.start && frame < $0.end } }

    init(_ scenes: [StoryboardScene]) {
        var start = 0
        spans = scenes.map {
            defer { start += $0.frames }
            return Span(id: $0.id, start: start, frames: $0.frames)
        }
    }

    static func frames(_ durations: [Double], fps: Int) throws -> [Int] {
        var boundary = 0
        var seconds = 0.0
        return try durations.map { duration in
            seconds += duration
            guard duration.isFinite, duration * Double(fps) >= 1, seconds <= 86400, (1...240).contains(fps)
            else { throw BoardError("Use positive durations of at least one frame and a film under 24 hours.") }
            let end = Int((seconds * Double(fps)).rounded())
            defer { boundary = end }
            return end - boundary
        }
    }
}

struct StoryboardDesign: Identifiable, Codable, Equatable {
    enum Kind: String, Codable, CaseIterable {
        case character = "Characters", background = "Backgrounds", item = "Items", style = "Art direction"
    }
    struct Version: Identifiable, Codable, Equatable {
        var id = UUID()
        var description: String
        var images: [String] = []
    }
    var id = UUID()
    var kind: Kind
    var name: String
    var characterID: UUID?
    var versions: [Version] = []
    var approvedID: UUID?
    var approved: Version? { versions.first { $0.id == approvedID } }
}

enum StoryboardMethod: String, Codable, CaseIterable {
    case generate = "Generate", remotion = "Remotion", video = "Video", sequence = "Sequence"
    var symbol: String {
        switch self {
        case .generate: "sparkles"
        case .remotion: "atom"
        case .video: "video"
        case .sequence: "film.stack"
        }
    }
}

struct StoryboardTake: Identifiable, Codable, Equatable {
    var id = UUID()
    var asset: UUID
    var label: String
    var source: UUID?
    var render: UUID?
    var signature: String?
    var key: String?
    var revision: UUID?
    var request: StoryboardRefinement?
}

struct StoryboardSource: Codable, Equatable {
    enum Framing: String, Codable, CaseIterable { case fit, fill, crop }
    var project: UUID?
    var composition = ""
    var takes: [StoryboardTake] = []
    var selectedID: UUID?
    var trim = 0.0
    var audio = false
    var framing = Framing.fit
    var zoom = 1.0
    var offset = 0.0
    var video = false
    var imageModel = ""
    var videoModel = ""
    var prompt = ""
    var ignoredSignature: String?
    var selected: StoryboardTake? { takes.first { $0.id == selectedID } }
}

struct StoryboardRefinement: Codable, Identifiable, Equatable {
    var id = UUID()
    var sceneID: UUID
    var note = ""
    var images: [String] = []
    var method: StoryboardMethod?
    var imageModel: String?
    var videoModel: String?
}

struct StoryboardJob: Codable, Identifiable, Equatable {
    enum State: String, Codable { case running, failed, uncertain, completed, cancelled }
    var id = UUID()
    var sceneID: UUID
    var revision: UUID
    var method: StoryboardMethod
    var model: String
    var key: String
    var request: StoryboardRefinement?
    var generationProject: UUID?
    var providerID: String?
    var settings: StoryboardScene?
    var submittedPrompt: String?
    var output: [Int]?
    var state = State.running
    var error: String?
    var result: StoryboardTake?
}

struct StoryboardScene: Identifiable, Codable, Equatable {
    enum Field: String, Codable, CaseIterable {
        case title, action, camera, frames, method, references, prompt, imageModel, videoModel, source, trim, audio, medium, composition
    }
    var id = UUID()
    var title: String
    var frames: Int
    var action = ""
    var camera = ""
    var method = StoryboardMethod.generate
    var sources: [StoryboardMethod: StoryboardSource] = [:]
    var pins: [UUID: UUID] = [:]
    var ignoredDesigns: [UUID: UUID] = [:]
    var locks: Set<Field> = []
    var proposals: [Field: String] = [:]
    var candidates: [UUID] = []
    var source: StoryboardSource {
        get { sources[method] ?? StoryboardSource() }
        set { sources[method] = newValue }
    }
    var selected: StoryboardTake? { source.selected }
    var alternatives: [StoryboardTake] { sources.values.flatMap(\.takes).filter { candidates.contains($0.id) } }

    mutating func select(_ take: StoryboardTake) {
        guard let pair = sources.first(where: { $0.value.takes.contains(where: { $0.id == take.id }) }) else { return }
        method = pair.key
        source.selectedID = take.id
        source.project = take.source
        source.ignoredSignature = nil
        if let request = take.request {
            if let model = request.imageModel { source.imageModel = model }
            if let model = request.videoModel { source.videoModel = model }
        }
        candidates.removeAll { $0 == take.id }
        locks.formUnion([.source, .method])
    }

    mutating func apply(_ field: Field, value: String, board: StoryboardBoard, suggestion: Bool) throws {
        if suggestion && (locks.contains(field) || selected != nil || field == .source || field == .composition) {
            proposals[field] = value
            return
        }
        switch field {
        case .title: title = value
        case .action: action = value
        case .camera: camera = value
        case .frames:
            guard let count = Int(value), (1...86400 * board.fps).contains(count) else { throw BoardError("Invalid frame count.") }
            frames = count
        case .method:
            guard let new = StoryboardMethod(rawValue: value) else { throw BoardError("Unknown method.") }
            method = new
        case .references:
            pins = [:]
            for name in value.split(separator: ",") {
                let design = try board.resolve(String(name))
                guard let version = design.approvedID else { throw BoardError("Approve \(design.name) first.") }
                pins[design.id] = version
            }
        case .composition: source.composition = value
        case .prompt: source.prompt = value
        case .imageModel: source.imageModel = value
        case .videoModel: source.videoModel = value
        case .medium: source.video = value.lowercased() == "video"
        case .trim:
            guard let seconds = Double(value), seconds.isFinite, (0...86400).contains(seconds) else { throw BoardError("Invalid trim.") }
            source.trim = seconds
        case .audio: source.audio = value == "true"
        case .source:
            guard let id = UUID(uuidString: value) else { throw BoardError("Choose a valid library source.") }
            if method == .video {
                let take = StoryboardTake(asset: id, label: "Library")
                source.takes.append(take)
                select(take)
            } else { source.project = id }
        }
        proposals[field] = nil
        if !suggestion { locks.insert(field) }
    }
}

struct StoryboardBoard: Codable, Equatable {
    var format = 1
    var revision = UUID()
    var brief = ""
    var script = ""
    var style = ""
    var references: [String] = []
    var target = 0
    var width = 1920
    var height = 1080
    var fps = 30
    var director = ""
    var imageModel = ""
    var videoModel = ""
    var designs: [StoryboardDesign] = []
    var scenes: [StoryboardScene] = []
    var queue: [StoryboardRefinement] = []
    var jobs: [StoryboardJob] = []
    var timing: StoryboardTiming { StoryboardTiming(scenes) }
    var seconds: Double { Double(timing.total) / Double(fps) }

    func resolve(_ name: String) throws -> StoryboardDesign {
        let search = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let found = designs.filter { $0.id == UUID(uuidString: search) || $0.name.localizedCaseInsensitiveCompare(search) == .orderedSame }
        guard found.count == 1 else { throw BoardError("Clarify “\(name)” using one approved design ID.") }
        return found[0]
    }

    func affected(by design: UUID) -> [StoryboardScene] { scenes.filter { $0.pins[design] != nil } }

    func updates(_ scene: StoryboardScene) -> [StoryboardDesign] {
        designs.filter { design in
            guard let pin = scene.pins[design.id], let current = design.approvedID else { return false }
            return pin != current && scene.ignoredDesigns[design.id] != current
        }
    }

    mutating func enqueue(_ request: StoryboardRefinement) {
        queue.removeAll { $0.sceneID == request.sceneID }
        queue.append(request)
    }

    mutating func split(_ id: UUID, at frames: Int) throws {
        guard let i = scenes.firstIndex(where: { $0.id == id }), frames > 0, frames < scenes[i].frames
        else { throw BoardError("Split inside the scene, leaving at least one frame on each side.") }
        var next = scenes[i]
        next.id = UUID()
        next.frames -= frames
        next.locks.insert(.frames)
        for method in Array(next.sources.keys) {
            next.sources[method]?.trim += Double(frames) / Double(fps)
        }
        scenes[i].frames = frames
        scenes[i].locks.insert(.frames)
        scenes.insert(next, at: i + 1)
    }

    func validated() throws -> Self {
        guard format == 1, (1...240).contains(fps), (1...16384).contains(width), (1...16384).contains(height),
              scenes.allSatisfy({ (1...86400 * fps).contains($0.frames) }),
              Set(scenes.map(\.id)).count == scenes.count,
              timing.total <= 86400 * fps else { throw BoardError("Unsupported or invalid storyboard data.") }
        return self
    }
}

struct StoryboardRevision: Identifiable, Codable {
    var id: UUID
    var date: Date
    var data: Data
}

@Model
final class StoryboardProject: GroupableProject {
    var id = UUID()
    var name: String
    var createdAt = Date()
    var updatedAt = Date()
    var groupID: UUID?
    var data: Data
    var history = Data()
    @Transient private var cachedBoard: StoryboardBoard?
    @Transient private var cachedBytes: Data?
    @Transient var saveError: String?
    @Transient private var undoTarget = BoardUndoTarget()

    init(name: String, board: StoryboardBoard = .init(), group: UUID? = nil) throws {
        self.name = name
        groupID = group
        data = try JSONEncoder().encode(board.validated())
    }

    func read() throws -> StoryboardBoard {
        let bytes = data
        if let cachedBoard, cachedBytes == bytes { return cachedBoard }
        let decoded = try JSONDecoder().decode(StoryboardBoard.self, from: bytes).validated()
        cachedBoard = decoded
        cachedBytes = bytes
        return decoded
    }

    var board: StoryboardBoard { (try? read()) ?? StoryboardBoard() }
    var revisions: [StoryboardRevision] { (try? JSONDecoder().decode([StoryboardRevision].self, from: history)) ?? [] }

    func edit(undo: UndoManager? = nil, checkpoint: Bool = true, _ change: (inout StoryboardBoard) throws -> Void) throws {
        let previous = try read()
        var next = previous
        try change(&next)
        guard previous != next else { return }
        next.revision = UUID()
        let encoded = try JSONEncoder().encode(next.validated())
        let original = data, snapshots = history, date = updatedAt
        let lastCheckpoint = revisions.first?.date ?? .distantPast
        if checkpoint && (lastCheckpoint.timeIntervalSinceNow < -5 || previous.scenes.count != next.scenes.count ||
                          previous.designs != next.designs || previous.jobs != next.jobs) {
            let snapshot = StoryboardRevision(id: previous.revision, date: date, data: data)
            history = try JSONEncoder().encode([snapshot] + revisions.prefix(24))
        }
        data = encoded
        updatedAt = Date()
        do { try modelContext?.save() }
        catch {
            data = original
            history = snapshots
            updatedAt = date
            throw error
        }
        undo?.registerUndo(withTarget: undoTarget) { [weak self, weak undo] _ in
            do { try self?.restore(previous, undo: undo) }
            catch { self?.saveError = error.localizedDescription }
        }
        undo?.setActionName("Edit Storyboard")
    }

    func restore(_ snapshot: StoryboardBoard, undo: UndoManager?) throws {
        try edit(undo: undo) { board in
            let jobs = board.jobs
            board = snapshot
            board.jobs = jobs
            for job in jobs where job.state == .completed {
                guard let result = job.result, let index = board.scenes.firstIndex(where: { $0.id == job.sceneID }),
                      !board.scenes[index].sources[job.method, default: .init()].takes.contains(where: { $0.id == result.id }) else { continue }
                board.scenes[index].sources[job.method, default: .init()].takes.append(result)
                board.scenes[index].candidates.append(result.id)
            }
            board.queue.removeAll { item in jobs.contains { $0.request?.id == item.id && $0.state == .completed } }
        }
    }
}

private final class BoardUndoTarget {}

