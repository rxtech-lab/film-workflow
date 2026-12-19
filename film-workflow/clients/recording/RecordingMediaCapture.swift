@preconcurrency import AVFoundation
import CoreMedia
import Foundation
import ImageIO
@preconcurrency import ScreenCaptureKit

/// The same host-clock mapping is used by screen, device, audio and event producers.
nonisolated final class RecordingClock: @unchecked Sendable {
    private let lock = NSLock()
    private var origin = CMClockGetTime(CMClockGetHostTimeClock()).seconds
    private var pauseStart: Double?
    private var pausedDuration: Double = 0
    func reset() { lock.lock(); defer { lock.unlock() }; origin = hostNow; pauseStart = nil; pausedDuration = 0 }
    private var hostNow: Double { CMClockGetTime(CMClockGetHostTimeClock()).seconds }
    var elapsed: Double { lock.lock(); defer { lock.unlock() }; return max(0, (pauseStart ?? hostNow) - origin - pausedDuration) }
    var isPaused: Bool { lock.lock(); defer { lock.unlock() }; return pauseStart != nil }
    func pause() { lock.lock(); defer { lock.unlock() }; if pauseStart == nil { pauseStart = hostNow } }
    func resume() { lock.lock(); defer { lock.unlock() }; if let start = pauseStart { pausedDuration += hostNow - start; pauseStart = nil } }
    func time(for sample: CMTime, clock: CMClock? = nil) -> Double? {
        let host = clock.map { CMSyncConvertTime(sample, from: $0, to: CMClockGetHostTimeClock()) } ?? sample
        lock.lock(); defer { lock.unlock() }
        guard pauseStart == nil else { return nil }
        let value = host.seconds - origin - pausedDuration
        return value.isFinite && value >= 0 ? value : nil
    }
}

