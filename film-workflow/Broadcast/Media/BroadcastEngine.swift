@preconcurrency import AVFoundation
import CoreImage
import Foundation

@MainActor final class BroadcastEngine {
    typealias Preview = @MainActor @Sendable (CGImage, CGImage) -> Void
    typealias Levels = @MainActor @Sendable (BroadcastPeaks, Double) -> Void
    private let package: URL
    private let onFrame: @Sendable (BroadcastFrame) -> Void
    private let onPreview: Preview
    private let onLevels: Levels
    private let onIssues: @MainActor @Sendable ([UUID: String]) -> Void
    private var captures: [BroadcastInputKey: BroadcastCapture] = [:]
    private var program = BroadcastScene(name: "")
    private var preview = BroadcastScene(name: "")
    private var standby: [BroadcastSource] = []
    /// A muted input stays connected: its meter keeps moving, and it is back the moment it is unmuted.
    private var sources: [BroadcastSource] {
        (program.sources + preview.sources + standby).flatMap(\.parts).filter { $0.isVisible || $0.kind.isAudio }
    }
    private var live: [String: LiveAppData] = [:]
    private var render: BroadcastRenderer?

    init(packageURL: URL, onFrame: @escaping @Sendable (BroadcastFrame) -> Void,
         onPreview: @escaping Preview, onLevels: @escaping Levels = { _, _ in }, onIssues: @escaping @MainActor @Sendable ([UUID: String]) -> Void) {
        package = packageURL
        self.onFrame = onFrame
        self.onPreview = onPreview
        self.onLevels = onLevels
        self.onIssues = onIssues
    }

    func start() {
        guard render == nil else { return }
        let renderer = BroadcastRenderer(onFrame: onFrame, onPreview: onPreview, onLevels: onLevels)
        render = renderer
        renderer.sketch = sketch
        renderer.start()
        reconcile()
    }

    func update(program: BroadcastScene, preview: BroadcastScene, standby: [BroadcastSource] = []) {
        self.program = program
        self.preview = preview
        self.standby = standby
        reconcile()
    }

    /// New results reach the graphics that follow the app on their next frame.
    func setLive(_ data: LiveAppData?, for app: String) {
        live[app] = data
        for capture in captures.values where capture.input.key.liveApp == app { capture.input.live = data }
    }

    func retry() { reconcile(retry: true) }

    // Off-screen scenes may not have a capture yet. A missing issue alone
    // does not mean that this device (or its replacement) has produced data.
    func isReady(_ source: BroadcastSource) -> Bool {
        if source.kind == .group {
            let parts = source.parts
            return source.isVisible && !parts.isEmpty && parts.allSatisfy { !$0.isVisible || isReady($0) }
        }
        guard source.isVisible, let render, let input = captures[BroadcastInputKey(source)]?.input else { return false }
        return input.isReady(at: render.presentationTime)
    }

    /// The picture's own proportions, once the source has produced one.
    func pictureSize(of source: BroadcastSource) -> CGSize? {
        guard let render else { return nil }
        return captures[BroadcastInputKey(source)]?.input.pictureSize(at: render.presentationTime)
    }

    /// Drawn over the preview only.
    var sketch: BroadcastSketchPicture? { didSet { render?.sketch = sketch } }

    private func reconcile(retry: Bool = false) {
        guard let render else { return }
        let keys = Set(sources.map(BroadcastInputKey.init))
        for (key, capture) in captures where !keys.contains(key) || (retry && capture.input.problem != nil) {
            capture.stop()
            captures.removeValue(forKey: key)
        }
        for key in keys where captures[key] == nil {
            let input = BroadcastInput(key: key, clock: render.clock) { [weak self] in
                Task { @MainActor [weak self] in self?.reportIssues() }
            }
            input.live = key.liveApp.flatMap { live[$0] }
            let capture = BroadcastCapture(input: input)
            captures[key] = capture
            capture.start(package: package)
        }
        render.update(program: program.flattened, preview: preview.flattened, inputs: captures.mapValues(\.input))
        reportIssues()
    }

    private func reportIssues() {
        guard render != nil else { return }
        var issues: [UUID: String] = [:]
        for source in program.sources + preview.sources + standby where source.isVisible {
            for part in source.parts where part.isVisible {
                guard let issue = captures[BroadcastInputKey(part)]?.input.problem else { continue }
                issues[part.id] = issue
                issues[source.id] = issue
            }
        }
        onIssues(issues)
    }

    func stop() {
        render?.stop()
        render = nil
        captures.values.forEach { $0.stop() }
        captures.removeAll()
    }
}

