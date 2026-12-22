import CryptoKit
import Darwin
import Foundation
import RxAuthSwift

/// Only this provider opens the CLI's private item. In particular, initializing
/// a host or env session never constructs a KeychainTokenStorage.
@MainActor
final class StandaloneAuth: CoreAuthProvider {
    static let shared = StandaloneAuth()
    private let storage: KeychainTokenStorage
    private let configuration: RxAuthConfiguration
    private let session: AuthSessionClient
    private var pending: Task<Void, Error>?

    private init() {
        let service = "com.rxlab.filmstudio-core.auth"
        let configuration = RxAuthConfiguration(
            issuer: BackendConfig.oidcIssuer, clientID: BackendConfig.clientID,
            redirectURI: "http://127.0.0.1/callback", scopes: BackendConfig.scopes, keychainServiceName: service
        )
        let storage = KeychainTokenStorage(serviceName: service)
        self.configuration = configuration
        self.storage = storage
        self.session = AuthSessionClient(configuration: configuration, storage: storage)
    }

    func token() async throws -> String? {
        if storage.getRefreshToken() != nil && (storage.getExpiresAt()?.timeIntervalSinceNow ?? 0) < 30 {
            try await refresh()
        }
        return storage.getAccessToken()
    }

    func refresh() async throws {
        if let pending { return try await pending.value }
        let previous = storage.getAccessToken()
        let task = Task {
            // Refresh token rotation must also be serialized between films.
            let root = FileStorage.appSupportURL
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let fd = open(root.appending(path: "core-auth.lock").path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw BackendError.unauthorized }
            defer { close(fd) }
            while flock(fd, LOCK_EX | LOCK_NB) != 0 {
                guard errno == EWOULDBLOCK else { throw BackendError.unauthorized }
                try await Task.sleep(for: .milliseconds(100))
            }
            guard self.storage.getAccessToken() == previous else { return }
            _ = try await self.session.restore(forceRefresh: true)
        }
        pending = task
        defer { pending = nil }
        try await task.value
    }

    func login() async throws {
        guard let authorize = configuration.authorizeURL, let tokenURL = configuration.tokenURL else {
            throw OAuthError.invalidURL
        }
        let clientID = configuration.clientID
        let scope = configuration.scopes.joined(separator: " ")
        let verifier = UUID().uuidString + UUID().uuidString
        let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64EncodedString()
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "=", with: "")
        let state = UUID().uuidString
        let (code, redirect) = try await Self.browserCallback(authorize, clientID: clientID, scope: scope,
                                                              state: state, challenge: challenge)
        let fields = [
            "grant_type": "authorization_code", "code": code, "redirect_uri": redirect,
            "client_id": clientID, "code_verifier": verifier
        ]
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        var request = URLRequest(url: tokenURL)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(fields.map { key, value in
            "\(key)=\(value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")"
        }.joined(separator: "&").utf8)
        let (data, response) = try await URLSession.shared.data(for: request)
        struct Login: Decodable {
            let access_token: String
            let refresh_token: String?
            let expires_in: TimeInterval?
        }
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let tokens = try? JSONDecoder().decode(Login.self, from: data),
              !tokens.access_token.isEmpty else { throw BackendError.unauthorized }
        if let refresh = tokens.refresh_token { try storage.saveRefreshToken(refresh) }
        else { try storage.deleteRefreshToken() }
        try storage.saveAccessToken(tokens.access_token)
        try storage.saveExpiresAt(Date().addingTimeInterval(tokens.expires_in ?? 3600))
    }

    @concurrent
    private static func browserCallback(_ authorize: URL, clientID: String, scope: String, state: String,
                                        challenge: String) async throws -> (String, String) {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw URLError(.cannotConnectToHost) }
        defer { close(fd) }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, length) == 0 && listen(fd, 4) == 0 && getsockname(fd, $0, &length) == 0
            }
        }
        guard bound else { throw URLError(.cannotConnectToHost) }
        let redirect = "http://127.0.0.1:\(UInt16(bigEndian: address.sin_port))/callback"
        var url = authorize
        url.append(queryItems: [
            .init(name: "client_id", value: clientID), .init(name: "scope", value: scope),
            .init(name: "response_type", value: "code"), .init(name: "state", value: state),
            .init(name: "code_challenge_method", value: "S256"), .init(name: "code_challenge", value: challenge),
            .init(name: "redirect_uri", value: redirect)
        ])
        let browser = Process()
        browser.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        browser.arguments = [url.absoluteString]
        try browser.run()
        let deadline = ContinuousClock.now.advanced(by: .seconds(180))
        var event = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            guard poll(&event, 1, 200) > 0 else { continue }
            let connection = accept(fd, nil, nil)
            guard connection >= 0 else { continue }
            defer { close(connection) }
            var disableSignal: Int32 = 1
            setsockopt(connection, SOL_SOCKET, SO_NOSIGPIPE, &disableSignal, socklen_t(MemoryLayout<Int32>.size))
            var timeout = timeval(tv_sec: 2, tv_usec: 0)
            setsockopt(connection, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            var line = [UInt8]()
            var byte: UInt8 = 0
            while line.count < 8192 && read(connection, &byte, 1) == 1 && byte != 10 { line.append(byte) }
            let parts = String(decoding: line, as: UTF8.self).split(separator: " ")
            guard parts.count == 3, parts[0] == "GET",
                  let callback = URLComponents(string: String(parts[1])), callback.path == "/callback",
                  let items = callback.queryItems, items.first(where: { $0.name == "state" })?.value == state,
                  let code = items.first(where: { $0.name == "code" })?.value, !code.isEmpty else { continue }
            let reply = "HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Type: text/plain\r\n\r\nReturn to Film Studio CLI to finish signing in."
            _ = reply.withCString { write(connection, $0, reply.utf8.count) }
            return (code, redirect)
        }
        throw URLError(.timedOut)
    }
}
