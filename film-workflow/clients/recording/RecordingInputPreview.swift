import AppKit
@preconcurrency import AVFoundation
import ImageIO
import SwiftUI

@MainActor @Observable final class RecordingInputPreviewStore {
    static let shared = RecordingInputPreviewStore()
    var previews: [String: RecordingPreviewInput] = [:]
    var error: String?
    func start(id: String, video: Bool) async {
        guard previews[id] == nil, !RecordingSession.shared.isActive else { return }
        do {
            guard await AVCaptureDevice.requestAccess(for: video ? .video : .audio) else { throw RecordingError.message("Allow access to preview this input.") }
            let input = try RecordingPreviewInput(id: id, video: video)
            previews[id] = input; await input.start()
        } catch { self.error = error.localizedDescription }
    }
    func stop(id: String) async { let input = previews.removeValue(forKey: id); await input?.stop() }
    func stopAll() async { let inputs = Array(previews.values); previews = [:]; for input in inputs { await input.stop() } }
}

@MainActor @Observable final class RecordingPreviewInput {
    let session: AVCaptureSession
    var level: Double = 0
    private let meter: RecordingPreviewMeter
    init(id: String, video: Bool) throws {
        session = AVCaptureSession(); meter = RecordingPreviewMeter()
        guard let device = AVCaptureDevice(uniqueID: id) else { throw RecordingError.message("Input disconnected.") }
        let input = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(input) else { throw RecordingError.message("Input is unavailable.") }; session.addInput(input)
        if !video {
            let output = AVCaptureAudioDataOutput(); output.setSampleBufferDelegate(meter, queue: DispatchQueue(label: "rx.recording.preview-meter"))
            guard session.canAddOutput(output) else { throw RecordingError.message("Cannot preview this microphone.") }; session.addOutput(output)
        }
        meter.onLevel = { [weak self] level in Task { @MainActor in self?.level = level } }
    }
    func start() async { let session = session; await Task.detached { session.startRunning() }.value }
    func stop() async { let session = session; await Task.detached { session.stopRunning() }.value }
}

nonisolated private final class RecordingPreviewMeter: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    var onLevel: (@Sendable (Double) -> Void)?
    private var last = 0.0
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        let time = sampleBuffer.presentationTimeStamp.seconds; guard time - last > 0.08 else { return }; last = time
        onLevel?(RecordingAudioMeter.level(sampleBuffer))
    }
}

nonisolated enum RecordingAudioMeter {
    static func dBFS(_ buffer: CMSampleBuffer) -> Double {
        guard let format = buffer.formatDescription, let stream = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
              let block = CMSampleBufferGetDataBuffer(buffer) else { return -60 }
        var pointer: UnsafeMutablePointer<Int8>?, length = 0
        guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &pointer) == noErr, let pointer else { return -60 }
        var peak = 0.0
        if stream.mFormatFlags & kAudioFormatFlagIsFloat != 0, stream.mBitsPerChannel == 32 {
            let samples = UnsafeRawPointer(pointer).assumingMemoryBound(to: Float.self)
            for index in stride(from: 0, to: length / 4, by: 4) { peak = max(peak, Double(abs(samples[index]))) }
        } else if stream.mBitsPerChannel == 16 {
            let samples = UnsafeRawPointer(pointer).assumingMemoryBound(to: Int16.self)
            for index in stride(from: 0, to: length / 2, by: 4) { peak = max(peak, abs(Double(samples[index])) / 32768) }
        }
        return max(-60, min(0, 20 * log10(max(0.001, peak))))
    }
    static func normalized(fromDBFS db: Double) -> Double {
        min(1, max(0, (db + 60) / 60))
    }
    static func level(_ buffer: CMSampleBuffer) -> Double {
        normalized(fromDBFS: dBFS(buffer))
    }
}