nonisolated final class RecordingMediaWriter: @unchecked Sendable {
    let url: URL
    let isVideo: Bool
    let clock: RecordingClock
    private let queue = DispatchQueue(label: "rx.recording.writer")
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var firstTime: Double?
    private var lastTime: Double = 0
    private var lastPresentationTime: Double = -1
    private var pixelWidth = 0, pixelHeight = 0
    private var error: String?
    private var finished = false
    private var accepting = true
    private var lastVideoBuffer: CMSampleBuffer?
    private var heartbeat: DispatchSourceTimer?
    private var writtenFrames = 0
    private var droppedFrames = 0
    private var reportedFirstSample = false
    var onLevel: (@Sendable (Double) -> Void)?
    var onDBFS: (@Sendable (Double) -> Void)?
    var onFailure: (@Sendable (String) -> Void)?
    var onFirstSampleAccepted: (@Sendable (Int, Int) -> Void)?
    var expectedDimensions: (width: Int, height: Int)?
    var nominalFrameDuration: Double = 1.0 / 60
    private var lastMeter = 0.0
    init(url: URL, video: Bool, clock: RecordingClock) { self.url = url; self.isVideo = video; self.clock = clock }
    func append(_ buffer: CMSampleBuffer, sourceClock: CMClock? = nil) {
        guard CMSampleBufferDataIsReady(buffer), let time = clock.time(for: buffer.presentationTimeStamp, clock: sourceClock) else { return }
        queue.async { [self] in
            guard accepting, !finished, error == nil, time > lastPresentationTime, let format = CMSampleBufferGetFormatDescription(buffer) else { return }
            do {
                if !isVideo, time - lastMeter > 0.08 {
                    lastMeter = time
                    let db = RecordingAudioMeter.dBFS(buffer)
                    onDBFS?(db)
                    onLevel?(RecordingAudioMeter.normalized(fromDBFS: db))
                }
                if isVideo, writer == nil, let expected = expectedDimensions {
                    let dims = CMVideoFormatDescriptionGetDimensions(format)
                    if Int(dims.width) != expected.width || Int(dims.height) != expected.height {
                        return
                    }
                }
                if writer == nil {
                    let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
                    writer.movieFragmentInterval = CMTime(seconds: 2, preferredTimescale: 600)
                    let settings: [String: Any]
                    if isVideo {
                        let size = CMVideoFormatDescriptionGetDimensions(format); pixelWidth = Int(size.width); pixelHeight = Int(size.height)
                        settings = [AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: pixelWidth, AVVideoHeightKey: pixelHeight]
                    } else {
                        guard let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee else { return }
                        settings = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48000, AVNumberOfChannelsKey: asbd.mChannelsPerFrame, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false]
                    }
                    let input = AVAssetWriterInput(mediaType: isVideo ? .video : .audio, outputSettings: settings, sourceFormatHint: format)
                    input.expectsMediaDataInRealTime = true
                    guard writer.canAdd(input) else { throw RecordingError.message("This input format cannot be recorded.") }
                    writer.add(input)
                    guard writer.startWriting() else { throw writer.error ?? RecordingError.message("Could not start recording writer.") }
                    writer.startSession(atSourceTime: .zero)
                    self.writer = writer; self.input = input; firstTime = time
                    if isVideo {
                        let timer = DispatchSource.makeTimerSource(queue: queue)
                        timer.schedule(deadline: .now() + 0.5, repeating: 0.5)
                        timer.setEventHandler { [weak self] in
                            guard let self, !clock.isPaused, clock.elapsed - lastTime >= 0.4 else { return }
                            appendHeldFrame(at: clock.elapsed)
                        }
                        heartbeat = timer; timer.resume()
                    }
                }
                guard let input, let firstTime else { return }
                guard input.isReadyForMoreMediaData else {
                    droppedFrames += 1
                    return
                }
                var count = 0
                CMSampleBufferGetSampleTimingInfoArray(buffer, entryCount: 0, arrayToFill: nil, entriesNeededOut: &count)
                var timings = Array(repeating: CMSampleTimingInfo(), count: max(1, count))
                CMSampleBufferGetSampleTimingInfoArray(buffer, entryCount: timings.count, arrayToFill: &timings, entriesNeededOut: &count)
                let shift = CMTime(seconds: time - firstTime, preferredTimescale: 1_000_000) - buffer.presentationTimeStamp
                for index in timings.indices { timings[index].presentationTimeStamp = timings[index].presentationTimeStamp + shift; timings[index].decodeTimeStamp = .invalid }
                var copy: CMSampleBuffer?
                guard CMSampleBufferCreateCopyWithNewTiming(allocator: kCFAllocatorDefault, sampleBuffer: buffer, sampleTimingEntryCount: timings.count, sampleTimingArray: &timings, sampleBufferOut: &copy) == noErr, let copy else { return }
                guard input.append(copy) else { throw writer?.error ?? RecordingError.message("Recording input failed.") }
                writtenFrames += 1
                lastPresentationTime = time
                if isVideo { lastVideoBuffer = buffer }
                let duration = buffer.duration.isNumeric && buffer.duration.seconds > 0 ? buffer.duration.seconds : (isVideo ? nominalFrameDuration : 0)
                lastTime = max(lastTime, time + duration)
                if !reportedFirstSample {
                    reportedFirstSample = true
                    onFirstSampleAccepted?(pixelWidth, pixelHeight)
                }
            } catch { self.error = error.localizedDescription; onFailure?(error.localizedDescription) }
        }
    }
    // ScreenCaptureKit can stop producing complete frames while the picture is
    // static. Hold the last image so media duration and recovery fragments keep
    // following the shared clock, including a static final section.
    private func appendHeldFrame(at time: Double) {
        guard accepting, !finished, error == nil, isVideo, let buffer = lastVideoBuffer,
              let input, input.isReadyForMoreMediaData, let firstTime, time > lastTime else { return }
        var timing = CMSampleTimingInfo(duration: CMTime(seconds: nominalFrameDuration, preferredTimescale: 60_000), presentationTimeStamp: CMTime(seconds: time - firstTime, preferredTimescale: 1_000_000), decodeTimeStamp: .invalid)
        var copy: CMSampleBuffer?
        guard CMSampleBufferCreateCopyWithNewTiming(allocator: kCFAllocatorDefault, sampleBuffer: buffer, sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleBufferOut: &copy) == noErr, let copy else { return }
        if input.append(copy) { lastPresentationTime = time; lastTime = time + nominalFrameDuration }
        else { error = writer?.error?.localizedDescription ?? "Could not preserve a static video frame."; onFailure?(error!) }
    }
    func endSegment() {
        let end = clock.elapsed
        queue.async { [self] in appendHeldFrame(at: max(0, end - nominalFrameDuration)); accepting = false; heartbeat?.cancel(); heartbeat = nil }
    }
    deinit { heartbeat?.cancel() }
    func snapshot() -> (Double, Double, Int, Int)? { queue.sync { firstTime.map { ($0, max(0, lastTime - $0), pixelWidth, pixelHeight) } } }
    func metrics() -> (written: Int, dropped: Int) { queue.sync { (writtenFrames, droppedFrames) } }
    func finish() async throws -> (start: Double, duration: Double, width: Int, height: Int)? {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                appendHeldFrame(at: max(0, clock.elapsed - nominalFrameDuration)); accepting = false; heartbeat?.cancel(); heartbeat = nil
                finished = true
                guard let writer, let firstTime else { continuation.resume(returning: nil); return }
                input?.markAsFinished()
                writer.finishWriting { [self] in
                    if let error = writer.error ?? self.error.map({ RecordingError.message($0) }) { continuation.resume(throwing: error) }
                    else { continuation.resume(returning: (firstTime, max(0.001, lastTime - firstTime), pixelWidth, pixelHeight)) }
                }
            }
        }
    }
}

