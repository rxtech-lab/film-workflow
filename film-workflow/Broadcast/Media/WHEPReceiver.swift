import CoreImage
import Foundation
@preconcurrency import WebRTC

nonisolated enum WHEPEndpoint {
    static let help = "Receive video from an HTTPS WHEP endpoint. Add a microphone separately. The URL is saved in the project. Use a public address without credentials."

    static func url(_ value: String) -> URL? {
        guard let url = URL(string: value, encodingInvalidCharacters: false),
              url.scheme?.lowercased() == "https", url.host?.isEmpty == false,
              url.user == nil, url.password == nil, url.fragment == nil, url.query == nil
        else { return nil }
        return url
    }
}

@MainActor final class WHEPReceiver {
    private static let factory: RTCPeerConnectionFactory = {
        _ = WebRTCSignaling.ssl
        return RTCPeerConnectionFactory(encoderFactory: RTCDefaultVideoEncoderFactory(),
                                        decoderFactory: RTCDefaultVideoDecoderFactory())
    }()
    private let renderer: WHEPVideo
    private let input: BroadcastInput
    private var connection: RTCPeerConnection?
    private var track: RTCVideoTrack?
    private var watchdog: Task<Void, Never>?
    private let signaling = WebRTCSignaling(.whep)

    init(input: BroadcastInput) {
        self.input = input
        renderer = WHEPVideo(input: input)
    }

    func start() async throws {
        do {
            try await connect()
        } catch {
            stop()
            throw error
        }
    }

    private func connect() async throws {
        guard let url = WHEPEndpoint.url(input.key.locator) else {
            throw BroadcastOutputError("Enter a valid HTTPS WHEP address.")
        }
        let config = RTCConfiguration()
        config.sdpSemantics = .unifiedPlan
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        let settings = RTCRtpTransceiverInit()
        settings.direction = .recvOnly
        guard let peer = Self.factory.peerConnection(with: config, constraints: constraints, delegate: nil),
              let video = peer.addTransceiver(of: .video, init: settings) else {
            throw BroadcastOutputError("WebRTC video unavailable.")
        }
        connection = peer
        try await signaling.negotiate(peer, constraints: constraints, url: url)
        guard let track = video.receiver.track as? RTCVideoTrack else {
            throw BroadcastOutputError("The WHEP session contains no video.")
        }
        self.track = track
        track.add(renderer)
        renderer.resetTimeout()
        watchdog = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let self, let peer = self.connection else { return }
                if peer.connectionState == .failed || self.renderer.stalled {
                    self.input.fail("WebRTC video stopped. Check the publisher and retry.")
                    self.stop()
                    return
                }
            }
        }
    }

    func stop() {
        watchdog?.cancel()
        watchdog = nil
        track?.remove(renderer)
        track = nil
        connection?.close()
        connection = nil
        signaling.close()
    }
}

nonisolated final class WHEPVideo: NSObject, RTCVideoRenderer, @unchecked Sendable {
    private let input: BroadcastInput
    private let lock = NSLock()
    private var last = ContinuousClock.now

    init(input: BroadcastInput) { self.input = input }
    func resetTimeout() { lock.withLock { last = .now } }
    var stalled: Bool { lock.withLock { ContinuousClock.now - last > .seconds(12) } }
    func setSize(_ size: CGSize) {}

    func renderFrame(_ frame: RTCVideoFrame?) {
        guard let frame, let image = Self.image(frame) else { return }
        resetTimeout()
        input.remoteVideo(image)
    }

    static func image(_ frame: RTCVideoFrame) -> CIImage? {
        let w = Int(frame.width), h = Int(frame.height)
        guard w > 0, h > 0, w <= 4096, h <= 4096 else { return nil }
        let yuv = frame.buffer.toI420()
        var output: CVPixelBuffer?
        guard CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                  nil, &output) == kCVReturnSuccess, let output,
              CVPixelBufferLockBaseAddress(output, []) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(output, []) }
        guard let y = CVPixelBufferGetBaseAddressOfPlane(output, 0),
              let uv = CVPixelBufferGetBaseAddressOfPlane(output, 1) else { return nil }
        for row in 0..<h {
            memcpy(y + row * CVPixelBufferGetBytesPerRowOfPlane(output, 0),
                   yuv.dataY + row * Int(yuv.strideY), w)
        }
        for row in 0..<Int(yuv.chromaHeight) {
            let dest = (uv + row * CVPixelBufferGetBytesPerRowOfPlane(output, 1)).assumingMemoryBound(to: UInt8.self)
            let u = yuv.dataU + row * Int(yuv.strideU)
            let v = yuv.dataV + row * Int(yuv.strideV)
            for x in 0..<Int(yuv.chromaWidth) {
                dest[x * 2] = u[x]
                dest[x * 2 + 1] = v[x]
            }
        }
        let rotation: CGImagePropertyOrientation
        switch frame.rotation {
        case ._90: rotation = .right
        case ._180: rotation = .down
        case ._270: rotation = .left
        default: rotation = .up
        }
        return CIImage(cvPixelBuffer: output).oriented(rotation)
    }
}