/// Thread-safe sample counter tagged to active capture-session tokens so stale
/// samples from torn-down capture instances can never satisfy recovery waits.
nonisolated private final class FreshSampleTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var videoSessionToken: UInt64 = 0
    private var videoGeneration: UInt64 = 0
    private var lastVideoWidth: Int = 0
    private var lastVideoHeight: Int = 0
    private var audioSessionToken: UInt64 = 0
    private var audioGeneration: UInt64 = 0

    func resetVideo(sessionToken: UInt64) {
        lock.lock()
        videoSessionToken = sessionToken
        videoGeneration = 0
        lastVideoWidth = 0
        lastVideoHeight = 0
        lock.unlock()
    }

    func resetAudio(sessionToken: UInt64) {
        lock.lock()
        audioSessionToken = sessionToken
        audioGeneration = 0
        lock.unlock()
    }

    func recordVideo(sessionToken: UInt64, width: Int, height: Int) {
        lock.lock()
        if sessionToken == videoSessionToken {
            videoGeneration &+= 1
            lastVideoWidth = width
            lastVideoHeight = height
        }
        lock.unlock()
    }

    func recordAudio(sessionToken: UInt64) {
        lock.lock()
        if sessionToken == audioSessionToken {
            audioGeneration &+= 1
        }
        lock.unlock()
    }

    func videoSnapshot() -> (sessionToken: UInt64, generation: UInt64, width: Int, height: Int) {
        lock.lock(); defer { lock.unlock() }
        return (videoSessionToken, videoGeneration, lastVideoWidth, lastVideoHeight)
    }

    func audioSnapshot() -> (sessionToken: UInt64, generation: UInt64) {
        lock.lock(); defer { lock.unlock() }
        return (audioSessionToken, audioGeneration)
    }
}

/// Shared webcam preview + capture lifecycle controller.
/// Keeps the camera and microphone capture sessions independent so switching
/// cameras never interrupts the microphone or its live meter, keeps the
/// exact same camera session running from preview through Stop, and keys
/// readiness/callbacks to the active capture instance and target format.
@MainActor @Observable final class WebcamPreviewController {
    static let shared = WebcamPreviewController()
    private(set) var cameraCapture: SharedWebcamCameraCapture?
    private(set) var microphoneCapture: SharedWebcamMicrophoneCapture?
    private(set) var activeCameraID: String?
    private(set) var activeMicrophoneID: String?
    private(set) var readyCameraID: String?
    private(set) var requestedCameraFormat: CameraCaptureFormat?
    private(set) var isPreviewReady = false
    private(set) var actualFormat: CameraCaptureFormat?
    private(set) var microphoneLevel: Double = 0
    private(set) var microphoneLevelDBFS: Double = -60
    private(set) var microphonePeakDBFS: Double = -60
    private var peakUpdatedAt = Date.distantPast
    private var cameraSessionToken: UInt64 = 0
    private var cameraFormatGeneration: UInt64 = 0
    private var microphoneSessionToken: UInt64 = 0
    private let sampleTracker = FreshSampleTracker()
    var cameraError: String?
    var microphoneError: String?
    var onVideoBuffer: (@Sendable (CMSampleBuffer, CGImagePropertyOrientation) -> Void)? {
        didSet { cameraCapture?.onVideoBuffer = onVideoBuffer }
    }
    var onInputFailure: ((String, String, Bool) -> Void)?

    var previewSession: AVCaptureSession? { cameraCapture?.session }
    var currentCameraSessionToken: UInt64 { cameraSessionToken }
    var currentMicrophoneSessionToken: UInt64 { microphoneSessionToken }
    var currentVideoSampleGeneration: UInt64 { sampleTracker.videoSnapshot().generation }
    var currentAudioSampleGeneration: UInt64 { sampleTracker.audioSnapshot().generation }

