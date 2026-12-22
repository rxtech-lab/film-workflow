import Foundation

nonisolated struct PickableModel: Codable, Identifiable, Hashable, Sendable {
    struct Estimate: Codable, Hashable, Sendable {
        let unit: String
        let pointsPerUnit: Int
    }

    let id: String
    let provider: String
    let displayName: String
    let capability: String
    let estimate: Estimate?
    /// The model the server curation says a picker should preselect for this
    /// capability. Optional, and `var` so the memberwise initializer defaults
    /// it: a snapshot cached before this key existed still has to decode, and
    /// callers that only care about the id should not have to spell it.
    var isDefault: Bool?

    /// The catalog's own recommendation, for code choosing a model with
    /// nothing saved to go on.
    var isPreferred: Bool { isDefault == true }
}

nonisolated private struct ModelCatalogResponse: Codable { let models: [PickableModel] }
nonisolated private struct ModelCatalogCache: Codable { let fetchedAt: Date; let models: [PickableModel] }

actor BackendModelCatalog {
    static var shared: BackendModelCatalog { FlowcyRequest.catalog ?? defaultCatalog }
    private static let defaultCatalog = BackendModelCatalog(
        cacheKey: "flowcy.modelCatalog.\(BackendConfig.flowcyBaseURL.absoluteString)"
    ) {
        let response: ModelCatalogResponse = try await BackendClient.flowcy.get("api/v1/models")
        return response.models
    }

    static func forSession(client: BackendClient) -> BackendModelCatalog {
        BackendModelCatalog(cacheKey: nil) {
            let response: ModelCatalogResponse = try await client.get("api/v1/models")
            return response.models
        }
    }

    private let cacheKey: String?
    private var localCache: ModelCatalogCache?
    private let fetch: @Sendable () async throws -> [PickableModel]
    private let ttl: TimeInterval = 60 * 60
    private var inFlight: Task<[PickableModel], Error>?

    init(cacheKey: String?, fetch: @escaping @Sendable () async throws -> [PickableModel]) {
        self.cacheKey = cacheKey
        self.fetch = fetch
    }

    func models(forceRefresh: Bool = false) async throws -> [PickableModel] {
        let cache = localCache ?? cacheKey.flatMap { UserDefaults.standard.data(forKey: $0) }.flatMap {
            try? JSONDecoder().decode(ModelCatalogCache.self, from: $0)
        }
        if inFlight == nil, !forceRefresh, let cache, Date().timeIntervalSince(cache.fetchedAt) < ttl {
            return cache.models
        }
        do {
            return try await refresh()
        } catch {
            guard !forceRefresh, let cache else { throw error }
            switch error {
            case let failure as URLError where failure.code != .cancelled:
                return cache.models
            case BackendError.server(let status, _) where status >= 500 || status == 408 || status == 429:
                return cache.models
            default:
                throw error
            }
        }
    }

    private func refresh() async throws -> [PickableModel] {
        if let inFlight { return try await inFlight.value }
        let task = Task {
            let models = try await fetch()
            let snapshot = ModelCatalogCache(fetchedAt: Date(), models: models)
            if let cacheKey, let data = try? JSONEncoder().encode(snapshot) {
                UserDefaults.standard.set(data, forKey: cacheKey)
            }
            if cacheKey == nil { localCache = snapshot }
            return models
        }
        inFlight = task
        defer { inFlight = nil }
        return try await task.value
    }

    func models(capability: AICapability, forceRefresh: Bool = false) async throws -> [PickableModel] {
        try await models(forceRefresh: forceRefresh).filter { $0.capability == capability.rawValue }
    }
}