nonisolated final class RecordingScreenStream: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let writer: RecordingMediaWriter
    private(set) var stream: SCStream!
    var onFailure: (@Sendable (String) -> Void)?
    init(filter: SCContentFilter, configuration: SCStreamConfiguration, writer: RecordingMediaWriter) throws {
        self.writer = writer
        super.init()
        stream = SCStream(filter: filter, configuration: configuration, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: DispatchQueue(label: "rx.recording.screen"))
    }
    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, CMSampleBufferGetImageBuffer(sampleBuffer) != nil else { return }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]], let raw = attachments.first?[.status] as? Int, raw != SCFrameStatus.complete.rawValue { return }
        writer.append(sampleBuffer)
    }
    func stream(_ stream: SCStream, didStopWithError error: Error) { onFailure?(error.localizedDescription) }
}

nonisolated final class RecordingDeviceCapture: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    let session = AVCaptureSession()
    let deviceID: String
    private let audioWriter: RecordingMediaWriter?
    let writer: RecordingMediaWriter
    var onFailure: (@Sendable (String) -> Void)?
    private var errorObserver: NSObjectProtocol?
    init(deviceID: String, writer: RecordingMediaWriter, fps: Int = 30, audioWriter: RecordingMediaWriter? = nil) throws {
        self.writer = writer; self.deviceID = deviceID; self.audioWriter = audioWriter; super.init()
        errorObserver = NotificationCenter.default.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil) { [weak self] notification in
            self?.onFailure?((notification.userInfo?[AVCaptureSessionErrorKey] as? Error)?.localizedDescription ?? "The capture device stopped unexpectedly.")
        }
        guard let device = AVCaptureDevice(uniqueID: deviceID) else { throw RecordingError.message("The selected device is unavailable.") }
        let input = try AVCaptureDeviceInput(device: device)
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        guard session.canAddInput(input) else { throw RecordingError.message("This device is already in use.") }
        session.addInput(input)
        if writer.isVideo {
            let output = AVCaptureVideoDataOutput(); output.alwaysDiscardsLateVideoFrames = true
            output.setSampleBufferDelegate(self, queue: DispatchQueue(label: "rx.recording.camera"))
            guard session.canAddOutput(output) else { throw RecordingError.message("Cannot capture this camera.") }; session.addOutput(output)
            if let frameDuration = SharedWebcamCameraCapture.resolvedFrameDuration(
                forTargetFPS: fps,
                in: device.activeFormat.videoSupportedFrameRateRanges
            ) {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }
                device.activeVideoMinFrameDuration = frameDuration
                device.activeVideoMaxFrameDuration = frameDuration
                if frameDuration.isNumeric && frameDuration.seconds > 0 {
                    writer.nominalFrameDuration = frameDuration.seconds
                }
            }
        }
        if !writer.isVideo || audioWriter != nil {
            let output = AVCaptureAudioDataOutput(); output.setSampleBufferDelegate(self, queue: DispatchQueue(label: "rx.recording.microphone"))
            guard session.canAddOutput(output) else { throw RecordingError.message("Cannot capture this microphone.") }; session.addOutput(output)
        }
    }
    deinit { if let errorObserver { NotificationCenter.default.removeObserver(errorObserver) } }
    func start() async { await Task.detached { [self] in session.startRunning() }.value }
    func stop() async { await Task.detached { [self] in session.stopRunning() }.value }
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) { (output is AVCaptureAudioDataOutput ? audioWriter ?? writer : writer).append(sampleBuffer, sourceClock: session.synchronizationClock) }
}