    /// Verifies that preview readiness matches the currently selected camera ID and requested format.
    func isReady(forCameraID id: String, requestedFormat: CameraCaptureFormat?) -> Bool {
        guard !id.isEmpty, isPreviewReady, activeCameraID == id, readyCameraID == id else { return false }
        guard let requestedFormat else { return actualFormat != nil }
        if let requestedCameraFormat, requestedCameraFormat.matchesPreset(requestedFormat) { return true }
        if let actualFormat, actualFormat.matchesPreset(requestedFormat) { return true }
        return false
    }

    func selectCamera(id: String, requestedFormat: CameraCaptureFormat?, forceRebuild: Bool = false) async {
        cameraError = nil
        if id.isEmpty {
            await stopCamera()
            return
        }
        guard RecordingPermissions.shared.cameraGranted else {
            await stopCamera()
            return
        }
        if !forceRebuild, activeCameraID == id, let existing = cameraCapture {
            requestedCameraFormat = requestedFormat
            if let requestedFormat, existing.configuredFormat?.matchesPreset(requestedFormat) != true {
                isPreviewReady = false
                readyCameraID = nil
                do {
                    let result = try existing.reconfigureFormat(requestedFormat)
                    cameraFormatGeneration = result.generation
                    actualFormat = result.format
                } catch {
                    cameraError = error.localizedDescription
                }
            }
            return
        }
        await stopCamera()
        cameraSessionToken &+= 1
        let sessionToken = cameraSessionToken
        requestedCameraFormat = requestedFormat
        sampleTracker.resetVideo(sessionToken: sessionToken)
        do {
            let capture = try SharedWebcamCameraCapture(deviceID: id, requestedFormat: requestedFormat)
            let initialFormatGen = capture.formatGeneration
            cameraFormatGeneration = initialFormatGen
            capture.onVideoBuffer = onVideoBuffer
            let tracker = sampleTracker
            capture.onFreshVideoFrame = { width, height in
                tracker.recordVideo(sessionToken: sessionToken, width: width, height: height)
            }
            capture.onPreviewReady = { [weak self] format, formatGen in
                Task { @MainActor [weak self] in
                    guard let self,
                          self.cameraSessionToken == sessionToken,
                          self.cameraCapture === capture,
                          self.activeCameraID == id,
                          self.cameraFormatGeneration == formatGen else { return }
                    self.actualFormat = format
                    self.readyCameraID = id
                    self.isPreviewReady = true
                }
            }
            capture.onFailure = { [weak self] failedID, message in
                Task { @MainActor [weak self] in
                    guard let self,
                          self.cameraSessionToken == sessionToken,
                          self.cameraCapture === capture else { return }
                    self.cameraError = message
                    self.isPreviewReady = false
                    self.readyCameraID = nil
                    self.onInputFailure?(failedID, message, true)
                }
            }
            guard cameraSessionToken == sessionToken else {
                await capture.stop()
                return
            }
            cameraCapture = capture
            activeCameraID = id
            actualFormat = capture.configuredFormat
            await capture.start()
            if cameraSessionToken != sessionToken {
                await capture.stop()
            }
        } catch {
            guard cameraSessionToken == sessionToken else { return }
            cameraError = error.localizedDescription
            isPreviewReady = false
            readyCameraID = nil
            actualFormat = nil
        }
    }

