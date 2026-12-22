import Foundation

/// Values are captured once per client, even when two clients share one film.
nonisolated struct CoreEnvironmentConfig: Sendable {
    let flowcyBaseURL: URL
    let version: String
    let deviceID: String
    let acceptLanguage: String

    static let defaults = CoreEnvironmentConfig()

    init(flowcyBaseURL: URL? = nil, environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.flowcyBaseURL = flowcyBaseURL ?? BackendConfig.flowcyBaseURL
        self.version = environment["FILMSTUDIO_VERSION"] ?? BackendConfig.clientVersion
        self.deviceID = environment["FILMSTUDIO_DEVICE_ID"] ?? Self.sharedDeviceID()
        self.acceptLanguage = BackendConfig.acceptLanguage
    }

    /// Migrate the app's old identifier once. O_EXCL keeps simultaneous first
    /// launches of the desktop app and film daemons from overwriting each other.
    private static func sharedDeviceID() -> String {
        let root = FileStorage.appSupportURL
        let path = root.appending(path: "device-id")
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        if let stored = try? String(contentsOf: path, encoding: .utf8), !stored.isEmpty { return stored }
        let legacy = UserDefaults().persistentDomain(forName: "rxlab.film-workflow")?["subscription.deviceID"] as? String
        let candidate = legacy.flatMap { $0.isEmpty ? nil : $0 } ?? UUID().uuidString
        try? Data(candidate.utf8).write(to: path, options: .withoutOverwriting)
        return (try? String(contentsOf: path, encoding: .utf8)).flatMap { $0.isEmpty ? nil : $0 } ?? candidate
    }

    var billingURL: URL { flowcyBaseURL.appending(path: "dashboard/settings/billing") }
}

protocol CoreAuthProvider: Sendable {
    func token() async throws -> String?
    func refresh() async throws
    @MainActor func requiresSubscription()
}

extension CoreAuthProvider {
    nonisolated func refresh() async throws { throw BackendError.unauthorized }
    @MainActor func requiresSubscription() {}
}

nonisolated struct FixedCoreToken: CoreAuthProvider {
    let value: String?
    func token() async throws -> String? { value }
}

/// Request-scoped injection so detached daemons and overlapping requests never
/// share mutable bearer credentials, caches or idempotency keys.
nonisolated enum FlowcyRequest {
    @TaskLocal static var client: BackendClient?
    @TaskLocal static var catalog: BackendModelCatalog?
    @TaskLocal static var key: String?
    @TaskLocal static var takeID: UUID?
    @TaskLocal static var videoStarted: (@MainActor @Sendable (String) throws -> Void)?
    @TaskLocal static var musicJob: String?
    @TaskLocal static var musicStarted: (@MainActor @Sendable (String) throws -> Void)?
    @TaskLocal static var progress: (@MainActor @Sendable (Double) -> Void)?
    @TaskLocal static var model: String?
}
