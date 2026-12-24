import Foundation
import FoundationModels
import RxAgentSDK

/// The only two places a film conversation can run on iPhone and iPad.
nonisolated enum FilmAgentEngine: String, CaseIterable {
    case flowcy, apple

    var clientID: AgentClientID {
        switch self {
        case .flowcy: "flowcy"
        case .apple: .foundationModels
        }
    }
}

@Observable
final class FilmAgent {
    let agent: Agent
    let account: FilmAccount
    private(set) var engine: FilmAgentEngine
    private(set) var modelID: String?
    private(set) var models: [PickableModel] = []
    private(set) var loading = false
    private(set) var modelError: String?
    @ObservationIgnored private let defaults: UserDefaults
    private static let engineKey = "agent.engine", modelKey = "agent.flowcyModel"

    init(session: EditingSession, account: FilmAccount = .shared, defaults: UserDefaults = .standard,
         complete: @escaping @Sendable (Data) async throws -> Data = { try await FlowcyChat.complete($0) }) {
        self.account = account
        self.defaults = defaults
        let flowcy = OpenAIChatClient(
            id: FilmAgentEngine.flowcy.clientID, displayName: "Flowcy",
            configuration: .hosted(extraBody: ["providerOptions": .object(["gateway": .object(["caching": .string("auto")])])], send: complete),
            capabilities: [.usageReporting, .modelSelection]
        )
        agent = Agent(clients: [flowcy, AppleFilmClient()], tools: FilmTools.all(for: session),
                      context: AgentContext { FilmTools.instructions }, workingDirectory: session.film.storage.packageURL)
        // Both engines replay the transcript, so switching needs no extra digest.
        agent.sendsHandoffSummary = false
        modelID = defaults.string(forKey: Self.modelKey)
        engine = defaults.string(forKey: Self.engineKey).flatMap(FilmAgentEngine.init) ?? (account.signedIn ? .flowcy : .apple)
        activate()
    }

    /// Never falls back to the other engine: one is private, the other is metered.
    var ready: Bool {
        switch engine {
        case .flowcy: account.signedIn && modelID != nil
        case .apple: SystemLanguageModel.default.isAvailable
        }
    }

    var modelName: String {
        switch engine {
        case .flowcy: models.first { $0.id == modelID }?.displayName ?? modelID ?? "Flowcy"
        case .apple: "Apple Intelligence"
        }
    }

    func useApple() {
        engine = .apple
        defaults.set(engine.rawValue, forKey: Self.engineKey)
        activate()
    }

    func useFlowcy(_ model: String) {
        engine = .flowcy
        modelID = model
        defaults.set(engine.rawValue, forKey: Self.engineKey)
        defaults.set(model, forKey: Self.modelKey)
        activate()
    }

    func loadModels(refresh: Bool = false) async {
        guard account.signedIn, !loading else { return }
        loading = true
        modelError = nil
        defer { loading = false }
        do {
            models = try await account.catalog.models(capability: .chat, forceRefresh: refresh)
            guard !models.contains(where: { $0.id == modelID }) else { return }
            modelID = (models.first(where: \.isPreferred) ?? models.first)?.id
            activate()
        } catch is CancellationError {
        } catch { modelError = error.localizedDescription }
    }

    /// Signing in from the model list is a choice to use Flowcy.
    func didSignIn() async {
        account.didSignIn()
        await loadModels(refresh: true)
        if let modelID, models.contains(where: { $0.id == modelID }) { useFlowcy(modelID) }
    }

    func signOut() async {
        agent.stop()
        models = []
        await account.signOut()
    }

    private func activate() {
        if agent.activeClientID != engine.clientID { agent.select(engine.clientID) }
        agent.model = engine == .flowcy ? modelID : nil
    }
}
