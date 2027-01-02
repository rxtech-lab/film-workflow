import Foundation
@preconcurrency import WebRTC

nonisolated struct WHIPDestination: Sendable, Codable {
    let url: URL
    let token: String

    init(url value: String, token: String) throws {
        guard value.utf8.count <= 8192, let url = URL(string: value, encodingInvalidCharacters: false),
              url.scheme?.lowercased() == "https", let host = url.host(percentEncoded: false), !host.isEmpty,
              host.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil,
              url.user == nil, url.password == nil, url.fragment == nil, (1...65535).contains(url.port ?? 443),
              url.path(percentEncoded: false).rangeOfCharacter(from: .controlCharacters) == nil else {
            throw BroadcastOutputError("Enter a direct HTTPS WHIP URL without a username, password or fragment.")
        }
        guard token.utf8.count <= 4096, token.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw BroadcastOutputError("Enter just the bearer token, or leave it blank.")
        }
        self.url = url
        self.token = token
    }
}

@MainActor final class WHIPPublisher: BroadcastStreamPublisher {
    private let destination: WHIPDestination
    private let media: WHIPMedia
    private let configuration: URLSessionConfiguration
    private var task: Task<Void, Never>?

    init(destination: WHIPDestination, configuration: URLSessionConfiguration = .ephemeral) {
        _ = WebRTCSignaling.ssl
        self.destination = destination
        self.configuration = configuration
        media = WHIPMedia()
    }

    func makeSink() -> BroadcastFrameSink { media.makeSink() }

    func start(onState: @escaping @Sendable (BroadcastStreamState) -> Void) {
        task = Task.detached(priority: .medium) { [media, destination, configuration] in
            var delay = 1
            while !Task.isCancelled {
                do {
                    try await Self.publish(media, to: destination, configuration: configuration) {
                        delay = 1
                        onState(.live)
                    }
                } catch {
                    guard !Task.isCancelled else { return }
                    // Retry a lost connection, but don't repeat rejected offers or
                    // surface a URL (which may itself be a publishing credential).
                    if let failure = error as? BroadcastOutputError {
                        onState(.failed(failure.localizedDescription))
                        return
                    }
                    guard let network = error as? URLError else {
                        onState(.failed("Could not negotiate WebRTC. Check the WHIP endpoint and supported codecs."))
                        return
                    }
                    guard [.notConnectedToInternet, .timedOut, .networkConnectionLost, .cannotConnectToHost,
                           .dnsLookupFailed, .cannotFindHost, .dataNotAllowed].contains(network.code) else {
                        onState(.failed("Could not connect to the WHIP server. Check its HTTPS address and certificate."))
                        return
                    }
                    onState(.reconnecting)
                    try? await Task.sleep(for: .seconds(delay))
                    delay = min(8, delay * 2)
                }
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
        media.setLive(false)
    }

    deinit { task?.cancel() }

    private nonisolated static func publish(_ media: WHIPMedia, to destination: WHIPDestination,
                                            configuration: URLSessionConfiguration, connected: () -> Void) async throws {
        let config = RTCConfiguration()
        config.sdpSemantics = .unifiedPlan
        config.bundlePolicy = .maxBundle
        config.rtcpMuxPolicy = .require
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        guard let peer = media.factory.peerConnection(with: config, constraints: constraints, delegate: nil) else {
            throw BroadcastOutputError("WebRTC publishing is unavailable.")
        }
        let signaling = WebRTCSignaling(.whip, configuration: configuration)
        defer {
            media.setLive(false)
            peer.close()
            signaling.close()
        }
        let settings = RTCRtpTransceiverInit()
        settings.direction = .sendOnly
        settings.streamIds = ["program"]
        let audioOptions = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: [
            "googAutoGainControl": "false", "googEchoCancellation": "false",
            "googNoiseSuppression": "false", "googHighpassFilter": "false"
        ])
        let audioSource = media.factory.audioSource(with: audioOptions)
        let audio = media.factory.audioTrack(with: audioSource, trackId: "mix")
        let video = media.factory.videoTrack(with: media.source, trackId: "picture")
        guard let sound = peer.addTransceiver(with: audio, init: settings),
              let picture = peer.addTransceiver(with: video, init: settings) else {
            throw BroadcastOutputError("Could not attach the program audio and video to WebRTC.")
        }
        let parameters = picture.sender.parameters
        for encoding in parameters.encodings {
            encoding.maxBitrateBps = 4_000_000
            encoding.maxFramerate = NSNumber(value: BroadcastFrame.fps)
        }
        picture.sender.parameters = parameters
        try await signaling.negotiate(peer, constraints: constraints, url: destination.url, token: destination.token)
        for channel in [sound, picture] {
            var direction = RTCRtpTransceiverDirection.inactive
            guard channel.currentDirection(&direction), direction == .sendOnly else {
                throw BroadcastOutputError("The WHIP server must accept both program video and audio.")
            }
        }
        var deadline = ContinuousClock.now + .seconds(15)
        var live = false
        while !Task.isCancelled {
            switch peer.connectionState {
            case .connected:
                if !live {
                    media.setLive(true)
                    connected()
                    live = true
                }
                deadline = .now + .seconds(5)
            case .failed, .closed:
                throw URLError(.networkConnectionLost)
            default:
                if ContinuousClock.now >= deadline { throw URLError(.timedOut) }
            }
            try await Task.sleep(for: .milliseconds(live ? 500 : 50))
        }
    }
}
