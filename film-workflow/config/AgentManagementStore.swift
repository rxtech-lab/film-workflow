#if os(macOS)
import Foundation
import Observation
import RxAgentSDK

/// The only ACP metadata a conversation needs. Legacy snapshots also contained
/// the launch command. Resolve that from the live profile, never from a film.
nonisolated struct ManagedACPClient: Codable, Identifiable, Hashable {
    let id: String
    let name: String
    let enabled: Bool
    let registryID: String?

    var clientID: AgentClientID {
        id == Self.antigravityID ? .antigravity : .acp(registryID ?? id)
    }

    static let antigravityID = "film-official-antigravity"
}

@MainActor @Observable
final class AgentManagementStore {
    // Real client discovery can launch CLIs that read credentials themselves.
    static let usesPreviewClients = ProcessInfo.processInfo.arguments.contains("-uiTesting")
        || ProcessInfo.processInfo.arguments.contains("-agentPresetUITest")

    static let shared: AgentManagementStore = {
        if usesPreviewClients {
            return AgentManagementStore(manager: .preview())
        }
        return AgentManagementStore(manager: AgentClientManager(), support: .applicationSupportDirectory)
    }()

    let manager: AgentClientManager
    private let support: URL?
    private let defaults: UserDefaults
    private(set) var importError: String?
    private(set) var localModels: [RxCodeChatModel] = []
    private(set) var localRevision = 0
    @ObservationIgnored private var discovery: Task<Void, Never>?
    @ObservationIgnored private var modelScan: Task<Void, Never>?

    var revision: Int { manager.revision + localRevision }
    var clients: [ManagedACPClient] {
        var clients = manager.profiles.map {
            ManagedACPClient(id: $0.id, name: $0.installation.name,
                             enabled: $0.enabled, registryID: $0.installation.registryID)
        }
        if manager.antigravity != nil {
            clients.append(.init(id: ManagedACPClient.antigravityID, name: "Google Antigravity",
                                 enabled: true, registryID: nil))
        }
        return clients
    }

    var selectedID: String {
        didSet { defaults.set(selectedID, forKey: "agent.acp.selected") }
    }

    var selected: ManagedACPClient? {
        clients.first { $0.id == selectedID && $0.enabled } ?? clients.first(where: \.enabled)
    }

    init(manager: AgentClientManager, support: URL? = nil, defaults: UserDefaults = .standard) {
        self.manager = manager
        self.support = support
        self.defaults = defaults
        selectedID = defaults.string(forKey: "agent.acp.selected") ?? ""
        refreshDownloads()
    }

    /// Share the manager with Settings and all windows. A view being dismissed
    /// must not cancel discovery for the rest of the app.
    func load() async {
        if !manager.hasLoaded {
            if discovery == nil {
                discovery = Task { [manager] in await manager.refresh(checkUpdates: false) }
            }
            await discovery?.value
            discovery = nil
        }
        await modelScan?.value
        if let selected, selectedID != selected.id { selectedID = selected.id }
    }

    /// Both apps use the SDK's native runtime directory. ACP installations are
    /// per-host, so reference the downloaded executable in place. Keep account
    /// directories, credentials, and profile edits private to each application.
    func refreshDownloads() {
        guard let support else { return }
        if modelScan == nil {
            // A split model can have hundreds of files. Keep disk checks off
            // the main actor and coalesce activation events across windows.
            let scan = Task.detached(priority: .utility) { RxCodeChatModel.installed(in: support) }
            modelScan = Task { [weak self] in
                let models = await scan.value
                guard let self else { return }
                self.modelScan = nil
                if models != self.localModels {
                    self.localModels = models
                    self.localRevision += 1
                }
            }
        }
        guard manager.lastStorageError == nil else { return }
        var errors = [String]()
        do {
            let legacy = support.appending(path: "RxFilm/agents/clients.json")
            if FileManager.default.fileExists(atPath: legacy.path) {
                for old in try JSONDecoder().decode([LegacyClient].self, from: Data(contentsOf: legacy)) {
                    try importProfile(old.profile, source: "legacy")
                }
            }
        } catch { errors.append(error.localizedDescription) }
        do {
            let rxCode = ACPClientStore(file: support.appending(path: "app.rxlab.flowcy.code/AgentClients/clients.json"))
            for profile in try rxCode.load() {
                let item = profile.installation
                guard item.registryID != nil else { continue }
                let installation = ACPInstallation(
                    id: item.id, registryID: item.registryID, version: item.version,
                    name: item.name, launch: item.launch, icon: item.icon
                )
                try importProfile(.init(installation: installation, enabled: profile.enabled), source: "rxcode")
            }
        } catch { errors.append(error.localizedDescription) }
        importError = errors.isEmpty ? nil : errors.joined(separator: "\n")
    }

    private func importProfile(_ profile: ACPClientProfile, source: String) throws {
        let key = "agent.import.\(source).\(profile.id)"
        let item = profile.installation
        if let data = defaults.data(forKey: key) {
            // Follow upgrades while the local copy still points at RxCode's
            // installation. Keep local logins, options and disabled state.
            guard let previous = try? JSONDecoder().decode(ACPInstallation.self, from: data),
                  previous != item,
                  var current = manager.profiles.first(where: { $0.id == profile.id }),
                  current.installation.launch == previous.launch,
                  current.installation.version == previous.version,
                  current.installation.registryID == item.registryID else { return }
            current.installation.launch = item.launch
            current.installation.version = item.version
            current.installation.icon = item.icon
            try manager.saveProfile(current)
        } else {
            guard !defaults.bool(forKey: key) else { return }
            if manager.profiles.contains(where: {
                $0.id == profile.id || (item.registryID != nil && $0.installation.registryID == item.registryID)
            }) {
                defaults.set(true, forKey: key)
                return
            }
            try manager.saveProfile(profile)
        }
        // A removed profile must stay removed across refreshes.
        if source == "rxcode" {
            defaults.set(try JSONEncoder().encode(item), forKey: key)
        } else {
            defaults.set(true, forKey: key)
        }
    }

    func client(for item: ManagedACPClient) throws -> any AgentClient {
        guard clients.contains(where: { $0.id == item.id && $0.enabled }),
              let client = try manager.client(for: item.clientID) else {
            throw CaptionAIError.backendUnavailable(.acp, "Choose an enabled client in Settings › Agent.")
        }
        return client
    }

    private struct LegacyClient: Decodable {
        let id, name, command: String
        let arguments: [String]
        let enabled: Bool
        let registryID, version: String?

        var profile: ACPClientProfile {
            let launch: ACPClient.Launch = command.hasPrefix("/")
                ? .binary(path: command, args: arguments)
                : .custom(command: command, args: arguments)
            let installation = ACPInstallation(id: id, registryID: registryID, version: version,
                                               name: name, launch: launch)
            return ACPClientProfile(installation: installation, enabled: enabled)
        }
    }
}
#endif
