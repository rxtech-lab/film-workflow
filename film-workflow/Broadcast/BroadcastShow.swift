import CoreGraphics
import Foundation

nonisolated enum BroadcastSourceKind: String, Codable, CaseIterable, Sendable {
    case window, display, camera, uvc, webRTC, microphone, gameAudio, image, video, animation

    var isAudio: Bool { self == .microphone || self == .gameAudio }
    var isFile: Bool { self == .video || self == .image || self == .animation }

    var title: String {
        switch self {
        case .window: "Game or window"
        case .display: "Display"
        case .camera: "Webcam"
        case .uvc: "USB camera (UVC)"
        case .webRTC: "WebRTC (WHEP)"
        case .microphone: "Microphone"
        case .gameAudio: "Game audio"
        case .image: "Image"
        case .video: "Video"
        case .animation: "Remotion"
        }
    }
    var icon: String {
        switch self {
        case .window: "macwindow"
        case .display: "display"
        case .camera: "video"
        case .uvc: "cable.connector"
        case .webRTC: "network"
        case .microphone: "mic"
        case .gameAudio: "speaker.wave.2"
        case .image: "photo"
        case .video: "film"
        case .animation: "sparkles.tv"
        }
    }
}

nonisolated enum BroadcastTransition: String, Codable, Sendable, CaseIterable {
    case none, fade, slide
}

nonisolated struct BroadcastSource: Identifiable, Codable, Equatable, Sendable {
    static let full = CGRect(x: 0, y: 0, width: 1, height: 1)
    static let lowerThird = CGRect(x: 0.055, y: 0.73, width: 0.45, height: 0.20)
    var id = UUID()
    var name: String
    var kind: BroadcastSourceKind
    var locator: String
    // Coordinates are fractions of the canvas (or input, for crop), from top left.
    var frame = full
    var crop = full
    var endFrame: CGRect?
    var movementDuration = 1.5
    var entry = BroadcastTransition.none
    var exit = BroadcastTransition.none
    var transitionDuration = 0.35
    var isVisible = true
    var volume = 1.0
    // Older projects explicitly stretched layers to their saved rectangles.
    var preserveAspectRatio: Bool?
    // Full-canvas artwork keeps its own placement when recalled by voice.
    // Older renders and title graphics follow the director's text position.
    var usesCanvasPlacement: Bool?

    func copy() -> Self {
        var duplicate = self
        duplicate.id = UUID()
        return duplicate
    }

    static func bounded(_ rect: CGRect) -> CGRect {
        let w = min(1, max(0.025, rect.size.width))
        let h = min(1, max(0.025, rect.size.height))
        return CGRect(x: min(1 - w, max(0, rect.origin.x)), y: min(1 - h, max(0, rect.origin.y)),
                      width: w, height: h)
    }
}

nonisolated struct BroadcastScene: Identifiable, Codable, Equatable, Sendable {
    var id = UUID()
    var name: String
    // Painter's order. The source list presents these in reverse.
    var sources: [BroadcastSource] = []

    func duplicate(named name: String) -> Self {
        .init(name: name, sources: sources.map { $0.copy() })
    }
}

nonisolated struct BroadcastShow: Codable, Equatable, Sendable {
    // Keep platform-specific choices when a show moves between Mac and iPad.
    // The keys are stable permission IDs, never display strings or active tickets.
    struct DirectorSettings: Codable, Equatable, Sendable {
        var permissions: [String] = []
        var updatesStreamDirectly = false
        var agent: String?
        var models: [String: String]?
        var useFoundationModels: Bool?
    }

    var scenes = [BroadcastScene(name: "Scene 1")]
    var staged: [BroadcastSource] = []
    var output = BroadcastOutputSettings()
    var overlayArea = BroadcastSource.lowerThird
    var language = Locale.current.identifier
    var director: DirectorSettings?

    // Keep the last cut separate from unpublished edits. Never restore active outputs,
    // live overlays, capture state, transcript or director authorization.
    var lastCut: BroadcastScene?

    static func load(from package: URL) throws -> Self {
        let file = package.appending(path: "Broadcast.json")
        guard FileManager.default.fileExists(atPath: file.path) else { return Self() }
        let show = try JSONDecoder().decode(Self.self, from: Data(contentsOf: file))
        let scenes = show.scenes + [show.lastCut].compactMap { $0 }
        guard !show.scenes.isEmpty, Set(show.scenes.map(\.id)).count == show.scenes.count,
              show.overlayArea == BroadcastSource.bounded(show.overlayArea) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let sources = show.scenes.flatMap(\.sources) + show.staged
        guard Set(sources.map(\.id)).count == sources.count,
              show.staged.allSatisfy({ $0.kind.isFile }) else { throw CocoaError(.fileReadCorruptFile) }
        let base = package.resolvingSymlinksInPath().standardizedFileURL.path + "/"
        for item in scenes.flatMap(\.sources) + show.staged {
            guard item.frame == BroadcastSource.bounded(item.frame),
                  item.crop == BroadcastSource.bounded(item.crop),
                  (0.01...3600).contains(item.movementDuration),
                  (0.01...60).contains(item.transitionDuration),
                  (0...2).contains(item.volume),
                  item.endFrame.map({ $0 == BroadcastSource.bounded($0) }) ?? true
            else { throw CocoaError(.fileReadCorruptFile) }
            if item.kind.isFile {
                let asset = package.appending(path: item.locator).resolvingSymlinksInPath().standardizedFileURL
                guard asset.path.hasPrefix(base) else { throw CocoaError(.fileReadCorruptFile) }
            }
            if item.kind == .webRTC, WHEPEndpoint.url(item.locator) == nil {
                throw CocoaError(.fileReadCorruptFile)
            }
        }
        return show
    }

    func save(to package: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        try encoder.encode(self).write(to: package.appending(path: "Broadcast.json"), options: .atomic)
    }
}
