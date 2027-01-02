import Foundation
@preconcurrency import WebRTC

/// Never forward an offer (including ICE candidates) or a session DELETE across redirects.
nonisolated private final class WebRTCTransport: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// WHIP output and WHEP input both exchange one complete offer and answer.
nonisolated final class WebRTCSignaling {
    enum Service: String { case whip = "WHIP", whep = "WHEP" }
    static let ssl = RTCInitializeSSL()
    private let service: Service
    private let session: URLSession
    private var teardown: URLRequest?

    init(_ service: Service, configuration: URLSessionConfiguration = .ephemeral) {
        self.service = service
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForResource = 20
        session = URLSession(configuration: configuration, delegate: WebRTCTransport(), delegateQueue: nil)
    }

    static func resource(_ location: String, relativeTo base: URL) -> URL? {
        guard !location.isEmpty, let url = URL(string: location, relativeTo: base)?.absoluteURL,
              url.scheme?.lowercased() == base.scheme?.lowercased(), url.host?.lowercased() == base.host?.lowercased(),
              (url.port ?? 443) == (base.port ?? 443),
              url.user == nil, url.password == nil, url.fragment == nil, url != base else { return nil }
        return url
    }

    // Stay on the caller's executor so WHEP stop() and offer processing remain serialized.
    nonisolated(nonsending) func negotiate(_ peer: RTCPeerConnection, constraints: RTCMediaConstraints,
                                           url: URL, token: String = "") async throws {
        let offer = try await peer.offer(for: constraints)
        try Task.checkCancellation()
        try await peer.setLocalDescription(offer)
        // Send a complete, non-trickle offer, including the gathered host candidates.
        let deadline = ContinuousClock.now + .seconds(8)
        while peer.iceGatheringState != .complete {
            guard ContinuousClock.now < deadline else { throw BroadcastOutputError("WebRTC discovery timed out.") }
            try await Task.sleep(for: .milliseconds(50))
        }
        try Task.checkCancellation()
        guard let description = peer.localDescription else { throw BroadcastOutputError("No WebRTC offer.") }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("application/sdp", forHTTPHeaderField: "Content-Type")
        request.setValue("application/sdp", forHTTPHeaderField: "Accept")
        request.httpBody = Data(description.sdp.utf8)
        if !token.isEmpty { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        let (bytes, response) = try await session.bytes(for: request)
        defer { bytes.task.cancel() }
        guard let http = response as? HTTPURLResponse,
              http.statusCode == 201 || (service == .whip && http.statusCode == 200) else {
            if service == .whep {
                throw BroadcastOutputError("WHEP session rejected. Check the source address and publisher.")
            }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            throw BroadcastOutputError("WHIP session rejected (HTTP \(status)). Check the publishing URL and bearer token.")
        }
        if let location = http.value(forHTTPHeaderField: "Location"),
           let resource = Self.resource(location, relativeTo: url) {
            var delete = URLRequest(url: resource, timeoutInterval: 5)
            delete.httpMethod = "DELETE"
            delete.setValue(request.value(forHTTPHeaderField: "Authorization"), forHTTPHeaderField: "Authorization")
            teardown = delete
        }
        try Task.checkCancellation()
        var answer = Data()
        for try await byte in bytes {
            guard answer.count < 256 * 1024 else { throw BroadcastOutputError("\(service.rawValue) answer too large.") }
            answer.append(byte)
        }
        try Task.checkCancellation()
        guard response.mimeType == "application/sdp", let sdp = String(data: answer, encoding: .utf8) else {
            throw BroadcastOutputError("Expected a \(service.rawValue) SDP answer.")
        }
        try await peer.setRemoteDescription(RTCSessionDescription(type: .answer, sdp: sdp))
        try Task.checkCancellation()
    }

    func close() {
        if let teardown {
            session.dataTask(with: teardown).resume()
            self.teardown = nil
        }
        session.finishTasksAndInvalidate()
    }
}
