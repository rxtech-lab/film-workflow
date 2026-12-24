import Foundation
#if canImport(FilmCoreProtocol)
import FilmCoreProtocol
#endif

actor BackendClient {
    #if FILM_CORE
    // No ambient credentials. Calls outside an initialized request fail closed.
    static var flowcy: BackendClient { FlowcyRequest.client ?? anonymous }
    static var shared: BackendClient { anonymous }
    private static let anonymous = BackendClient(baseURL: BackendConfig.flowcyBaseURL, auth: FixedCoreToken(value: nil))
    #else
    static let shared = BackendClient(baseURL: BackendConfig.apiBaseURL, auth: AppBackendAuth())
    static let flowcy = BackendClient(baseURL: BackendConfig.flowcyBaseURL, auth: AppBackendAuth(), isFlowcy: true)
    #endif

    private let baseURL: URL
    private let auth: any CoreAuthProvider
    private let config: CoreEnvironmentConfig
    private let isFlowcy: Bool

    init(baseURL: URL, auth: any CoreAuthProvider, isFlowcy: Bool = false, config: CoreEnvironmentConfig = .defaults) {
        self.baseURL = baseURL
        self.auth = auth
        self.isFlowcy = isFlowcy
        self.config = config
    }

    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        return encoder
    }()

    private let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return decoder
    }()

    func get<Response: Decodable>(_ path: String, query: [URLQueryItem] = []) async throws -> Response {
        try await send(path: path, method: "GET", body: nil, query: query)
    }

    func post<Body: Encodable, Response: Decodable>(
        _ path: String,
        body: Body,
        idempotencyKey: String? = nil
    ) async throws -> Response {
        try await send(
            path: path,
            method: "POST",
            body: try encoder.encode(body),
            idempotencyKey: idempotencyKey
        )
    }

    func data(
        _ path: String,
        method: String = "GET",
        body: Data? = nil,
        contentType: String? = nil,
        idempotencyKey: String? = nil
    ) async throws -> Data {
        try await perform(
            path: path,
            method: method,
            body: body,
            contentType: contentType,
            idempotencyKey: idempotencyKey,
            retryingAuth: true
        )
    }

    func upload(
        _ path: String,
        fromFile fileURL: URL,
        contentType: String,
        idempotencyKey: String? = nil
    ) async throws -> Data {
        try await performUpload(
            path: path,
            fileURL: fileURL,
            contentType: contentType,
            idempotencyKey: idempotencyKey,
            retryingAuth: true
        )
    }

    private func send<Response: Decodable>(
        path: String,
        method: String,
        body: Data?,
        query: [URLQueryItem] = [],
        idempotencyKey: String? = nil
    ) async throws -> Response {
        let data = try await perform(
            path: path,
            method: method,
            body: body,
            query: query,
            contentType: body == nil ? nil : "application/json",
            idempotencyKey: idempotencyKey,
            retryingAuth: true
        )
        do { return try decoder.decode(Response.self, from: data) }
        catch { throw BackendError.decoding(error) }
    }

    private func perform(
        path: String,
        method: String,
        body: Data?,
        query: [URLQueryItem] = [],
        contentType: String?,
        idempotencyKey: String?,
        retryingAuth: Bool
    ) async throws -> Data {
        guard let token = try await auth.token(), !token.isEmpty else {
            throw BackendError.notSignedIn
        }
        var url = baseURL.appending(path: path.trimmingCharacters(in: CharacterSet(charactersIn: "/")))
        if !query.isEmpty {
            url.append(queryItems: query)
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        if isFlowcy { request.setValue("true", forHTTPHeaderField: "X-Flowcy-Require-Subscription") }
        request.httpBody = body
        request.timeoutInterval = 300
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(config.acceptLanguage, forHTTPHeaderField: "Accept-Language")
        request.setValue(Self.platform, forHTTPHeaderField: "X-Client-Platform")
        request.setValue(config.version, forHTTPHeaderField: "X-Client-Version")
        request.setValue(config.deviceID, forHTTPHeaderField: "X-Client-Device-Id")
        request.setValue(FilmProtocol.localHostName, forHTTPHeaderField: "X-Client-Device-Name")
        if let contentType { request.setValue(contentType, forHTTPHeaderField: "Content-Type") }
        if let idempotencyKey { request.setValue(idempotencyKey, forHTTPHeaderField: "Idempotency-Key") }

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw BackendError.server(0, nil) }
        if http.statusCode == 401, retryingAuth {
            do { try await auth.refresh() }
            catch { throw BackendError.unauthorized }
            return try await perform(path: path, method: method, body: body, query: query, contentType: contentType, idempotencyKey: idempotencyKey, retryingAuth: false)
        }
        try await validate(data: data, response: http)
        return data
    }

    private func performUpload(
        path: String,
        fileURL: URL,
        contentType: String,
        idempotencyKey: String?,
        retryingAuth: Bool
    ) async throws -> Data {
        guard let token = try await auth.token(), !token.isEmpty else {
            throw BackendError.notSignedIn
        }
        let url = baseURL.appending(
            path: path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        )
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 30 * 60
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(config.acceptLanguage, forHTTPHeaderField: "Accept-Language")
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        request.setValue(Self.platform, forHTTPHeaderField: "X-Client-Platform")
        request.setValue(config.version, forHTTPHeaderField: "X-Client-Version")
        request.setValue(config.deviceID, forHTTPHeaderField: "X-Client-Device-Id")
        if let idempotencyKey { request.setValue(idempotencyKey, forHTTPHeaderField: "Idempotency-Key") }

        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 30 * 60
        configuration.timeoutIntervalForResource = 30 * 60
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.upload(for: request, fromFile: fileURL)
        guard let http = response as? HTTPURLResponse else { throw BackendError.server(0, nil) }
        if http.statusCode == 401, retryingAuth {
            do { try await auth.refresh() }
            catch { throw BackendError.unauthorized }
            return try await performUpload(
                path: path,
                fileURL: fileURL,
                contentType: contentType,
                idempotencyKey: idempotencyKey,
                retryingAuth: false
            )
        }
        try await validate(data: data, response: http)
        return data
    }

    func validate(
        data: Data,
        response http: HTTPURLResponse,
        showFlowcyPlans: (@MainActor () -> Void)? = nil
    ) async throws {
        if http.statusCode == 401 { throw BackendError.unauthorized }
        if isFlowcy, http.statusCode == 402 {
            let payload = try? decoder.decode(ErrorPayload.self, from: data)
            if payload?.code == "flowcy_subscription_required" {
                if let showFlowcyPlans { await showFlowcyPlans() }
                else { await auth.requiresSubscription() }
                throw BackendError.flowcySubscriptionRequired
            }
            // Credit shortfalls share the structured error below.
        }
        if http.statusCode == 402 {
            let payload = try? decoder.decode(CreditErrorPayload.self, from: data)
            throw BackendError.insufficientCredits(
                available: payload?.availablePoints ?? 0,
                required: payload?.requiredPoints ?? 0,
                creditsURL: payload?.creditsUrl.flatMap { URL(string: $0, relativeTo: BackendConfig.webBaseURL) }
            )
        }
        guard (200..<300).contains(http.statusCode) else {
            let payload = try? decoder.decode(ErrorPayload.self, from: data)
            if payload?.code == "model_not_allowed"
                || (isFlowcy && http.statusCode == 403 && payload?.error == "Agent model is not available") {
                throw BackendError.modelUnavailable(model: "", capability: nil)
            }
            if payload?.code == "price_not_found" {
                throw BackendError.priceUnavailable(payload?.error ?? "model")
            }
            if http.statusCode == 408 || http.statusCode == 429 {
                throw BackendError.server(http.statusCode, payload?.error)
            }
            if (400..<500).contains(http.statusCode) {
                throw BackendError.badRequest(payload?.error ?? "The request was rejected.")
            }
            throw BackendError.server(http.statusCode, payload?.error)
        }
    }

    private struct ErrorPayload: Decodable {
        let code: String?
        let error: String?

        private enum Keys: String, CodingKey { case code, error, message }

        init(from decoder: Decoder) throws {
            let body = try decoder.container(keyedBy: Keys.self)
            if let detail = try? body.nestedContainer(keyedBy: Keys.self, forKey: .error) {
                code = try detail.decodeIfPresent(String.self, forKey: .code)
                error = try detail.decodeIfPresent(String.self, forKey: .message)
            } else {
                code = try body.decodeIfPresent(String.self, forKey: .code)
                error = try body.decodeIfPresent(String.self, forKey: .error)
            }
        }
    }
    private struct CreditErrorPayload: Decodable {
        let availablePoints: Int
        let requiredPoints: Int
        let creditsUrl: String?
    }

    private static var platform: String {
        #if os(macOS)
        "macos"
        #else
        "ios"
        #endif
    }
}
