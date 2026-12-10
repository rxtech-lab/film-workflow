#if os(macOS)
import XCTest
import RxAgentManagement
@testable import film_workflow

@MainActor
final class ACPClientSelectionTests: XCTestCase {
    func testInstalledClientsLoadAndRepairMissingDefault() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "acp-selection-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { try? FileManager.default.removeItem(at: root); defaults.removePersistentDomain(forName: suite) }
        defaults.set("removed-client", forKey: "agent.acp.selected")
        let service = AgentManagementService(root: root)
        let disabled = ManagedACPClient(name: "Disabled", command: "/bin/false", enabled: false)
        let installed = ManagedACPClient(name: "OpenCode V2", command: "/usr/bin/true")
        try await service.save([disabled, installed])
        let store = AgentManagementStore(service: service, defaults: defaults)
        await store.load()
        XCTAssertNil(store.loadError)
        XCTAssertEqual(store.clients.map(\.name), ["Disabled", "OpenCode V2"])
        XCTAssertEqual(store.selected?.id, installed.id)
        XCTAssertEqual(defaults.string(forKey: "agent.acp.selected"), installed.id)
    }

    func testClientSelectionIsPerThreadAndClearsOnlyPreviousACPModel() throws {
        let first = ManagedACPClient(name: "First", command: "/usr/bin/true")
        let second = ManagedACPClient(name: "Second", command: "/bin/true", arguments: ["--acp"])
        let thread = film_workflow.AgentThread()
        let other = film_workflow.AgentThread()
        try thread.selectACPClient(first)
        thread.setModelOverride("previous-client-model", for: .acp)
        thread.setModelOverride("codex-model", for: .codex)
        thread.setProviderSessionID("first-client-session", for: .acp)
        thread.setProviderSessionID("codex-session", for: .codex)
        try thread.selectACPClient(second)
        XCTAssertEqual(thread.backendOverride, .acp)
        XCTAssertEqual(thread.configuredACPClient, second)
        XCTAssertNil(thread.modelOverride(for: .acp))
        XCTAssertEqual(thread.modelOverride(for: .codex), "codex-model")
        XCTAssertNil(thread.providerSessionID(for: .acp))
        XCTAssertEqual(thread.providerSessionID(for: .codex), "codex-session")
        XCTAssertNil(other.configuredACPClient)
    }

    func testModelSelectionSurvivesReselectingClientAndDefaultClearsIt() throws {
        let client = ManagedACPClient(name: "Fixture", command: "/usr/bin/true")
        let thread = film_workflow.AgentThread()
        try thread.selectACPClient(client)
        thread.setModelOverride("provider/model", for: .acp)
        thread.setProviderSessionID("existing-session", for: .acp)
        try thread.selectACPClient(client)
        XCTAssertEqual(thread.modelOverride(for: .acp), "provider/model")
        XCTAssertEqual(thread.providerSessionID(for: .acp), "existing-session")
        thread.setModelOverride(nil, for: .acp)
        XCTAssertNil(thread.modelOverride(for: .acp))
        XCTAssertEqual(thread.configuredACPClient?.id, client.id)
    }

    func testDisabledClientsCannotBeSelected() throws {
        let thread = film_workflow.AgentThread()
        try thread.selectACPClient(ManagedACPClient(name: "Disabled", command: "/bin/false", enabled: false))
        XCTAssertNil(thread.configuredACPClient)
        XCTAssertNil(thread.backendOverride)
    }

    func testNewChatResolvesInheritedClientAfterRegistryLoads() async throws {
        let settings = AgentSettings.shared
        let previous = (settings.lastPickedBackendRaw, settings.lastPickedACPClientID,
                        settings.lastPickedModelOverridesJSON, settings.lastPickedEffortOverridesJSON)
        defer {
            (settings.lastPickedBackendRaw, settings.lastPickedACPClientID,
             settings.lastPickedModelOverridesJSON, settings.lastPickedEffortOverridesJSON) = previous
        }

        let client = ManagedACPClient(name: "Picked", command: "/usr/bin/true")
        let thread = film_workflow.AgentThread()
        try thread.selectACPClient(client)
        thread.setModelOverride("picked/model", for: .acp)
        settings.rememberPick(from: thread)

        let fresh = film_workflow.AgentThread.startingFromLastPick(target: thread.target)
        XCTAssertEqual(fresh.backendOverride, .acp)
        XCTAssertNil(fresh.configuredACPClient)
        XCTAssertEqual(fresh.inheritedACPClientID, client.id)

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "acp-inheritance-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { try? FileManager.default.removeItem(at: root); defaults.removePersistentDomain(forName: suite) }
        let service = AgentManagementService(root: root)
        let store = AgentManagementStore(service: service, defaults: defaults)
        var updated = client
        updated.command = "/bin/true"
        try await service.save([updated])
        XCTAssertNil(fresh.availableACPClient(in: store))
        await store.load()
        try fresh.pinACPClientIfNeeded(in: store)
        XCTAssertEqual(fresh.configuredACPClient, updated)
        XCTAssertEqual(fresh.modelOverride(for: .acp), "picked/model")
        XCTAssertNil(fresh.providerSessionID(for: .acp))
        XCTAssertEqual(thread.availableACPClient(in: store), client)
    }

    func testUnavailableInheritedClientFallsBackButPinnedConversationRequiresReselection() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "acp-fallback-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { try? FileManager.default.removeItem(at: root); defaults.removePersistentDomain(forName: suite) }
        let store = AgentManagementStore(service: AgentManagementService(root: root), defaults: defaults)
        let original = ManagedACPClient(name: "First", command: "/usr/bin/true")
        let fallback = ManagedACPClient(name: "Second", command: "/bin/true")
        let existing = film_workflow.AgentThread()
        try existing.selectACPClient(original)
        let fresh = film_workflow.AgentThread(backend: .acp)
        fresh.inheritedACPClientID = original.id
        fresh.setModelOverride("first/model", for: .acp)

        await store.load()
        try fresh.pinACPClientIfNeeded(in: store)
        XCTAssertNil(fresh.configuredACPClient)
        try await store.save(fallback)
        var disabled = original
        disabled.enabled = false
        try await store.save(disabled)
        XCTAssertNil(existing.availableACPClient(in: store))
        try fresh.pinACPClientIfNeeded(in: store)
        XCTAssertEqual(fresh.configuredACPClient, fallback)
        XCTAssertNil(fresh.modelOverride(for: .acp))

        try await store.remove(disabled)
        XCTAssertNil(existing.availableACPClient(in: store))
        try existing.selectACPClient(fallback)
        XCTAssertEqual(existing.availableACPClient(in: store), fallback)
    }
}
#endif
