import CoreGraphics
import CryptoKit
import Foundation

nonisolated enum BroadcastSourceKind: String, Codable, CaseIterable, Sendable {
    case window, display, camera, uvc, webRTC, microphone, gameAudio, image, video, animation
    /// `motion` is a MotionSwift composition drawn live. `animation` is a movie made by an
    /// earlier version. A `group` holds graphics that are placed and shown as one.
    case motion, group

    var isAudio: Bool { self == .microphone || self == .gameAudio }
    /// A live picture of people or places, which is cropped rather than stretched.
    var isCamera: Bool { [.camera, .uvc, .webRTC].contains(self) }
    var isFile: Bool { [.video, .image, .animation, .motion].contains(self) }
    /// Made in Staged Graphics rather than added as a source.
    var isGraphic: Bool { [.animation, .motion, .group].contains(self) }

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
        case .motion: "Graphic"
        case .group: "Combined graphic"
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
        case .animation, .motion: "sparkles.tv"
        case .group: "square.stack.3d.up"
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
    // Optional for older projects. Rotation is clockwise about the layer center.
    var opacity: Double?
    var rotation: Double?
    var layerOpacity: Double {
        get { opacity ?? 1 }
        set { opacity = newValue == 1 ? nil : min(1, max(0, newValue)) }
    }
    var angle: Double {
        get { rotation ?? 0 }
        set {
            var value = newValue.truncatingRemainder(dividingBy: 360)
            if value > 180 { value -= 360 }
            if value < -180 { value += 360 }
            rotation = value == 0 ? nil : value
        }
    }
    /// On the program canvas, in pixels.
    var sizeSummary: String {
        let frame = endFrame ?? frame
        return "\(Int((frame.width * CGFloat(BroadcastFrame.width)).rounded())) × \(Int((frame.height * CGFloat(BroadcastFrame.height)).rounded()))"
    }
    var appearanceSummary: String {
        "\(Int(angle.rounded()))°  ·  \(Int((layerOpacity * 100).rounded()))%"
    }
    var transformSummary: String { "\(sizeSummary)  ·  \(appearanceSummary)" }
    // Older projects explicitly stretched layers to their saved rectangles.
    var preserveAspectRatio: Bool?
    // Full-canvas artwork keeps its own placement when recalled by voice.
    // Older renders and title graphics follow the director's text position.
    var usesCanvasPlacement: Bool?
    /// Identifies the saved sources of a motion graphic. An edit gets a new revision,
    /// so what is on air stays as it is until the operator updates it.
    var revision: String?
    /// The audience app whose results the graphic shows, by code.
    var liveApp: String?
    var loops: Bool?
    /// The graphics of a group, in painter's order, placed inside its frame.
    var layers: [BroadcastSource]?

    func copy() -> Self {
        var duplicate = self
        duplicate.id = UUID()
        duplicate.layers = layers?.map { $0.copy() }
        return duplicate
    }

    /// This layer and everything inside it.
    var nested: [BroadcastSource] { [self] + (layers ?? []).flatMap(\.nested) }

    /// What the compositor draws. A group places its layers inside its own frame,
    /// moves them together, and lends them its transitions.
    var parts: [BroadcastSource] {
        guard kind == .group else { return [self] }
        func place(_ inner: CGRect, in outer: CGRect) -> CGRect {
            var rect = CGRect(x: outer.minX + inner.minX * outer.width, y: outer.minY + inner.minY * outer.height,
                              width: inner.width * outer.width, height: inner.height * outer.height)
            guard angle != 0 else { return rect }
            // Rotate in canvas pixels, since the two axes have different scales.
            let aspect = CGFloat(BroadcastFrame.width) / CGFloat(BroadcastFrame.height)
            let center = CGPoint(x: (rect.midX - outer.midX) * aspect, y: rect.midY - outer.midY)
                .applying(CGAffineTransform(rotationAngle: angle * .pi / 180))
            rect.origin = CGPoint(x: outer.midX + center.x / aspect - rect.width / 2,
                                  y: outer.midY + center.y - rect.height / 2)
            return rect
        }
        return (layers ?? []).flatMap(\.parts).map { layer in
            var part = layer
            part.isVisible = isVisible && layer.isVisible
            part.layerOpacity = layerOpacity * layer.layerOpacity
            part.angle = angle + layer.angle
            part.frame = place(layer.frame, in: frame)
            if endFrame != nil || layer.endFrame != nil {
                part.endFrame = place(layer.endFrame ?? layer.frame, in: endFrame ?? frame)
                if endFrame != nil { part.movementDuration = movementDuration }
            }
            if entry != .none { part.entry = entry }
            if exit != .none { part.exit = exit }
            if entry != .none || exit != .none { part.transitionDuration = transitionDuration }
            return part
        }
    }

    static func group(_ name: String, _ layers: [BroadcastSource]) -> Self {
        BroadcastSource(name: name, kind: .group, locator: "", usesCanvasPlacement: true, layers: layers)
    }

    /// Changes whenever the composition on disk does.
    static func revision(of folder: URL) throws -> String {
        let source = try Data(contentsOf: folder.appending(path: "src/Composition.tsx"))
        return SHA256.hash(data: source).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// How large a layer can get, and how far its corner can be from the canvas, in canvases.
    static let reach: CGFloat = 4

    /// A layer may hang over the edge of the canvas or leave it completely.
    /// The limits only keep a damaged project from producing absurd sizes.
    static func placed(_ rect: CGRect) -> CGRect {
        CGRect(x: min(reach, max(-reach, rect.origin.x)), y: min(reach, max(-reach, rect.origin.y)),
               width: min(reach, max(0.025, rect.size.width)), height: min(reach, max(0.025, rect.size.height)))
    }

    /// For areas that must stay inside, such as a crop or the director's text position.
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

    /// The scene as the engine sees it, without groups.
    var flattened: Self {
        var scene = self
        scene.sources = sources.flatMap(\.parts)
        return scene
    }
}

nonisolated struct BroadcastShow: Codable, Equatable, Sendable {
    // Keep platform-specific choices when a show moves between Mac and iPad.
    // The keys are stable permission IDs, never display strings or active tickets.
    struct DirectorSettings: Codable, Equatable, Sendable {
        var permissions: [String] = []
        // Kept false for projects opened in older builds.
        var updatesStreamDirectly = false
        var agent: String?
        var models: [String: String]?
        var useFoundationModels: Bool?
        /// The on-device model decides when to act and the agent only draws.
        var listensOnDevice: Bool?
    }

    var scenes = [BroadcastScene(name: "Scene 1")]
    var staged: [BroadcastSource] = []
    var output = BroadcastOutputSettings()
    var overlayArea = BroadcastSource.lowerThird
    var language = Locale.current.identifier
    var director: DirectorSettings?
    /// Audience apps made for this show.
    var apps: [LiveApp]?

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
        let sources = (show.scenes.flatMap(\.sources) + show.staged).flatMap(\.nested)
        guard Set(sources.map(\.id)).count == sources.count,
              show.staged.flatMap(\.parts).allSatisfy({ $0.kind.isFile }) else { throw CocoaError(.fileReadCorruptFile) }
        let base = package.resolvingSymlinksInPath().standardizedFileURL.path + "/"
        for item in (scenes.flatMap(\.sources) + show.staged).flatMap(\.nested) {
            guard item.frame == BroadcastSource.placed(item.frame),
                  item.crop == BroadcastSource.bounded(item.crop),
                  (0.01...3600).contains(item.movementDuration),
                  (0.01...60).contains(item.transitionDuration),
                  (0...2).contains(item.volume), (0...1).contains(item.layerOpacity), (-180...180).contains(item.angle),
                  item.endFrame.map({ $0 == BroadcastSource.placed($0) }) ?? true
            else { throw CocoaError(.fileReadCorruptFile) }
            if item.kind.isFile {
                let asset = package.appending(path: item.locator).resolvingSymlinksInPath().standardizedFileURL
                guard asset.path.hasPrefix(base) else { throw CocoaError(.fileReadCorruptFile) }
            }
            if item.kind == .webRTC, WHEPEndpoint.url(item.locator) == nil {
                throw CocoaError(.fileReadCorruptFile)
            }
        }
        return show.upgraded(in: package)
    }

    /// Graphics from earlier versions are movies. Where their MotionSwift sources are
    /// still in the project, draw those live instead so they can be edited.
    private func upgraded(in package: URL) -> Self {
        func upgrade(_ item: BroadcastSource) -> BroadcastSource {
            var item = item
            item.layers = item.layers?.map(upgrade)
            let path = item.locator.split(separator: "/")
            guard item.kind == .animation, path.count >= 4, path[0] == "Renders", path[1] == "Remotion",
                  UUID(uuidString: String(path[2])) != nil else { return item }
            let locator = "Remotion/\(path[2])"
            guard let revision = try? BroadcastSource.revision(of: package.appending(path: locator)) else { return item }
            item.kind = .motion
            item.locator = locator
            item.revision = revision
            return item
        }
        var show = self
        for index in show.scenes.indices { show.scenes[index].sources = show.scenes[index].sources.map(upgrade) }
        show.staged = staged.map(upgrade)
        if var settings = show.director {
            settings.updatesStreamDirectly = false
            settings.permissions = settings.permissions.filter { DirectorPermission(rawValue: $0) != nil }
            show.director = settings
        }
        show.lastCut?.sources = lastCut?.sources.map(upgrade) ?? []
        show.apps = apps?.filter(\.isValid)
        return show
    }

    func save(to package: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        try encoder.encode(self).write(to: package.appending(path: "Broadcast.json"), options: .atomic)
    }
}
