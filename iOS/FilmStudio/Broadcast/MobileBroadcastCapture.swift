@preconcurrency import AVFoundation
import UIKit

nonisolated enum RecordingError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let text): return text }
    }
}

enum MobileBroadcastDevices {
    static var supportsUSB: Bool { UIDevice.current.userInterfaceIdiom == .pad }

    static func devices(_ kind: BroadcastSourceKind) -> [AVCaptureDevice] {
        let types: [AVCaptureDevice.DeviceType]
        switch kind {
        case .camera: types = [.builtInWideAngleCamera]
        case .uvc where supportsUSB: types = [.external]
        case .microphone: types = [.microphone]
        default: return []
        }
        return AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: kind.isAudio ? .audio : .video,
                                                position: .unspecified).devices.filter(\.isConnected)
    }
}

/// Keep session configuration and shutdown ordered even if the user leaves
/// the desk during a system permission prompt.
nonisolated final class MobileBroadcastCapture: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate,
    AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let input: BroadcastInput
    private let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "film.broadcast.device")
    private let samples = DispatchQueue(label: "film.broadcast.samples", qos: .userInteractive)
    private var observers: [NSObjectProtocol] = []
    private var stopped = false
    private var usingAudio = false
    private var rotation: AVCaptureDevice.RotationCoordinator?
    private var observation: NSKeyValueObservation?

    init(input: BroadcastInput) { self.input = input }

    func start() async throws {
        let audio = input.key.kind.isAudio
        guard await AVCaptureDevice.requestAccess(for: audio ? .audio : .video) else {
            throw RecordingError.message(audio ? "Allow microphone access in Settings." : "Allow camera access in Settings.")
        }
        try Task.checkCancellation()
        queue.async { [self] in
            guard !stopped else { return }
            do { try configure(audio: audio) }
            catch { input.fail(error.localizedDescription); finish() }
        }
    }

    private func configure(audio: Bool) throws {
        guard let device = AVCaptureDevice(uniqueID: input.key.locator), device.isConnected,
              device.hasMediaType(audio ? .audio : .video) else {
            throw RecordingError.message("Device unavailable. Reconnect it or replace this source.")
        }
        let source = try AVCaptureDeviceInput(device: device)
        session.automaticallyConfiguresApplicationAudioSession = false
        if audio {
            let route = AVAudioSession.sharedInstance()
            try route.setCategory(.playAndRecord, mode: .videoRecording, options: [.defaultToSpeaker])
            usingAudio = true
            try route.setActive(true)
        }
        guard session.canAddInput(source) else { throw RecordingError.message("Device already in use.") }
        session.addInput(source)
        if audio {
            let output = AVCaptureAudioDataOutput()
            guard session.canAddOutput(output) else { throw RecordingError.message("Microphone unavailable.") }
            session.addOutput(output)
            output.setSampleBufferDelegate(self, queue: samples)
        } else {
            if session.canSetSessionPreset(.hd1280x720) { session.sessionPreset = .hd1280x720 }
            let output = AVCaptureVideoDataOutput()
            guard session.canAddOutput(output) else { throw RecordingError.message("Camera unavailable.") }
            session.addOutput(output)
            output.alwaysDiscardsLateVideoFrames = true
            output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
            output.setSampleBufferDelegate(self, queue: samples)
            let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: nil)
            rotation = coordinator
            observation = coordinator.observe(\.videoRotationAngleForHorizonLevelCapture, options: [.initial, .new]) {
                [weak self] coordinator, _ in
                let angle = coordinator.videoRotationAngleForHorizonLevelCapture
                self?.queue.async { [weak self] in
                    guard let connection = self?.session.outputs.first?.connection(with: .video),
                          connection.isVideoRotationAngleSupported(angle) else { return }
                    connection.videoRotationAngle = angle
                }
            }
        }
        let center = NotificationCenter.default
        for event in [AVCaptureSession.runtimeErrorNotification, AVCaptureSession.wasInterruptedNotification,
                      AVCaptureDevice.wasDisconnectedNotification] {
            let target: AnyObject = event == AVCaptureDevice.wasDisconnectedNotification ? device : session
            observers.append(center.addObserver(forName: event, object: target, queue: nil) { [weak self] _ in
                self?.input.fail("Capture interrupted. Check your device and retry.")
                self?.stop()
            })
        }
        session.startRunning()
        if !session.isRunning { throw RecordingError.message("Capture could not start. Close other camera apps and retry.") }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output is AVCaptureVideoDataOutput { input.video(sampleBuffer, clock: session.synchronizationClock) }
        else { input.audio(sampleBuffer, clock: session.synchronizationClock) }
    }

    func stop() { queue.async { [self] in finish() } }

    private func finish() {
        guard !stopped else { return }
        stopped = true
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers.removeAll()
        observation = nil
        rotation = nil
        session.stopRunning()
        if usingAudio {
            let route = AVAudioSession.sharedInstance()
            try? route.setActive(false, options: .notifyOthersOnDeactivation)
            try? route.setCategory(.playback, mode: .moviePlayback)
        }
    }
}

