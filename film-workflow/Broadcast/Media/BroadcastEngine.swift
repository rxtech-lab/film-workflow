@preconcurrency import AVFoundation
import CoreImage
import Foundation

@MainActor final class BroadcastEngine {
    typealias Preview = @MainActor @Sendable (CGImage, CGImage) -> Void
    private let package: URL
    private let onFrame: @Sendable (BroadcastFrame) -> Void
    private let onPreview: Preview
    private let onIssues: @MainActor @Sendable ([UUID: String]) -> Void
    private var captures: [BroadcastInputKey: BroadcastCapture] = [:]
    private var program = BroadcastScene(name: "")
    private var preview = BroadcastScene(name: "")
    private var standby: [BroadcastSource] = []
    private var sources: [BroadcastSource] { (program.sources + preview.sources + standby).filter(\.isVisible) }
    private var render: BroadcastRenderer?

    init(packageURL: URL, onFrame: @escaping @Sendable (BroadcastFrame) -> Void,
         onPreview: @escaping Preview, onIssues: @escaping @MainActor @Sendable ([UUID: String]) -> Void) {
        package = packageURL
        self.onFrame = onFrame
        self.onPreview = onPreview
        self.onIssues = onIssues
    }

    func start() {
        guard render == nil else { return }
        let renderer = BroadcastRenderer(onFrame: onFrame, onPreview: onPreview)
        render = renderer
        renderer.start()
        reconcile()
    }

    func update(program: BroadcastScene, preview: BroadcastScene, standby: [BroadcastSource] = []) {
        self.program = program
        self.preview = preview
        self.standby = standby
        reconcile()
    }

    func retry() { reconcile(retry: true) }

    // Off-screen scenes may not have a capture yet. A missing issue alone
    // does not mean that this device (or its replacement) has produced data.
    func isReady(_ source: BroadcastSource) -> Bool {
        guard source.isVisible, let render, let input = captures[BroadcastInputKey(source)]?.input else { return false }
        return input.isReady(at: render.presentationTime)
    }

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
            let capture = BroadcastCapture(input: input)
            captures[key] = capture
            capture.start(package: package)
        }
        render.update(program: program, preview: preview, inputs: captures.mapValues(\.input))
        reportIssues()
    }

    private func reportIssues() {
        guard render != nil else { return }
        var issues: [UUID: String] = [:]
        for source in sources {
            if let issue = captures[BroadcastInputKey(source)]?.input.problem { issues[source.id] = issue }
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
    private var timer: DispatchSourceTimer?
    private var pool: CVPixelBufferPool?
    private var lastTick = -1
    private let lock = NSLock()
    private var snapshot: (BroadcastScene, BroadcastScene, BroadcastPicture.Inputs)?

    init(onFrame: @escaping @Sendable (BroadcastFrame) -> Void, onPreview: @escaping BroadcastEngine.Preview) {
        self.onFrame = onFrame
        self.onPreview = onPreview
        let attributes: [String: Any] = [
            kCVPixelBufferWidthKey as String: BroadcastFrame.width,
            kCVPixelBufferHeightKey as String: BroadcastFrame.height,
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool)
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
        guard previewSlot.wait(timeout: .now()) == .success else { return }
        monitors.async { [self] in
            autoreleasepool {
                let edit = editPicture.compose(preview, inputs: inputs, time: time.seconds)
                let live = CIImage(cvPixelBuffer: frame.video, options: [.colorSpace: color])
                guard let a = context.createCGImage(live, from: BroadcastCompositor.canvas),
                      let b = context.createCGImage(edit, from: BroadcastCompositor.canvas)
                else { previewSlot.signal(); return }
                Task { @MainActor [onPreview, previewSlot] in
                    defer { previewSlot.signal() }
                    onPreview(a, b)
                }
            }
        }
    }
}
