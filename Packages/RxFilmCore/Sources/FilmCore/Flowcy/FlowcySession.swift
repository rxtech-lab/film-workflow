import Foundation
import FilmCoreProtocol

/// Preferences live entirely in the request. In particular, app-default model
/// IDs never require looking up the interactive application's Keychain.
nonisolated struct CoreModelPreferences: Sendable {
    let values: [String: String]
    var subscriptionImageModel: String { values["image"] ?? "" }
    var subscriptionMusicModel: String { values["music"] ?? "" }
    var subscriptionTranscriptionModel: String { values["transcription"] ?? "" }
}

// The desktop services historically accepted AppConfig. Their shared portion
// only needs the model defaults above.
typealias AppConfig = CoreModelPreferences

@MainActor
final class FlowcySession {
    enum Mode: String { case host, env, standalone }

    let preferences: CoreModelPreferences
    let mode: Mode
    let environment: CoreEnvironmentConfig
    private(set) var client: BackendClient
    private(set) var catalog: BackendModelCatalog
    private var reserved: [String: Int] = [:]
    private let cap: Int?

    init(_ params: [String: JSONValue]) throws {
        let auth = params["auth"]?.object ?? [:]
        guard let mode = Mode(rawValue: auth["mode"]?.string ?? "env") else {
            throw RPCError.invalidParams("auth.mode must be host, env or standalone")
        }
        self.mode = mode
        let variables = ProcessInfo.processInfo.environment
        let defaults = ["image", "video", "music", "speech", "transcription", "translation"]
        var values = params["models"]?.object?.compactMapValues(\.string) ?? [:]
        for key in defaults where values[key] == nil {
            values[key] = variables["FILMSTUDIO_\(key.uppercased())_MODEL"]
        }
        preferences = .init(values: values)
        if let input = params["maxCredits"], (input.int ?? -1) < 0 {
            throw RPCError.invalidParams("maxCredits must be a non-negative integer")
        }
        cap = params["maxCredits"]?.int
        let override = variables["FLOWCY_BASE_URL"] ?? BackendConfig.flowcyBaseURL.absoluteString
        let endpoint = params["flowcyBaseURL"]?.string ?? override
        // An attached client must never redirect the daemon owner's secret.
        guard mode == .host || endpoint == override,
              let baseURL = URL(string: endpoint), let host = baseURL.host,
              baseURL.user == nil, baseURL.password == nil,
              baseURL.scheme == "https" ||
              (baseURL.scheme == "http" && ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host))
        else { throw RPCError.invalidParams("Invalid Flowcy endpoint for this auth mode") }
        let config = CoreEnvironmentConfig(flowcyBaseURL: baseURL)
        environment = config
        let owner: any CoreAuthProvider
        switch mode {
        case .host: owner = FixedCoreToken(value: auth["accessToken"]?.string)
        case .env: owner = FixedCoreToken(value: variables["FLOWCY_ACCESS_TOKEN"])
        case .standalone: owner = StandaloneAuth.shared
        }
        let backend = BackendClient(baseURL: baseURL, auth: owner, isFlowcy: true, config: config)
        client = backend
        catalog = BackendModelCatalog.forSession(client: backend)
    }

    func setToken(_ token: String?) throws {
        guard mode == .host, let token else {
            throw RPCError.invalidParams("auth.setToken requires a host session and accessToken")
        }
        client = BackendClient(baseURL: environment.flowcyBaseURL, auth: FixedCoreToken(value: token),
                               isFlowcy: true, config: environment)
        catalog = BackendModelCatalog.forSession(client: client)
    }

    func budget(_ value: JSONValue?) throws -> Int? {
        if let value, (value.int ?? -1) < 0 { throw RPCError.invalidParams("Invalid maxCredits") }
        return [cap, value?.int].compactMap { $0 }.min()
    }

    /// Reserve before suspension. A retry of a held job must not consume its
    /// budget twice, even when two requests interleave on the main actor.
    @discardableResult
    func reserve(_ key: String, credits: Int, limit: Int?) throws -> Bool {
        guard let limit else { return false }
        let remaining = reserved.reduce(limit) { available, entry in
            entry.key == key ? available : max(0, available - entry.value)
        }
        guard credits <= remaining else {
            throw billing(available: remaining, required: credits, reason: "maxCredits")
        }
        // Never release a previous attempt's hold when a retry fails early.
        let previous = reserved[key]
        reserved[key] = max(credits, previous ?? 0)
        return previous == nil
    }

    func release(_ key: String) { reserved[key] = nil }

    func billing(available: Int = 0, required: Int = 0, reason: String) -> RPCError {
        .init(-32011, "billing.required", data: .object([
            "flowcyBillingURL": .string(environment.billingURL.absoluteString),
            "reason": .string(reason), "availableCredits": .int(available), "requiredCredits": .int(required),
            "shortfall": .int(max(0, max(0, required) - max(0, available)))
        ]))
    }

    func translate(_ error: Error) -> Error {
        if Task.isCancelled { return RPCError.cancelled }
        switch error {
        case BackendError.unauthorized, BackendError.notSignedIn, AuthSessionClient.SessionError.rejected:
            return RPCError(-32010, "auth.required", data: .object([
                "flowcyBillingURL": .string(environment.billingURL.absoluteString)
            ]))
        case BackendError.flowcySubscriptionRequired:
            return billing(reason: "flowcy_subscription_required")
        case BackendError.insufficientCredits(let available, let required, _):
            return billing(available: available, required: required, reason: "insufficient_credits")
        case BackendError.server(402, _): return billing(reason: "billing")
        case BackendError.badRequest(let message): return RPCError.invalidParams(message)
        case LocalVideoGenError.busy: return RPCError(-32013, "mlx.busy")
        default: return error
        }
    }
}