/// Render the audience's picture once. The two output sinks enqueue that
/// exact buffer. Monitor conversion has its own two-slot queue, so a busy UI
/// never stalls capture, audio or either output.
nonisolated final class BroadcastRenderer: @unchecked Sendable {
    let clock = RecordingClock()
    private let presentationDelay = 3 / Double(BroadcastFrame.fps)
    var presentationTime: Double { max(0, clock.elapsed - presentationDelay) }
    private let queue = DispatchQueue(label: "rx.broadcast.render", qos: .userInteractive)
    private let monitors = DispatchQueue(label: "rx.broadcast.monitors", qos: .userInitiated)
    private let previewSlot = DispatchSemaphore(value: 2)
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let color = CGColorSpace(name: CGColorSpace.sRGB)!
    private let programPicture = BroadcastPicture()
    private let editPicture = BroadcastPicture()
    private let onFrame: @Sendable (BroadcastFrame) -> Void
    private let onPreview: BroadcastEngine.Preview
    private let onLevels: BroadcastEngine.Levels
    /// Peaks of the frames the monitors skipped, so a short burst is never missed. Render queue only.
    private var peaks = BroadcastPeaks()
    private var timer: DispatchSourceTimer?
    private var pool: CVPixelBufferPool?
    private var lastTick = -1
    private let lock = NSLock()
    private var snapshot: (BroadcastScene, BroadcastScene, BroadcastPicture.Inputs)?

    init(onFrame: @escaping @Sendable (BroadcastFrame) -> Void, onPreview: @escaping BroadcastEngine.Preview,
         onLevels: @escaping BroadcastEngine.Levels = { _, _ in }) {
        self.onFrame = onFrame
        self.onPreview = onPreview
        self.onLevels = onLevels
        let attributes: [String: Any] = [
            kCVPixelBufferWidthKey as String: BroadcastFrame.width,
            kCVPixelBufferHeightKey as String: BroadcastFrame.height,
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool)
    }

    private var drawing: BroadcastSketchPicture?
    var sketch: BroadcastSketchPicture? {
        get { lock.withLock { drawing } }
        set { lock.withLock { drawing = newValue } }
    }

    func update(program: BroadcastScene, preview: BroadcastScene, inputs: BroadcastPicture.Inputs) {
        lock.withLock { snapshot = (program, preview, inputs) }
    }

    func start() {
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        // Allow three frame intervals for the microphone, camera and screen
        // callbacks to arrive. Always quantize against the hardware clock.
        clock.reset()
        timer.schedule(deadline: .now() + presentationDelay, repeating: 1 / Double(BroadcastFrame.fps), leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let tick = Int((presentationTime * Double(BroadcastFrame.fps)).rounded())
            guard tick > lastTick else { return }
            lastTick = tick
            autoreleasepool { self.draw(tick: tick) }
        }
        self.timer = timer
        timer.resume()
    }

    func stop() { timer?.cancel(); timer = nil }
    deinit { timer?.cancel() }

    func draw(tick: Int) {
        guard let (program, preview, inputs) = lock.withLock({ snapshot }), let pool else { return }
        var pixel: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixel) == kCVReturnSuccess, let pixel else { return }
        let time = CMTime(value: Int64(tick), timescale: CMTimeScale(BroadcastFrame.fps))
        let image = programPicture.compose(program, inputs: inputs, time: time.seconds)
        context.render(image, to: pixel, bounds: BroadcastCompositor.canvas, colorSpace: color)
        let tracks: [(BroadcastSamples, Double)] = program.sources.compactMap { source in
            guard source.isVisible, source.kind.isAudio,
                  let input = inputs[BroadcastInputKey(source)], input.problem == nil else { return nil }
            return (input.samples, source.volume)
        }
        let frame = BroadcastFrame(video: pixel, audio: BroadcastSamples.mix(tick: tick, tracks: tracks), time: time)
        onFrame(frame)
        var heard = BroadcastPeaks(left: BroadcastSamples.peak(frame.audio, channel: 0),
                                   right: BroadcastSamples.peak(frame.audio, channel: 1))
        for (key, input) in inputs where key.kind.isAudio {
            heard.inputs[key] = input.problem == nil ? input.samples.peak(tick: tick) : 0
        }
        peaks.merge(heard)
        guard previewSlot.wait(timeout: .now()) == .success else { return }
        let levels = peaks
        peaks = BroadcastPeaks()
        monitors.async { [self] in
            autoreleasepool {
                let sketch = sketch
                var scene = preview
                if let sketch, let replaced = sketch.replaces, sketch.isVisible {
                    scene.sources.removeAll { $0.kind == .motion && $0.locator == replaced }
                }
                var edit = editPicture.compose(scene, inputs: inputs, time: time.seconds)
                if let drawing = sketch?.image(at: time.seconds) { edit = drawing.composited(over: edit) }
                let live = CIImage(cvPixelBuffer: frame.video, options: [.colorSpace: color])
                guard let a = context.createCGImage(live, from: BroadcastCompositor.canvas),
                      let b = context.createCGImage(edit, from: BroadcastCompositor.canvas)
                else { previewSlot.signal(); return }
                Task { @MainActor [onPreview, onLevels, previewSlot] in
                    defer { previewSlot.signal() }
                    onPreview(a, b)
                    onLevels(levels, time.seconds)
                }
            }
        }
    }
}
