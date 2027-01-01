@preconcurrency import AVFoundation
import CoreImage
import MotionCore
#if os(macOS)
import AppKit
@preconcurrency import ScreenCaptureKit

@MainActor enum BroadcastDevices {
    static func options(for kind: BroadcastSourceKind) async throws -> [RecordingSource] {
        switch kind {
        case .camera, .uvc, .microphone:
            let devices = RecordingSources()
            devices.refreshDevices()
            if kind == .uvc { return devices.cameras.filter { $0.deviceTypeLabel == "Physical USB camera" } }
            return kind == .camera ? devices.cameras : devices.microphones
        case .window, .display:
            let devices = RecordingSources()
            try await devices.refresh()
            if kind == .display { return devices.displays }
            return devices.windows.filter { $0.bundleID != Bundle.main.bundleIdentifier }.map { window in
                var row = window
                // A window number can be reused by another process after relaunch.
                row.id += ":" + row.bundleID
                return row
            }
        case .gameAudio:
            let applications = NSWorkspace.shared.runningApplications
            return RecordingAudioTap.processes().keys.filter { $0 != Bundle.main.bundleIdentifier }.map { id in
                let name = applications.first(where: { $0.bundleIdentifier == id })?.localizedName ?? id
                return RecordingSource(id: id, name: name, kind: "gameAudio", bundleID: id)
            }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        default:
            return []
        }
    }
}

#endif

nonisolated struct BroadcastInputKey: Hashable, Sendable {
    let kind: BroadcastSourceKind
    let locator: String
    let revision: String?
    let liveApp: String?

    init(_ source: BroadcastSource) {
        kind = source.kind == .uvc ? .camera : source.kind
        locator = source.locator
        revision = source.kind == .motion ? source.revision : nil
        liveApp = source.kind == .motion ? source.liveApp : nil
    }
}

/// One input per physical device or file, even when both monitors use it.
nonisolated final class BroadcastInput: @unchecked Sendable {
    let key: BroadcastInputKey
    let samples = BroadcastSamples()
    private let clock: RecordingClock
    private let changed: @Sendable () -> Void
    private let lock = NSLock()
    private var issue: String?
    private var firstPresentation = 0.0
    private var preparedMovie: BroadcastMovie?
    private var preparedMotion: BroadcastMotion?
    private var liveData: LiveAppData?
    private var failed = false

    var problem: String? { lock.withLock { issue } }
    var movie: BroadcastMovie? { lock.withLock { preparedMovie } }
    var motion: BroadcastMotion? { lock.withLock { preparedMotion } }
    /// The newest results for a graphic that follows an audience app.
    var live: LiveAppData? {
        get { lock.withLock { liveData } }
        set { lock.withLock { liveData = newValue } }
    }

    // Live callbacks run ahead of the delayed program clock. A newly
    // connected source cannot be taken until its first sample is due.
    func isReady(at time: Double) -> Bool {
        lock.withLock { issue == nil && firstPresentation <= time + 0.000_001 }
    }

    /// The size of the newest picture, before cropping.
    func pictureSize(at time: Double) -> CGSize? {
        if let motion { return CGSize(width: motion.composition.width, height: motion.composition.height) }
        return (samples.image(at: time) ?? movie?.head.first?.image)?.extent.size
    }

    init(key: BroadcastInputKey, clock: RecordingClock, changed: @escaping @Sendable () -> Void) {
        self.key = key
        self.clock = clock
        self.changed = changed
        issue = "Preparing \(key.kind.title.lowercased())…"
    }

    func fail(_ message: String) {
        let first = lock.withLock {
            guard !failed else { return false }
            failed = true
            issue = message
            samples.clear()
            preparedMovie = nil
            preparedMotion = nil
            return true
        }
        if first { changed() }
    }

    private func accept(at time: Double = 0, _ write: () -> Void) {
        let ready = lock.withLock {
            guard !failed else { return false }
            write()
            let first = issue != nil
            if first { firstPresentation = time }
            issue = nil
            return first
        }
        if ready { changed() }
    }

    @concurrent func prepare(at package: URL) async throws {
        try Task.checkCancellation()
        let url = package.appending(path: key.locator).resolvingSymlinksInPath().standardizedFileURL
        guard url.path.hasPrefix(package.resolvingSymlinksInPath().standardizedFileURL.path + "/") else {
            throw CocoaError(.fileReadNoPermission)
        }
        if key.kind == .image {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let cg = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
            else { throw RecordingError.message("Cannot read this image.") }
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
            let orientation = properties?[kCGImagePropertyOrientation] as? Int32 ?? 1
            let image = CIImage(cgImage: cg).oriented(forExifOrientation: orientation)
            try Task.checkCancellation()
            accept { samples.append(image, at: 0) }
        } else if key.kind == .motion {
            let motion = try await BroadcastMotion(folder: url)
            try await motion.warm(live: live)
            try Task.checkCancellation()
            accept { preparedMotion = motion }
        } else {
            let movie = try await BroadcastMovie(url: url, animation: key.kind == .animation)
            try Task.checkCancellation()
            accept { preparedMovie = movie }
        }
    }

    func video(_ sample: CMSampleBuffer, clock sourceClock: CMClock? = nil, orientation: CGImagePropertyOrientation = .up) {
        guard let buffer = CMSampleBufferGetImageBuffer(sample),
              let time = clock.time(for: sample.presentationTimeStamp, clock: sourceClock) else { return }
        let image: CIImage
        if key.kind == .camera {
            // AVCapture can have fewer buffers than our 100 ms history needs.
            // Keep our own copy of the BGRA frame and return the device's
            // buffer before the next callback. ScreenCaptureKit has a
            // configured eight-surface queue and can stay zero-copy.
            guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
                  CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else {
                return fail("Cannot read this webcam’s video format.")
            }
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            guard let bytes = CVPixelBufferGetBaseAddress(buffer) else { return fail("Missing webcam image.") }
            let stride = CVPixelBufferGetBytesPerRow(buffer)
            let height = CVPixelBufferGetHeight(buffer)
            let color = CVImageBufferGetColorSpace(buffer)?.takeUnretainedValue() ?? CGColorSpace(name: CGColorSpace.sRGB)
            image = CIImage(bitmapData: Data(bytes: bytes, count: stride * height), bytesPerRow: stride,
                            size: CGSize(width: CVPixelBufferGetWidth(buffer), height: height), format: .BGRA8, colorSpace: color)
        } else {
            image = CIImage(cvPixelBuffer: buffer)
        }
        let oriented = image.oriented(orientation)
        accept(at: time) { samples.append(oriented, at: time) }
    }

    func remoteVideo(_ image: CIImage) {
        let time = clock.elapsed
        accept(at: time) { samples.append(image, at: time) }
    }

    func audio(_ sample: CMSampleBuffer, clock sourceClock: CMClock? = nil) {
        guard let time = clock.time(for: sample.presentationTimeStamp, clock: sourceClock) else { return }
        guard samples.append(sample, at: time) else {
            fail("Cannot convert \(key.kind.title.lowercased()) to stereo.")
            return
        }
        accept(at: time) {}
    }
}