/// Shared camera pipeline used from preview through Stop so the selected camera
/// is configured once before preview and never reopened when recording starts.
nonisolated final class SharedWebcamCameraCapture: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    nonisolated struct FrameRateRangeSpec: Sendable, Equatable {
        let minFrameRate: Double
        let maxFrameRate: Double
        let minFrameDuration: CMTime
        let maxFrameDuration: CMTime
    }

    let session = AVCaptureSession()
    let deviceID: String
    let deviceName: String
    private let stateLock = NSLock()
    private let videoQueue = DispatchQueue(label: "rx.recording.webcam.video", qos: .userInteractive)
    private var activeWriter: RecordingMediaWriter?
    private var _configuredFormat: CameraCaptureFormat?
    private var _appliedFrameDuration: CMTime?
    private var _formatGeneration: UInt64 = 1
    private var _hasDeliveredPreviewFrame = false
    private var errorObserver: NSObjectProtocol?
    private var disconnectObserver: NSObjectProtocol?
    var onPreviewReady: (@Sendable (CameraCaptureFormat, UInt64) -> Void)?
    var onFreshVideoFrame: (@Sendable (Int, Int) -> Void)?
    var onVideoBuffer: (@Sendable (CMSampleBuffer, CGImagePropertyOrientation) -> Void)?
    var onFailure: (@Sendable (String, String) -> Void)?

    var configuredFormat: CameraCaptureFormat? {
        stateLock.lock(); defer { stateLock.unlock() }
        return _configuredFormat
    }

    var appliedFrameDuration: CMTime? {
        stateLock.lock(); defer { stateLock.unlock() }
        return _appliedFrameDuration
    }

    var formatGeneration: UInt64 {
        stateLock.lock(); defer { stateLock.unlock() }
        return _formatGeneration
    }

    init(deviceID: String, requestedFormat: CameraCaptureFormat?) throws {
        guard let device = AVCaptureDevice(uniqueID: deviceID) else {
            throw RecordingError.message("The selected camera is disconnected.")
        }
        self.deviceID = deviceID
        self.deviceName = device.localizedName
        super.init()

        let input = try AVCaptureDeviceInput(device: device)
        session.beginConfiguration()
        guard session.canAddInput(input) else {
            session.commitConfiguration()
            throw RecordingError.message("\(device.localizedName) is unavailable or already in use.")
        }
        session.addInput(input)

        let output = AVCaptureVideoDataOutput()
        output.alwaysDiscardsLateVideoFrames = true
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        output.setSampleBufferDelegate(self, queue: videoQueue)
        guard session.canAddOutput(output) else {
            session.commitConfiguration()
            throw RecordingError.message("Cannot capture video from \(device.localizedName).")
        }
        session.addOutput(output)
        session.commitConfiguration()

        let applied = try Self.applyFormat(requestedFormat, to: device)
        _configuredFormat = applied.format
        _appliedFrameDuration = applied.frameDuration

        errorObserver = NotificationCenter.default.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil) { [weak self] notification in
            guard let self else { return }
            let message = (notification.userInfo?[AVCaptureSessionErrorKey] as? Error)?.localizedDescription ?? "\(self.deviceName) stopped unexpectedly."
            self.onFailure?(self.deviceID, message)
        }
        disconnectObserver = NotificationCenter.default.addObserver(forName: AVCaptureDevice.wasDisconnectedNotification, object: device, queue: nil) { [weak self] _ in
            guard let self else { return }
            self.onFailure?(self.deviceID, "\(self.deviceName) was disconnected.")
        }
    }

    deinit {
        if let errorObserver { NotificationCenter.default.removeObserver(errorObserver) }
        if let disconnectObserver { NotificationCenter.default.removeObserver(disconnectObserver) }
    }

    func attachWriter(_ writer: RecordingMediaWriter?) {
        stateLock.lock()
        activeWriter = writer
        stateLock.unlock()
    }

    func reconfigureFormat(_ requestedFormat: CameraCaptureFormat?) throws -> (format: CameraCaptureFormat?, generation: UInt64) {
        guard let device = AVCaptureDevice(uniqueID: deviceID) else {
            throw RecordingError.message("\(deviceName) is disconnected.")
        }
        let applied = try Self.applyFormat(requestedFormat, to: device)
        stateLock.lock()
        _formatGeneration &+= 1
        let gen = _formatGeneration
        _configuredFormat = applied.format
        _appliedFrameDuration = applied.frameDuration
        _hasDeliveredPreviewFrame = false
        stateLock.unlock()
        return (applied.format, gen)
    }

    func start() async {
        await Task.detached { [self] in
            if !session.isRunning { session.startRunning() }
        }.value
    }

    func stop() async {
        attachWriter(nil)
        await Task.detached { [self] in
            if session.isRunning { session.stopRunning() }
        }.value
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard CMSampleBufferDataIsReady(sampleBuffer), let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer) else { return }
        let dims = CMVideoFormatDescriptionGetDimensions(formatDesc)
        let width = Int(dims.width), height = Int(dims.height)

        let writer: RecordingMediaWriter?
        let readyPayload: (CameraCaptureFormat, UInt64)?
        stateLock.lock()
        writer = activeWriter
        if !_hasDeliveredPreviewFrame, width > 0, height > 0 {
            let expected = _configuredFormat
            if expected == nil || (expected?.width == width && expected?.height == height) {
                _hasDeliveredPreviewFrame = true
                let fps = expected?.fps ?? 30
                let actual = CameraCaptureFormat(
                    width: width,
                    height: height,
                    fps: fps,
                    exactFPS: expected?.exactFPS
                )
                _configuredFormat = actual
                readyPayload = (actual, _formatGeneration)
            } else {
                readyPayload = nil
            }
        } else {
            readyPayload = nil
        }
        stateLock.unlock()

        if let readyPayload {
            onPreviewReady?(readyPayload.0, readyPayload.1)
        }
        if width > 0, height > 0 {
            onFreshVideoFrame?(width, height)
        }
        writer?.append(sampleBuffer, sourceClock: session.synchronizationClock)
        let orientation = Self.imageOrientation(from: connection)
        onVideoBuffer?(sampleBuffer, orientation)
    }

    static func imageOrientation(from connection: AVCaptureConnection) -> CGImagePropertyOrientation {
        imageOrientation(rotationAngle: connection.videoRotationAngle, isMirrored: connection.isVideoMirrored)
    }

    /// Maps an `AVCaptureConnection` rotation angle (degrees clockwise) and mirroring flag
    /// into the corresponding EXIF/Vision `CGImagePropertyOrientation`.
    static func imageOrientation(rotationAngle: CGFloat, isMirrored: Bool) -> CGImagePropertyOrientation {
        let normalized = ((Int((rotationAngle / 90.0).rounded()) * 90) % 360 + 360) % 360
        switch (normalized, isMirrored) {
        case (0, false): return .up
        case (0, true): return .upMirrored
        case (90, false): return .right
        case (90, true): return .rightMirrored
        case (180, false): return .down
        case (180, true): return .downMirrored
        case (270, false): return .left
        case (270, true): return .leftMirrored
        default: return isMirrored ? .upMirrored : .up
        }
    }

    static func resolvedFrameDuration(forTargetFPS fps: Int, in ranges: [AVFrameRateRange]) -> CMTime? {
        resolvedFrameDuration(
            forTargetFPS: fps,
            in: ranges.map {
                FrameRateRangeSpec(
                    minFrameRate: $0.minFrameRate,
                    maxFrameRate: $0.maxFrameRate,
                    minFrameDuration: $0.minFrameDuration,
                    maxFrameDuration: $0.maxFrameDuration
                )
            }
        )
    }

    /// Resolves a `CMTime` frame duration that is guaranteed to lie inside a supported
    /// `AVFrameRateRange`'s `[minFrameDuration, maxFrameDuration]` bounds. UVC cameras
    /// frequently advertise discrete non-integer ranges such as `1000000 / 30000030`
    /// where setting exact `1 / 30` throws `NSInvalidArgumentException`.
    static func resolvedFrameDuration(forTargetFPS fps: Int, in ranges: [FrameRateRangeSpec]) -> CMTime? {
        guard fps > 0 else { return nil }
        let targetFPS = Double(fps)
        let tolerance = 0.5
        let matching = ranges.filter { range in
            range.minFrameDuration.isNumeric &&
                range.maxFrameDuration.isNumeric &&
                CMTimeCompare(range.minFrameDuration, range.maxFrameDuration) <= 0 &&
                range.minFrameRate - tolerance <= targetFPS &&
                targetFPS <= range.maxFrameRate + tolerance
        }
        guard let best = matching.min(by: { lhs, rhs in
            let lhsDist = Self.distance(from: targetFPS, to: lhs)
            let rhsDist = Self.distance(from: targetFPS, to: rhs)
            return lhsDist < rhsDist
        }) else {
            return nil
        }
        let desired = CMTime(value: 1, timescale: Int32(fps))
        if CMTimeCompare(desired, best.minFrameDuration) < 0 {
            return best.minFrameDuration
        }
        if CMTimeCompare(desired, best.maxFrameDuration) > 0 {
            return best.maxFrameDuration
        }
        return desired
    }

    /// Builds the actual applied `CameraCaptureFormat` (carrying exact fractional FPS)
    /// from the clamped duration actually applied to the device, falling back to the
    /// active device duration or closest supported range when dimensions-only matching
    /// could not set the requested frame rate.
    static func appliedCaptureFormat(
        width: Int,
        height: Int,
        requestedFPS: Int,
        appliedFrameDuration: CMTime?,
        activeDeviceFrameDuration: CMTime? = nil,
        supportedRanges: [FrameRateRangeSpec]
    ) -> (format: CameraCaptureFormat, frameDuration: CMTime?) {
        let effectiveDuration: CMTime?
        let exactFPS: Double?
        if let appliedFrameDuration, appliedFrameDuration.isNumeric, appliedFrameDuration.seconds > 0 {
            effectiveDuration = appliedFrameDuration
            exactFPS = 1.0 / appliedFrameDuration.seconds
        } else if let activeDeviceFrameDuration, activeDeviceFrameDuration.isNumeric, activeDeviceFrameDuration.seconds > 0 {
            effectiveDuration = activeDeviceFrameDuration
            exactFPS = 1.0 / activeDeviceFrameDuration.seconds
        } else if let fallbackRange = supportedRanges.min(by: { lhs, rhs in
            Self.distance(from: Double(max(1, requestedFPS)), to: lhs) < Self.distance(from: Double(max(1, requestedFPS)), to: rhs)
        }) {
            let clampedRate = min(fallbackRange.maxFrameRate, max(fallbackRange.minFrameRate, Double(max(1, requestedFPS))))
            if clampedRate > 0 && clampedRate.isFinite {
                exactFPS = clampedRate
                if fallbackRange.minFrameDuration.isNumeric && fallbackRange.maxFrameDuration.isNumeric {
                    let candidate = CMTime(seconds: 1.0 / clampedRate, preferredTimescale: 1_000_000)
                    if CMTimeCompare(candidate, fallbackRange.minFrameDuration) < 0 {
                        effectiveDuration = fallbackRange.minFrameDuration
                    } else if CMTimeCompare(candidate, fallbackRange.maxFrameDuration) > 0 {
                        effectiveDuration = fallbackRange.maxFrameDuration
                    } else {
                        effectiveDuration = candidate
                    }
                } else {
                    effectiveDuration = nil
                }
            } else {
                exactFPS = nil
                effectiveDuration = nil
            }
        } else {
            exactFPS = nil
            effectiveDuration = nil
        }
        let roundedFPS = max(1, Int((exactFPS ?? Double(max(1, requestedFPS))).rounded()))
        return (
            CameraCaptureFormat(width: width, height: height, fps: roundedFPS, exactFPS: exactFPS),
            effectiveDuration
        )
    }

    private static func distance(from fps: Double, to range: FrameRateRangeSpec) -> Double {
        if fps < range.minFrameRate { return range.minFrameRate - fps }
        if fps > range.maxFrameRate { return fps - range.maxFrameRate }
        return 0
    }

    static func applyFormat(_ requested: CameraCaptureFormat?, to device: AVCaptureDevice) throws -> (format: CameraCaptureFormat?, frameDuration: CMTime?) {
        let supported = RecordingSources.supportedFormats(for: device)
        let target = CameraCaptureFormat.closest(to: requested, in: supported).selected
        guard let target else {
            let dims = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
            let specs = device.activeFormat.videoSupportedFrameRateRanges.map {
                FrameRateRangeSpec(
                    minFrameRate: $0.minFrameRate,
                    maxFrameRate: $0.maxFrameRate,
                    minFrameDuration: $0.minFrameDuration,
                    maxFrameDuration: $0.maxFrameDuration
                )
            }
            let applied = appliedCaptureFormat(
                width: Int(dims.width),
                height: Int(dims.height),
                requestedFPS: Int((specs.first?.maxFrameRate ?? 30).rounded()),
                appliedFrameDuration: nil,
                activeDeviceFrameDuration: device.activeVideoMinFrameDuration,
                supportedRanges: specs
            )
            return (applied.format, applied.frameDuration)
        }
        let matchingFormat = device.formats.first { format in
            let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            guard Int(dims.width) == target.width, Int(dims.height) == target.height else { return false }
            return Self.resolvedFrameDuration(forTargetFPS: target.fps, in: format.videoSupportedFrameRateRanges) != nil
        } ?? device.formats.first { format in
            let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            return Int(dims.width) == target.width && Int(dims.height) == target.height
        }
        guard let chosen = matchingFormat else { return (target, nil) }
        let specs = chosen.videoSupportedFrameRateRanges.map {
            FrameRateRangeSpec(
                minFrameRate: $0.minFrameRate,
                maxFrameRate: $0.maxFrameRate,
                minFrameDuration: $0.minFrameDuration,
                maxFrameDuration: $0.maxFrameDuration
            )
        }
        try device.lockForConfiguration()
        defer { device.unlockForConfiguration() }
        device.activeFormat = chosen
        let appliedDuration = Self.resolvedFrameDuration(forTargetFPS: target.fps, in: specs)
        if let appliedDuration {
            device.activeVideoMinFrameDuration = appliedDuration
            device.activeVideoMaxFrameDuration = appliedDuration
        }
        let dims = CMVideoFormatDescriptionGetDimensions(chosen.formatDescription)
        let applied = appliedCaptureFormat(
            width: Int(dims.width),
            height: Int(dims.height),
            requestedFPS: target.fps,
            appliedFrameDuration: appliedDuration,
            activeDeviceFrameDuration: device.activeVideoMinFrameDuration,
            supportedRanges: specs
        )
        return (applied.format, applied.frameDuration)
    }
}