    func selectMicrophone(id: String?, forceRebuild: Bool = false) async {
        microphoneError = nil
        let normalized = (id?.isEmpty == false) ? id : nil
        guard let normalized else {
            await stopMicrophone()
            return
        }
        guard RecordingPermissions.shared.microphoneGranted else {
            await stopMicrophone()
            return
        }
        if !forceRebuild, activeMicrophoneID == normalized, microphoneCapture != nil {
            return
        }
        await stopMicrophone()
        microphoneSessionToken &+= 1
        let sessionToken = microphoneSessionToken
        sampleTracker.resetAudio(sessionToken: sessionToken)
        do {
            let capture = try SharedWebcamMicrophoneCapture(deviceID: normalized)
            let tracker = sampleTracker
            capture.onFreshAudioSample = {
                tracker.recordAudio(sessionToken: sessionToken)
            }
            capture.onMeter = { [weak self] level, db in
                Task { @MainActor [weak self] in
                    guard let self,
                          self.microphoneSessionToken == sessionToken,
                          self.microphoneCapture === capture,
                          self.activeMicrophoneID == normalized else { return }
                    self.microphoneLevel = level
                    self.microphoneLevelDBFS = db
                    let now = Date()
                    if db >= self.microphonePeakDBFS || now.timeIntervalSince(self.peakUpdatedAt) > 1.5 {
                        self.microphonePeakDBFS = db
                        self.peakUpdatedAt = now
                    }
                }
            }
            capture.onFailure = { [weak self] failedID, message in
                Task { @MainActor [weak self] in
                    guard let self,
                          self.microphoneSessionToken == sessionToken,
                          self.microphoneCapture === capture else { return }
                    self.microphoneError = message
                    self.microphoneLevel = 0
                    self.microphoneLevelDBFS = -60
                    self.onInputFailure?(failedID, message, false)
                }
            }
            guard microphoneSessionToken == sessionToken else {
                await capture.stop()
                return
            }
            microphoneCapture = capture
            activeMicrophoneID = normalized
            await capture.start()
            if microphoneSessionToken != sessionToken {
                await capture.stop()
            }
        } catch {
            guard microphoneSessionToken == sessionToken else { return }
            microphoneError = error.localizedDescription
            microphoneLevel = 0
            microphoneLevelDBFS = -60
        }
    }