#if os(macOS)
nonisolated private final class BroadcastScreen: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let input: BroadcastInput
    private var stream: SCStream?

    init(input: BroadcastInput) { self.input = input }

    func start() async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        let filter: SCContentFilter
        let size: CGSize
        if input.key.kind == .window {
            let parts = input.key.locator.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2, let window = content.windows.first(where: {
                String($0.windowID) == parts[0] && ($0.owningApplication?.bundleIdentifier ?? "") == parts[1]
            }) else { throw RecordingError.message("Window unavailable. Select a window again.") }
            filter = SCContentFilter(desktopIndependentWindow: window)
            size = window.frame.size
        } else {
            guard let display = content.displays.first(where: { String($0.displayID) == input.key.locator }) else {
                throw RecordingError.message("Display disconnected. Reconnect it and retry.")
            }
            let ownApp = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
            filter = SCContentFilter(display: display, excludingApplications: ownApp, exceptingWindows: [])
            size = display.frame.size
        }
        try Task.checkCancellation()
        let config = SCStreamConfiguration()
        let scale = min(1_280 / max(1, size.width), 720 / max(1, size.height))
        config.width = max(2, Int((size.width * scale).rounded()))
        config.height = max(2, Int((size.height * scale).rounded()))
        config.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        config.queueDepth = 8
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.shouldBeOpaque = false
        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        self.stream = stream
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: DispatchQueue(label: "rx.broadcast.screen"))
        try await stream.startCapture()
    }

    func stop() async { try? await stream?.stopCapture() }

    func stream(_ stream: SCStream, didStopWithError error: Error) { input.fail(error.localizedDescription) }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen else { return }
        if let info = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
           let status = info.first?[.status] as? Int {
            switch SCFrameStatus(rawValue: status) {
            case .complete: break
            case .blank, .stopped, .suspended:
                input.fail("Screen source unavailable. Re-select it or retry.")
                return
            default: return
            }
        }
        input.video(sample)
    }
}

