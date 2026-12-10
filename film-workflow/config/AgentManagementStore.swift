#if os(macOS)
import Foundation
import Observation
import RxAgentSDK
import RxAgentManagement

@MainActor @Observable
final class AgentManagementStore {
    static let shared = AgentManagementStore()
    let service: AgentManagementService
    private let defaults: UserDefaults
    var clients: [ManagedACPClient] = []
    var loadError: String?
    var selectedID: String {
        didSet { defaults.set(selectedID, forKey: "agent.acp.selected") }
    }
    var selected: ManagedACPClient? { clients.first { $0.id == selectedID && $0.enabled } }
    init(service: AgentManagementService? = nil, defaults: UserDefaults = .standard) {
        self.service = service ?? AgentManagementService(root: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("RxFilm/agents"))
        self.defaults = defaults
        selectedID = defaults.string(forKey: "agent.acp.selected") ?? ""
    }
    func load() async {
        do {
            clients = try await service.load()
            if !clients.contains(where: { $0.id == selectedID && $0.enabled }) {
                selectedID = clients.first(where: \.enabled)?.id ?? ""
            }
            loadError = nil
        }
        catch { loadError = error.localizedDescription }
    }
    func save(_ client: ManagedACPClient) async throws {
        try await service.saveClient(client)
        await load()
    }
    func install(_ entry: AgentRegistryEntry) async throws {
        let path = await ShellEnvironment.shared.resolvedPath()
        try await service.installClient(entry, path: path)
        await load()
    }
    func remove(_ client: ManagedACPClient) async throws {
        do {
            try await service.removeClient(client)
        } catch {
            await load()
            throw error
        }
        await load()
    }
}
#endif
