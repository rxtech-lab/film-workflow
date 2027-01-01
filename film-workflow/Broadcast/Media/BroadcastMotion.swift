import CoreImage
import Foundation
import MotionCore
import MotionPortable
import MotionRender
import MotionRuntime
import OSLog
import SkiaKit

/// A MotionSwift composition, compiled once and drawn live. Nothing is encoded:
/// every layer that shows it owns a renderer and draws the frame it needs, so an
/// edit or a new vote reaches the picture without rendering a movie first.
nonisolated final class BroadcastMotion: @unchecked Sendable {
    static let entry = "src/index.ts"
    static let logger = Logger(subsystem: "com.rxlab.film-workflow", category: "BroadcastMotion")

    let bundle: String
    let composition: Composition
    let publicDirectory: URL
    private let lock = NSLock()
    private var spare: BroadcastStage?

    var duration: Double { Double(composition.durationInFrames) / composition.fps }

    /// Reads the sources once. Later edits on disk get their own revision and input.
    init(folder: URL) async throws {
        let folder = folder.standardizedFileURL
        publicDirectory = folder.appending(path: "public", directoryHint: .isDirectory)
        let publicDirectory = publicDirectory
        (bundle, composition) = try await Self.onLargeStack {
            let files = try PortableCompiler.sources(in: folder).filter { $0.key.hasPrefix("src/") }
            let bundle = try GraphLinker.link(PortableCompiler().compile(files: files, entry: Self.entry))
            let catalog = try MediaSource.withPublicDirectory(publicDirectory) { try Runtime(bundle: bundle).compositions() }
            guard let main = catalog.first(where: { $0.id == "Main" }) ?? catalog.first else {
                throw MotionError("The graphic does not register a composition.")
            }
            try main.validate()
            return (bundle, main)
        }
    }

    /// Hands out a renderer that has already drawn its opening frame, and starts
    /// warming the next one. Taking a graphic must not wait for a JavaScript VM.
    func stage(live: LiveAppData?) -> BroadcastStage {
        let ready = lock.withLock {
            defer { spare = nil }
            return spare
        }
        let stage = ready ?? BroadcastStage(self, live: live)
        lock.withLock { spare = BroadcastStage(self, live: live) }
        return stage
    }

    func warm(live: LiveAppData?) async throws {
        let stage = BroadcastStage(self, live: live)
        while !stage.isReady {
            if let problem = stage.problem { throw MotionError(problem) }
            try await Task.sleep(for: .milliseconds(10))
        }
        lock.withLock { spare = stage }
    }

    /// Draws sample frames across the whole graphic, so a design that breaks half
    /// way through is rejected before it is staged.
    func check(live: LiveAppData?) async throws {
        let last = composition.durationInFrames - 1
        let frames = Set((0...8).map { $0 * last / 8 }).sorted()
        _ = try await pictures(frames, live: live)
    }

    /// Exact frames, outside live playback.
    func pictures(_ frames: [Int], live: LiveAppData? = nil) async throws -> [CIImage] {
        let props = try LiveAppData.props(live)
        return try await Self.onLargeStack { [self] in
            try MediaSource.withPublicDirectory(publicDirectory) {
                let renderer = try MotionPainter(bundle, composition)
                return try frames.map { frame in try autoreleasepool { try renderer.picture(frame, props: props) } }
            }
        }
    }

    /// The compiler and React recurse deeply. Cooperative threads are too small.
    static func onLargeStack<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { continuation in
            let thread = Thread { autoreleasepool { continuation.resume(with: Result { try work() }) } }
            thread.name = "rx.broadcast.motion.compile"
            thread.stackSize = 8 << 20
            thread.qualityOfService = .userInitiated
            thread.start()
        }
    }
}

