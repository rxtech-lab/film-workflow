@preconcurrency import AVFoundation
import Foundation
@preconcurrency import WebRTC

/// WebRTC must hear exactly the program mix, including silence. Its default
/// audio device would open the system microphone independently of the desk.
nonisolated final class WHIPAudioDevice: NSObject, RTCAudioDevice, @unchecked Sendable {
    let deviceInputSampleRate = Double(BroadcastFrame.rate)
    let deviceOutputSampleRate = Double(BroadcastFrame.rate)
    let inputIOBufferDuration = 1.0 / Double(BroadcastFrame.fps)
    let outputIOBufferDuration = 0.01
    let inputNumberOfChannels = 1
    let outputNumberOfChannels = 1
    let inputLatency = 0.0
    let outputLatency = 0.0
    let isPlayoutInitialized = true
    let isRecordingInitialized = true
    private(set) var isPlaying = false
    private(set) var isRecording = false
    var isInitialized: Bool { worker != nil }
    private var worker: Thread?
    private let condition = NSCondition()
    private var pending: AVAudioPCMBuffer?
    private var delegate: RTCAudioDeviceDelegate?
    var playout: RTCAudioDeviceGetPlayoutDataBlock? {
        condition.withLock { delegate?.getPlayoutData }
    }

    func initialize(with delegate: RTCAudioDeviceDelegate) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        guard !isInitialized else { return true }
        self.delegate = delegate
        // Keep the callback on one OS thread at the WebRTC worker's priority.
        let thread = Thread { [self] in deliverAudio() }
        thread.name = "FlowcyCut program audio"
        thread.qualityOfService = .default
        worker = thread
        thread.start()
        return true
    }

    func terminateDevice() -> Bool {
        condition.lock()
        isRecording = false
        pending = nil
        delegate = nil
        worker = nil
        condition.broadcast()
        condition.unlock()
        return true
    }

    func initializePlayout() -> Bool { true }
    func startPlayout() -> Bool { isPlaying = true; return true }
    func stopPlayout() -> Bool { isPlaying = false; return true }
    func initializeRecording() -> Bool { true }
    func startRecording() -> Bool {
        condition.withLock { isRecording = true }
        return true
    }
    func stopRecording() -> Bool {
        condition.withLock {
            isRecording = false
            pending = nil
        }
        return true
    }

    func submit(_ buffer: AVAudioPCMBuffer) {
        condition.withLock {
            guard isRecording else { return }
            pending = buffer
            condition.signal()
        }
    }

    private func deliverAudio() {
        var pcm = [Int16](repeating: 0, count: BroadcastFrame.samples)
        var timestamp = AudioTimeStamp()
        timestamp.mFlags = .sampleTimeValid
        var flags = AudioUnitRenderActionFlags()
        condition.lock()
        defer { condition.unlock() }
        guard let deliver = delegate?.deliverRecordedData else { return }
        let current = Thread.current
        while worker === current {
            guard let buffer = pending else {
                condition.wait()
                continue
            }
            pending = nil
            guard buffer.format.channelCount == 2, let channels = buffer.floatChannelData,
                  Int(buffer.frameLength) == BroadcastFrame.samples else { continue }
            // The M156 custom device consumes half the frames with stereo
            // input. Downmix both channels for continuous 48 kHz Opus audio.
            for i in 0..<BroadcastFrame.samples {
                let value = (channels[0][i] + channels[1][i]) * 0.5
                pcm[i] = value.isFinite ? Int16(min(1, max(-1, value)) * 32767) : 0
            }
            pcm.withUnsafeMutableBytes { bytes in
                var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                    mNumberChannels: 1, mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress))
                _ = deliver(&flags, &timestamp, 1, buffer.frameLength, &list, nil, nil)
            }
            timestamp.mSampleTime += Double(buffer.frameLength)
        }
    }
}

/// Feed only current program frames. No video or audio accumulates while
/// negotiating a session or reconnecting after a loss.
nonisolated final class WHIPMedia: @unchecked Sendable {
    let audio = WHIPAudioDevice()
    let factory: RTCPeerConnectionFactory
    let source: RTCVideoSource
    private let capturer: RTCVideoCapturer
    private let lock = NSLock()
    private var liveSince = DispatchTime.distantFuture

    init() {
        factory = RTCPeerConnectionFactory(encoderFactory: RTCDefaultVideoEncoderFactory(),
                                           decoderFactory: RTCDefaultVideoDecoderFactory(), audioDevice: audio)
        source = factory.videoSource()
        capturer = RTCVideoCapturer(delegate: source)
    }

    func setLive(_ live: Bool) {
        lock.withLock { liveSince = live ? .now() : .distantFuture }
    }

    func makeSink() -> BroadcastFrameSink {
        let queue = DispatchQueue(label: "rx.broadcast.whip", qos: .userInitiated)
        return BroadcastFrameSink(queue: queue, capacity: 2, overflow: {}) { [weak self] frame, submitted in
            guard let self, lock.withLock({ submitted >= self.liveSince }) else { return }
            audio.submit(frame.audio)
            let time = frame.time.convertScale(1_000_000_000, method: .default)
            let video = RTCVideoFrame(buffer: RTCCVPixelBuffer(pixelBuffer: frame.video), rotation: ._0, timeStampNs: time.value)
            source.capturer(capturer, didCapture: video)
        }
    }
}
