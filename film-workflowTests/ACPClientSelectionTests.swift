#if os(macOS)
import XCTest
import RxAgentSDK
@testable import film_workflow

@MainActor
final class ACPClientSelectionTests: XCTestCase {
    private func store(at root: URL, defaults: UserDefaults) -> AgentManagementStore {
        let sdk = ACPClientStore(file: root.appending(path: "Film/clients.json"))
        return AgentManagementStore(manager: AgentClientManager(store: sdk), support: root, defaults: defaults)
    }

    private func item(_ name: String, enabled: Bool = true) -> ManagedACPClient {
        ManagedACPClient(id: UUID().uuidString, name: name, enabled: enabled, registryID: nil)
    }

    private func profile(_ item: ManagedACPClient, enabled: Bool = true) -> ACPClientProfile {
        .init(installation: .init(id: item.id, name: item.name,
                                  launch: .custom(command: "/usr/bin/true", args: [])), enabled: enabled)
    }

    func testInstalledClientsReuseBinariesWithoutImportingCredentialsOrChangingRxCode() async throws {
        let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { try? FileManager.default.removeItem(at: root); defaults.removePersistentDomain(forName: suite) }
        let rx = ACPClientStore(file: root.appending(path: "app.rxlab.flowcy.code/AgentClients/clients.json"))
        let install = ACPInstallation(registryID: "sample", name: "Sample",
                                      launch: .binary(path: "/usr/bin/true", args: ["acp"]),
                                      extraEnvironment: ["TEST_PRIVATE": "not-for-import"])
        var source = ACPClientProfile(installation: install)
        source.recordSignIn(method: .init(id: "login", name: "Login"), supportsLogout: true,
                            account: .init(name: "Personal"))
        try rx.save([source], replacing: [])
        let legacy = root.appending(path: "RxFilm/agents/clients.json")
        try FileManager.default.createDirectory(at: legacy.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"[{"id":"old","name":"Old","command":"/bin/false","arguments":[],"enabled":false}]"#.utf8).write(to: legacy)
        let store = store(at: root, defaults: defaults)
        XCTAssertEqual(store.clients.map(\.name), ["Old", "Sample"])
        let imported = try XCTUnwrap(store.manager.profiles.last)
        XCTAssertEqual(imported.installation.launch, install.launch)
        XCTAssertTrue(imported.installation.extraEnvironment.isEmpty)
        XCTAssertTrue(imported.accounts.isEmpty)
        XCTAssertEqual(try store.client(for: XCTUnwrap(store.selected)).id, .acp("sample"))
        var local = imported
        local.enabled = false
        local.installation.extraArguments = ["--local"]
        try store.manager.saveProfile(local)
        let previous = source
        source.installation.version = "2"
        source.installation.launch = .binary(path: "/bin/echo", args: ["acp"])
        try rx.save([source], replacing: [previous])
        store.refreshDownloads()
        let upgraded = try XCTUnwrap(store.manager.profiles.last)
        XCTAssertEqual(upgraded.installation.launch, source.installation.launch)
        XCTAssertEqual(upgraded.installation.extraArguments, ["--local"])
        XCTAssertFalse(upgraded.enabled)
        XCTAssertTrue(upgraded.accounts.isEmpty)
        try await store.manager.remove(clientID: .acp("sample"))
        store.refreshDownloads()
        XCTAssertNil(store.selected)
        XCTAssertEqual(try rx.load(), [source])
    }

    func testClientSelectionIsPerThreadAndClearsOnlyPreviousACPModel() throws {
        let first = item("First")
        let second = item("Second")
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
        let client = item("Fixture")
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
        try thread.selectACPClient(item("Disabled", enabled: false))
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

        let client = item("Picked")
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
        let store = store(at: root, defaults: defaults)
        let updated = ManagedACPClient(id: client.id, name: "Updated", enabled: true, registryID: nil)
        XCTAssertNil(fresh.availableACPClient(in: store))
        try store.manager.saveProfile(profile(updated))
        try fresh.pinACPClientIfNeeded(in: store)
        XCTAssertEqual(fresh.configuredACPClient, updated)
        XCTAssertEqual(fresh.modelOverride(for: .acp), "picked/model")
        XCTAssertNil(fresh.providerSessionID(for: .acp))
        XCTAssertEqual(thread.availableACPClient(in: store), updated)
    }

    func testUnavailableInheritedClientFallsBackButPinnedConversationRequiresReselection() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "acp-fallback-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { try? FileManager.default.removeItem(at: root); defaults.removePersistentDomain(forName: suite) }
        let store = store(at: root, defaults: defaults)
        let original = item("First")
        let fallback = item("Second")
        let existing = film_workflow.AgentThread()
        try existing.selectACPClient(original)
        let fresh = film_workflow.AgentThread(backend: .acp)
        fresh.inheritedACPClientID = original.id
        fresh.setModelOverride("first/model", for: .acp)

        try fresh.pinACPClientIfNeeded(in: store)
        XCTAssertNil(fresh.configuredACPClient)
        try store.manager.saveProfile(profile(fallback))
        try store.manager.saveProfile(profile(original, enabled: false))
        XCTAssertNil(existing.availableACPClient(in: store))
        try fresh.pinACPClientIfNeeded(in: store)
        XCTAssertEqual(fresh.configuredACPClient, fallback)
        XCTAssertNil(fresh.modelOverride(for: .acp))

        try await store.manager.remove(clientID: original.clientID)
        XCTAssertNil(existing.availableACPClient(in: store))
        try existing.selectACPClient(fallback)
        XCTAssertEqual(existing.availableACPClient(in: store), fallback)
    }
}
#endif