/// One JavaScript runtime and one Skia surface, confined to the thread that made them.
nonisolated private final class MotionPainter {
    private let runtime: Runtime
    private let renderer: Renderer
    private let composition: Composition
    private static let color = CGColorSpace(name: CGColorSpace.sRGB)!

    init(_ bundle: String, _ composition: Composition) throws {
        self.composition = composition
        runtime = try Runtime(bundle: bundle, timeoutInMilliseconds: 5_000, retainsModules: true)
        do { renderer = try Renderer(width: composition.width, height: composition.height, backend: .gpu) }
        catch { renderer = try Renderer(width: composition.width, height: composition.height, backend: .cpu) }
    }

    func picture(_ frame: Int, props: String) throws -> CIImage {
        try renderer.draw(runtime.frame(composition: composition, number: frame, props: props), composition: composition)
        // `videoFrame()` skips this copy, but it is opaque: the camera behind would turn black.
        let width = renderer.pixelWidth, height = renderer.pixelHeight
        guard let provider = CGDataProvider(data: try renderer.pixels() as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: width * 4, space: Self.color,
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        else { throw MotionError("Cannot read the drawn graphic.") }
        return CIImage(cgImage: image)
    }
}

/// Playback of one graphic in one monitor. The compositor asks for a time and
/// never waits: a dedicated thread draws a few frames ahead, skips frames that
/// are already late, and sleeps once a finished graphic holds its last frame.
nonisolated final class BroadcastStage: @unchecked Sendable {
    private struct Picture {
        let frame: Int
        let version: Int
        let image: CIImage
    }

    private static let ahead = 3
    /// New results glide to their value instead of jumping.
    private static let glide = 0.6

    private let state: State
    private let composition: Composition

    /// Outlives the stage by at most one frame, so the thread never keeps it alive.
    private final class State: @unchecked Sendable {
        let condition = NSCondition()
        var pictures: [Picture] = []
        var wanted = 0
        var loops = false
        var version = 0
        var props: String
        var problem: String?
        var stopped = false

        init(props: String) { self.props = props }

        func next(last: Int) -> (frame: Int, version: Int, props: String)? {
            condition.lock()
            defer { condition.unlock() }
            while !stopped {
                for step in 0...BroadcastStage.ahead {
                    let frame = loops ? (wanted + step) % (last + 1) : min(last, wanted + step)
                    if !pictures.contains(where: { $0.frame == frame && $0.version == version }) {
                        return (frame, version, props)
                    }
                }
                condition.wait()
            }
            return nil
        }
    }

    // Render queue only.
    private var target: LiveAppData?
    private var shown: LiveAppData?
    private var origin: LiveAppData?
    private var changed = 0.0

    var isReady: Bool { state.condition.withLock { !state.pictures.isEmpty } }
    var problem: String? { state.condition.withLock { state.problem } }

    init(_ motion: BroadcastMotion, live: LiveAppData?) {
        composition = motion.composition
        target = live
        shown = live
        let state = State(props: (try? LiveAppData.props(live)) ?? "{}")
        self.state = state
        // The thread must not hold the motion: the motion holds a spare stage, whose
        // thread only ends once that stage is released.
        let (bundle, composition, folder) = (motion.bundle, motion.composition, motion.publicDirectory)
        let thread = Thread { MediaSource.withPublicDirectory(folder) { Self.run(bundle, composition, state) } }
        thread.name = "rx.broadcast.motion"
        thread.stackSize = 8 << 20
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    deinit {
        state.condition.withLock {
            state.stopped = true
            state.condition.broadcast()
        }
    }

    private static func run(_ bundle: String, _ composition: Composition, _ state: State) {
        let last = composition.durationInFrames - 1
        do {
            let painter = try MotionPainter(bundle, composition)
            while let job = state.next(last: last) {
                let image = try autoreleasepool { try painter.picture(job.frame, props: job.props) }
                state.condition.withLock {
                    // Keep the picture on screen until its replacement exists.
                    state.pictures.removeAll { $0.frame == job.frame && $0.version <= job.version }
                    state.pictures.append(Picture(frame: job.frame, version: job.version, image: image))
                }
            }
        } catch {
            // A graphic that is already on air keeps its last picture.
            BroadcastMotion.logger.error("Live graphic stopped: \(String(describing: error), privacy: .public)")
            state.condition.withLock { state.problem = String(describing: error) }
        }
    }

    /// The newest picture due at `elapsed`, or nil before the first one exists.
    func image(at elapsed: Double, live: LiveAppData? = nil, looping: Bool = false) -> CIImage? {
        let props = glide(to: live, at: elapsed)
        let last = composition.durationInFrames - 1
        let position = Int((max(0, elapsed) * composition.fps + 0.000_1).rounded(.down))
        let frame = looping ? position % (last + 1) : min(last, position)
        return state.condition.withLock {
            if let props, props != state.props {
                state.props = props
                state.version += 1
            }
            state.wanted = frame
            state.loops = looping
            let due = state.pictures.filter { looping || $0.frame <= frame }
            let exact = due.filter { $0.frame == frame }.max { $0.version < $1.version }
            // Late: hold the latest picture before this one, across a loop if needed.
            func age(_ picture: Picture) -> Int { looping ? (frame - picture.frame + last + 1) % (last + 1) : frame - picture.frame }
            let best = exact ?? due.min { (age($0), -$0.version) < (age($1), -$1.version) } ?? state.pictures.first
            state.pictures.removeAll { picture in
                guard picture.frame != best?.frame || picture.version != best?.version else { return false }
                let lead = looping ? (picture.frame - frame + last + 1) % (last + 1) : picture.frame - frame
                return lead < 0 || lead > Self.ahead || (lead == 0 && picture.version < state.version)
            }
            state.condition.signal()
            return best?.image
        }
    }

    /// The exact frame of a looping graphic exists.
    func isDrawn(at elapsed: Double) -> Bool {
        let frame = Int((max(0, elapsed) * composition.fps + 0.000_1).rounded(.down)) % composition.durationInFrames
        return state.condition.withLock { state.pictures.contains { $0.frame == frame } }
    }

    /// Returns new props while the numbers are moving, and nil once they settle.
    private func glide(to live: LiveAppData?, at time: Double) -> String? {
        if live != target {
            origin = shown
            target = live
            changed = time
        }
        guard shown != target else { return nil }
        let progress = min(1, max(0, (time - changed) / Self.glide))
        shown = progress >= 1 ? target : target?.blended(from: origin, progress: 1 - pow(1 - progress, 3))
        return try? LiveAppData.props(shown)
    }
}