/// Independent microphone capture pipeline shared from preview through Stop so
/// switching cameras never interrupts the selected microphone or its live meter.
nonisolated final class SharedWebcamMicrophoneCapture: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    let session = AVCaptureSession()
    let deviceID: String
    let deviceName: String
    private let stateLock = NSLock()
    private let audioQueue = DispatchQueue(label: "rx.recording.webcam.audio", qos: .userInteractive)
    private var activeWriter: RecordingMediaWriter?
    private var lastMeterTime: Double = -1
    private var errorObserver: NSObjectProtocol?
    private var disconnectObserver: NSObjectProtocol?
    var onMeter: (@Sendable (Double, Double) -> Void)?
    var onFreshAudioSample: (@Sendable () -> Void)?
    var onAudioBuffer: (@Sendable (CMSampleBuffer, CMClock?) -> Void)?
    var onFailure: (@Sendable (String, String) -> Void)?

    init(deviceID: String) throws {
        guard let device = AVCaptureDevice(uniqueID: deviceID) else {
            throw RecordingError.message("The selected microphone is disconnected.")
        }
        self.deviceID = deviceID
        self.deviceName = device.localizedName
        super.init()

        let input = try AVCaptureDeviceInput(device: device)
        session.beginConfiguration()
        guard session.canAddInput(input) else {
            session.commitConfiguration()
            throw RecordingError.message("\(device.localizedName) is unavailable or already in use.")
        }
        session.addInput(input)

        let output = AVCaptureAudioDataOutput()
        output.setSampleBufferDelegate(self, queue: audioQueue)
        guard session.canAddOutput(output) else {
            session.commitConfiguration()
            throw RecordingError.message("Cannot capture audio from \(device.localizedName).")
        }
        session.addOutput(output)
        session.commitConfiguration()

        errorObserver = NotificationCenter.default.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil) { [weak self] notification in
            guard let self else { return }
            let message = (notification.userInfo?[AVCaptureSessionErrorKey] as? Error)?.localizedDescription ?? "\(self.deviceName) stopped unexpectedly."
            self.onFailure?(self.deviceID, message)
        }
        disconnectObserver = NotificationCenter.default.addObserver(forName: AVCaptureDevice.wasDisconnectedNotification, object: device, queue: nil) { [weak self] _ in
            guard let self else { return }
            self.onFailure?(self.deviceID, "\(self.deviceName) was disconnected.")
        }
    }

    deinit {
        if let errorObserver { NotificationCenter.default.removeObserver(errorObserver) }
        if let disconnectObserver { NotificationCenter.default.removeObserver(disconnectObserver) }
    }

    func attachWriter(_ writer: RecordingMediaWriter?) {
        stateLock.lock()
        activeWriter = writer
        stateLock.unlock()
    }

    func start() async {
        await Task.detached { [self] in
            if !session.isRunning { session.startRunning() }
        }.value
    }

    func stop() async {
        attachWriter(nil)
        await Task.detached { [self] in
            if session.isRunning { session.stopRunning() }
        }.value
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard CMSampleBufferDataIsReady(sampleBuffer) else { return }
        onFreshAudioSample?()
        onAudioBuffer?(sampleBuffer, session.synchronizationClock)
        let now = CMClockGetTime(CMClockGetHostTimeClock()).seconds
        if now - lastMeterTime > 0.06 {
            lastMeterTime = now
            let db = RecordingAudioMeter.dBFS(sampleBuffer)
            let normalized = RecordingAudioMeter.normalized(fromDBFS: db)
            onMeter?(normalized, db)
        }
        stateLock.lock()
        let writer = activeWriter
        stateLock.unlock()
        writer?.append(sampleBuffer, sourceClock: session.synchronizationClock)
    }
}