    /// Waits for a fresh video frame from the active capture session token, matching
    /// `expectedDimensions` and `expectedFPS` cadence when provided, without depending
    /// on `RecordingClock` being unpaused.
    func waitForFreshCameraSample(
        expectedDimensions: (width: Int, height: Int)?,
        expectedFPS: Double? = nil,
        fpsTolerance: Double = 0.25,
        timeout: TimeInterval,
        sinceGeneration: UInt64 = 0,
        expectedSessionToken: UInt64? = nil
    ) async -> Bool {
        let requiredToken = expectedSessionToken ?? cameraSessionToken
        let deadline = Date().addingTimeInterval(max(0.05, timeout))
        while Date() < deadline && !Task.isCancelled {
            guard cameraSessionToken == requiredToken else { return false }
            let snap = sampleTracker.videoSnapshot()
            if snap.sessionToken == requiredToken,
               snap.generation > sinceGeneration,
               snap.width > 0,
               snap.height > 0 {
                let dimensionsOK: Bool
                if let expected = expectedDimensions {
                    dimensionsOK = snap.width == expected.width && snap.height == expected.height
                } else {
                    dimensionsOK = true
                }
                let cadenceOK: Bool
                if let expectedFPS {
                    if let currentFPS = cameraCapture?.configuredFormat?.effectiveFPS ?? actualFormat?.effectiveFPS {
                        cadenceOK = abs(currentFPS - expectedFPS) <= fpsTolerance
                    } else {
                        cadenceOK = false
                    }
                } else {
                    cadenceOK = true
                }
                if dimensionsOK && cadenceOK {
                    return true
                }
            }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return false
    }

    /// Waits for a fresh audio sample from the active microphone session token without
    /// depending on `RecordingClock` being unpaused.
    func waitForFreshMicrophoneSample(
        timeout: TimeInterval,
        sinceGeneration: UInt64 = 0,
        expectedSessionToken: UInt64? = nil
    ) async -> Bool {
        let requiredToken = expectedSessionToken ?? microphoneSessionToken
        let deadline = Date().addingTimeInterval(max(0.05, timeout))
        while Date() < deadline && !Task.isCancelled {
            guard microphoneSessionToken == requiredToken else { return false }
            let snap = sampleTracker.audioSnapshot()
            if snap.sessionToken == requiredToken, snap.generation > sinceGeneration {
                return true
            }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return false
    }

    func stopCamera() async {
        cameraSessionToken &+= 1
        cameraFormatGeneration &+= 1
        let capture = cameraCapture
        cameraCapture = nil
        activeCameraID = nil
        readyCameraID = nil
        requestedCameraFormat = nil
        isPreviewReady = false
        actualFormat = nil
        sampleTracker.resetVideo(sessionToken: cameraSessionToken)
        await capture?.stop()
    }

    func stopMicrophone() async {
        microphoneSessionToken &+= 1
        let capture = microphoneCapture
        microphoneCapture = nil
        activeMicrophoneID = nil
        microphoneLevel = 0
        microphoneLevelDBFS = -60
        microphonePeakDBFS = -60
        sampleTracker.resetAudio(sessionToken: microphoneSessionToken)
        await capture?.stop()
    }

    func stopAll() async {
        await stopCamera()
        await stopMicrophone()
        cameraError = nil
        microphoneError = nil
    }

    // MARK: - Test Hooks

    func setPreviewStateForTesting(cameraID: String?, requestedFormat: CameraCaptureFormat?, actualFormat: CameraCaptureFormat?, ready: Bool) {
        activeCameraID = cameraID
        requestedCameraFormat = requestedFormat
        self.actualFormat = actualFormat
        readyCameraID = ready ? cameraID : nil
        isPreviewReady = ready
    }

    func resetSampleCountersForTesting(cameraToken: UInt64? = nil, microphoneToken: UInt64? = nil) {
        if let cameraToken { cameraSessionToken = cameraToken }
        if let microphoneToken { microphoneSessionToken = microphoneToken }
        sampleTracker.resetVideo(sessionToken: cameraSessionToken)
        sampleTracker.resetAudio(sessionToken: microphoneSessionToken)
    }

    func simulateFreshVideoFrameForTesting(width: Int, height: Int, sessionToken: UInt64? = nil) {
        sampleTracker.recordVideo(sessionToken: sessionToken ?? cameraSessionToken, width: width, height: height)
    }

    func simulateFreshAudioSampleForTesting(sessionToken: UInt64? = nil) {
        sampleTracker.recordAudio(sessionToken: sessionToken ?? microphoneSessionToken)
    }
}

struct RecordingInputPreview: View {
    let id: String
    let video: Bool
    @State private var store = RecordingInputPreviewStore.shared
    @State private var session = RecordingSession.shared
    var body: some View {
        Group {
            if let capture = session.previewSession(id: id), video { RecordingCameraSurface(session: capture).frame(height: 110) }
            else if let input = store.previews[id] {
                if video { RecordingCameraSurface(session: input.session).frame(height: 110) }
                else { ProgressView(value: input.level).tint(input.level > 0.9 ? .red : .green) }
            } else if !video, session.isActive { ProgressView(value: session.audioLevels[id] ?? 0).tint(.green) }
            else if !session.isActive { Button("Preview", systemImage: video ? "video" : "waveform") { Task { await store.start(id: id, video: video) } } }
        }.onDisappear { Task { await store.stop(id: id) } }
    }
}

struct RecordingCameraSurface: NSViewRepresentable {
    let session: AVCaptureSession
    var mirrored: Bool = false
    func makeNSView(context: Context) -> NSView {
        let view = NSView(); view.wantsLayer = true
        let layer = AVCaptureVideoPreviewLayer(session: session); layer.videoGravity = .resizeAspect
        applyMirroring(to: layer)
        view.layer = layer; return view
    }
    func updateNSView(_ view: NSView, context: Context) {
        guard let layer = view.layer as? AVCaptureVideoPreviewLayer else { return }
        if layer.session !== session { layer.session = session }
        applyMirroring(to: layer)
    }
    private func applyMirroring(to layer: AVCaptureVideoPreviewLayer) {
        if let connection = layer.connection, connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = mirrored
        }
    }
}
