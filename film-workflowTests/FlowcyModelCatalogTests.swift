import Foundation
import Testing

@testable import film_workflow

struct FlowcyModelCatalogTests {
    @Test func catalogAndBillingUseBuildEnvironment() {
        #if DEBUG
        #expect(BackendConfig.flowcyBaseURL.absoluteString == "http://localhost:3000")
        #expect(BackendConfig.flowcyBillingURL.absoluteString == "http://localhost:3000/dashboard/settings/billing")
        #else
        #expect(BackendConfig.flowcyBaseURL.absoluteString == "https://flowcy.dev")
        #expect(BackendConfig.flowcyBillingURL.absoluteString == "https://flowcy.dev/dashboard/settings/billing")
        #endif
    }

    private actor Source {
        private(set) var requests = 0

        func fetch() -> [PickableModel] {
            requests += 1
            return AICapability.allCases.map { capability in
                // Flowcy can expose the same ID under multiple capabilities.
                PickableModel(id: "model-\(requests)", provider: "gateway",
                              displayName: capability.rawValue, capability: capability.rawValue,
                              estimate: nil)
            }
        }
    }

    @Test func allPickersShareOneCatalogAndRefreshTogether() async throws {
        let key = "test.flowcy.catalog.\(UUID())"
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let source = Source()
        let catalog = BackendModelCatalog(cacheKey: key) { await source.fetch() }

        async let chat = catalog.models(capability: .chat)
        async let image = catalog.models(capability: .image)
        let (chatRows, imageRows) = try await (chat, image)
        #expect(chatRows.map(\.capability) == ["chat"])
        #expect(imageRows.map(\.capability) == ["image"])

        for capability in AICapability.allCases {
            let rows = try await catalog.models(capability: capability)
            #expect(rows.map(\.displayName) == [capability.rawValue])
            #expect(rows.map(\.id) == ["model-1"])
        }
        #expect(await source.requests == 1)

        let refreshed = try await catalog.models(forceRefresh: true)
        #expect(Set(refreshed.map(\.id)) == ["model-2"])
        let reopened = BackendModelCatalog(cacheKey: key) { await source.fetch() }
        #expect(try await reopened.models() == refreshed)
        #expect(await source.requests == 2)
    }

    @Test func failedExplicitRefreshReportsErrorAndPreservesLastCatalog() async throws {
        let key = "test.flowcy.catalog.\(UUID())"
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let source = Source()
        let first = BackendModelCatalog(cacheKey: key) { await source.fetch() }
        let saved = try await first.models()
        let offline = BackendModelCatalog(cacheKey: key) { throw URLError(.notConnectedToInternet) }
        await #expect(throws: URLError.self) {
            try await offline.models(forceRefresh: true)
        }
        #expect(try await offline.models() == saved)
    }

    @Test func expiredFlowcyCacheSurvivesServiceOutageButCannotMaskSignInFailure() async throws {
        let key = "test.flowcy.catalog.\(UUID())"
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let row = ["id": "last-known", "provider": "gateway", "displayName": "Last known", "capability": "chat"]
        let snapshot: [String: Any] = ["fetchedAt": 0, "models": [row]]
        UserDefaults.standard.set(try JSONSerialization.data(withJSONObject: snapshot), forKey: key)

        let unavailable = BackendModelCatalog(cacheKey: key) { throw BackendError.server(503, nil) }
        #expect(try await unavailable.models(capability: .chat).map(\.id) == ["last-known"])
        let signedOut = BackendModelCatalog(cacheKey: key) { throw BackendError.unauthorized }
        await #expect(throws: BackendError.self) { try await signedOut.models() }
    }
}