#endif

/// Device sessions live on the main actor. Sample callbacks bypass that actor
/// and write straight to the corresponding producer's short history.
@MainActor final class BroadcastCapture {
    let input: BroadcastInput
    private var task: Task<Void, Never>?
    private var remote: WHEPReceiver?
    #if os(macOS)
    private var camera: SharedWebcamCameraCapture?
    private var mic: SharedWebcamMicrophoneCapture?
    private var tap: RecordingAudioTap?
    private var audioWatch: Task<Void, Never>?
    private var screen: BroadcastScreen?
    #else
    private var device: MobileBroadcastCapture?
    #endif

    init(input: BroadcastInput) { self.input = input }

    func start(package: URL) {
        task = Task { [weak self] in
            guard let self else { return }
            do {
                try Task.checkCancellation()
                try await begin(package)
            } catch {
                if !Task.isCancelled { input.fail(error.localizedDescription) }
            }
            if Task.isCancelled { stopDevices() }
        }
    }

    private func begin(_ package: URL) async throws {
        let id = input.key.locator
        switch input.key.kind {
        case .webRTC:
            let receiver = WHEPReceiver(input: input)
            remote = receiver
            try await receiver.start()
        #if os(macOS)
        case .window, .display:
            let stream = BroadcastScreen(input: input)
            try await stream.start()
            screen = stream
        case .camera, .uvc:
            guard await AVCaptureDevice.requestAccess(for: .video) else {
                throw RecordingError.message("Camera access denied. Enable Camera in System Settings.")
            }
            try Task.checkCancellation()
            let device = try SharedWebcamCameraCapture(
                deviceID: id, requestedFormat: CameraCaptureFormat(width: 1280, height: 720, fps: 30)
            )
            device.onVideoBuffer = { [weak device, input] sample, orientation in
                input.video(sample, clock: device?.session.synchronizationClock, orientation: orientation)
            }
            device.onFailure = { [input] _, message in input.fail(message) }
            await device.start()
            camera = device
        case .microphone:
            guard await AVCaptureDevice.requestAccess(for: .audio) else {
                throw RecordingError.message("Microphone access denied. Enable Microphone in System Settings.")
            }
            try Task.checkCancellation()
            let device = try SharedWebcamMicrophoneCapture(deviceID: id)
            device.onAudioBuffer = { [input] sample, clock in input.audio(sample, clock: clock) }
            device.onFailure = { [input] _, message in input.fail(message) }
            await device.start()
            mic = device
        case .gameAudio:
            guard let processes = RecordingAudioTap.processes()[id], !processes.isEmpty else {
                throw RecordingError.message("Game audio unavailable. Start the app and retry.")
            }
            tap = try RecordingAudioTap(processes: processes, excluding: false) { [input] in input.audio($0) }
            // Core Audio can keep delivering silence after the game quits.
            // A replacement process needs a new tap, even for the same bundle.
            audioWatch = Task.detached(priority: .utility) { [weak self] in
                let tapped = Set(processes)
                while self != nil {
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                    if tapped.isDisjoint(with: RecordingAudioTap.processes()[id] ?? []) {
                        await self?.gameExited()
                        return
                    }
                }
            }
        #else
        case .window, .display, .gameAudio:
            throw RecordingError.message("This source requires a Mac. Replace it with an available source.")
        case .camera, .uvc, .microphone:
            let capture = MobileBroadcastCapture(input: input)
            device = capture
            try await capture.start()
        #endif
        case .image, .animation, .video, .motion:
            try await input.prepare(at: package)
        case .group:
            // Groups are drawn as their layers and never captured.
            throw CocoaError(.featureUnsupported)
        }
    }

    func stop() {
        task?.cancel()
        task = nil
        stopDevices()
    }

    #if os(macOS)
    private func gameExited() {
        guard !Task.isCancelled else { return }
        input.fail("Game audio disconnected. Start the app and retry.")
        stopDevices()
    }

    #endif

    private func stopDevices() {
        remote?.stop()
        remote = nil
        #if os(macOS)
        audioWatch?.cancel()
        audioWatch = nil
        if let camera { Task { await camera.stop() } }
        if let mic { Task { await mic.stop() } }
        if let screen { Task { await screen.stop() } }
        tap?.stop()
        camera = nil
        mic = nil
        screen = nil
        tap = nil
        #else
        device?.stop()
        device = nil
        #endif
    }
}
