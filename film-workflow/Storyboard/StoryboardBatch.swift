import CryptoKit
import Foundation

struct BoardBatch {
    struct Entry: Identifiable {
        var scene: StoryboardScene
        var request: StoryboardRefinement?
        var model: String
        var director: String
        var prompt: String
        var images: [String]
        var key: String
        var cached: StoryboardTake?
        var id: UUID { scene.id }
        var group: String { scene.method.rawValue + (model.isEmpty ? "" : " · " + model) }
    }
    var snapshot: StoryboardBoard
    var entries: [Entry] = []
    var blocked: [UUID: String] = [:]
    var design: StoryboardDesign?
    var version: StoryboardDesign.Version?
    var instruction: String?
    var isPlanningDesigns = false
    var catalog: [PickableModel]

    func model(_ preferred: String, capability: String) throws -> String {
        let models = catalog.filter { $0.capability == capability }
        if preferred.isEmpty, let choice = models.first(where: \.isPreferred) ?? models.first { return choice.id }
        guard models.contains(where: { $0.id == preferred }) else {
            throw BoardError("No available \(capability) model for this selection. Sign in or change Models.")
        }
        return preferred
    }

    func estimate(_ id: String) -> String {
        guard let price = catalog.first(where: { $0.id == id })?.estimate else { return "Estimate unavailable" }
        return "\(price.pointsPerUnit) credits per \(price.unit)"
    }

    mutating func add(_ original: StoryboardScene, request: StoryboardRefinement?, force: Bool, storage: ProjectStorage) {
        do { entries.append(try entry(original, request: request, force: force, storage: storage)) }
        catch { blocked[original.id] = error.localizedDescription }
    }

    func entry(_ original: StoryboardScene, request: StoryboardRefinement?, force: Bool, storage: ProjectStorage) throws -> Entry {
        var scene = original
        guard !snapshot.jobs.contains(where: { $0.sceneID == scene.id && ($0.state == .running || $0.state == .uncertain) })
        else { throw BoardError("Check the previous job before submitting again.") }
        if let method = request?.method { scene.method = method }
        if let model = request?.imageModel { scene.source.imageModel = model }
        if let model = request?.videoModel { scene.source.videoModel = model }
        var images = request?.images ?? []
        var prompt = [snapshot.style, scene.action, scene.camera, scene.source.prompt, request?.note ?? ""]
        var pins: [String] = []
        for id in scene.pins.keys.sorted(by: { $0.uuidString < $1.uuidString }) {
            guard let design = snapshot.designs.first(where: { $0.id == id }),
                  let version = design.versions.first(where: { $0.id == scene.pins[id] }) else { throw BoardError("Missing design version.") }
            images += version.images
            pins.append(version.id.uuidString)
            prompt.append(version.description)
        }
        for path in images where !FileManager.default.isReadableFile(atPath: storage.absoluteURL(for: path).path) {
            throw BoardError("A reference is missing. Replace it before submission.")
        }
        let text = prompt.filter { !$0.isEmpty }.joined(separator: "\n")
        let video = scene.source.video
        var chosen = ""
        var director = ""
        if request != nil || (scene.method == .generate && !video && !images.isEmpty) {
            director = try model(snapshot.director, capability: "chat")
        }
        switch scene.method {
        case .generate:
            guard !text.isEmpty else { throw BoardError("Describe this shot before generating.") }
            var preferred = video ? scene.source.videoModel : scene.source.imageModel
            if preferred.isEmpty { preferred = video ? snapshot.videoModel : snapshot.imageModel }
            chosen = try model(preferred, capability: video ? "video" : "image")
            if video {
                let family = VeoModelFamily.from(chosen)
                guard snapshot.width * 9 == snapshot.height * 16 || snapshot.width * 16 == snapshot.height * 9 else {
                    throw BoardError("Video generation requires 16:9 or 9:16.")
                }
                guard images.isEmpty || (family.supportsReferenceImages && images.count <= family.maxReferenceImages)
                else { throw BoardError("This model supports \(family.supportsReferenceImages ? family.maxReferenceImages : 0) reference images.") }
                let durations = family.durations(resolution: .r720p, usingReferenceImages: !images.isEmpty)
                guard durations.contains(where: { $0.seconds * snapshot.fps == scene.frames }) else {
                    throw BoardError("Supported durations at 720p are \(durations.map(\.rawValue).joined(separator: ", ")) seconds.")
                }
            }
        case .remotion, .sequence, .video:
            if request != nil { chosen = director }
            else if scene.method == .video { throw BoardError("Choose library footage.") }
            else if scene.source.project == nil { throw BoardError("Link a project first.") }
        }
        let settings = [text, chosen, director, String(video), String(scene.frames), String(snapshot.fps),
                        String(snapshot.width), String(snapshot.height), scene.method.rawValue, scene.source.project?.uuidString ?? ""]
        let key = Data(SHA256.hash(data: try JSONEncoder().encode(settings + pins + images))).base64EncodedString()
        let cached = force || scene.method != .generate ? nil : scene.source.takes.last { $0.key == key }
        return Entry(scene: scene, request: request, model: chosen, director: director, prompt: text,
                     images: images, key: key, cached: cached)
    }
}
