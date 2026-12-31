import RxAgentSDK
import RxAuthSwift
import SwiftUI

/// The welcome window: setup on a first launch, the project picker after that.
struct WelcomeRootView: View {
    @Environment(\.openWindow) private var openWindow
    @State private var setup = SetupStore.shared

    var body: some View {
        Group {
            if setup.isActive {
                // Outside the subscription gate: its curtain would cover the
                // step that signs the user in.
                SetupView(setup: setup)
            } else {
                WelcomeWindowView()
                    .subscriptionGate()
            }
        }
        .onAppear {
            ProjectDocumentController.shared.openWindowRequest = { url in
                openWindow(id: EditorWindowID.value, value: url)
            }
        }
    }
}

/// First-launch setup. One clip, one sentence and one big button at a time.
struct SetupView: View {
    @Bindable var setup: SetupStore

    @Environment(\.openWindow) private var openWindow
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var auth = AuthManager.shared
    @State private var availability = AgentBackendAvailability.shared
    @State private var catalog = AgentModelCatalog.shared
    @State private var agent: AgentBackend
    /// The model picked for each agent. Empty leaves it to the agent.
    @State private var models: [AgentBackend: String] = [:]
    @State private var flowcyModels: [PickableModel] = []
    @State private var isLoadingFlowcyModels = false
    @State private var idea = ""
    @State private var isWorking = false
    @State private var isInstallingAgent = false
    @State private var errorMessage: String?

    private let agents: [AgentBackend] = [.subscription, .claudeCode, .codex]
    private let agentStore = AgentManagementStore.shared

    init(setup: SetupStore, agent: AgentBackend = .subscription) {
        self.setup = setup
        _agent = State(initialValue: agent)
    }

    var body: some View {
        VStack(spacing: 0) {
            SetupClip(step: setup.step)
                .id(setup.step)
                .transition(.opacity)
                .frame(width: 760, height: 324)
                .clipped()

            VStack(spacing: 0) {
                VStack(spacing: 6) {
                    Text(title)
                        .font(.system(size: 28, weight: .bold, design: .rounded))
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("setup.title")
                    Text(message)
                        .font(.system(size: 15))
                        .foregroundStyle(.secondary)
                }
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, hasContent ? 0 : 56)

                // A stack keeps this space on steps with no content, so the
                // buttons never move.
                ZStack { content }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                footer
            }
            .padding(.horizontal, 32)
            .padding(.top, 24)
            .padding(.bottom, 22)
        }
        // The title bar is hidden, so the clip runs up behind the window buttons.
        .ignoresSafeArea(edges: .top)
        .frame(width: 760, height: 664)
        .background(.background)
        .task { await loadAgents() }
        .task(id: auth.isAuthenticated) { await loadFlowcyModels() }
        .task(id: agent) {
            if agent == .codex, isReady(.codex) { await catalog.loadCodexModels(forceRefresh: false) }
        }
        .onChange(of: agentStore.manager.revision) { availability.refresh() }
        .sheet(isPresented: $isInstallingAgent, onDismiss: { availability.refresh() }) {
            AgentClientSettingsView(manager: agentStore.manager,
                                    refreshOnAppear: !AgentManagementStore.usesPreviewClients)
        }
        .alert("Something went wrong", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("OK") { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
    }

    // MARK: - Words

    private var title: LocalizedStringKey {
        switch setup.step {
        case .hello: "Let’s make a video"
        case .account: auth.isAuthenticated ? "You’re signed in" : "Sign in"
        case .agent: "Pick your agent"
        case .buttons: "Three buttons to know"
        case .video: "What’s your first video?"
        }
    }

    private var message: LocalizedStringKey {
        switch setup.step {
        case .hello: "Say what you want. The agent makes it."
        case .account: auth.isAuthenticated ? "Flowcy’s AI is ready to use." : "Your account lets you use Flowcy’s AI."
        case .agent: "The agent builds videos for you."
        case .buttons: "You’ll find them in every film."
        case .video: "Pick one or type your own. It uses some of your AI plan and is saved in Movies."
        }
    }

    // MARK: - Content

    private var hasContent: Bool { setup.step != .hello && setup.step != .account }

    @ViewBuilder
    private var content: some View {
        switch setup.step {
        case .hello:
            EmptyView()
        case .account:
            if auth.isAuthenticated {
                Label {
                    Text(auth.currentUser?.name ?? auth.currentUser?.email ?? String(localized: "RxLab account"))
                } icon: {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                }
                .font(.system(size: 17, weight: .medium))
            }
        case .agent:
            VStack(spacing: 18) {
                HStack(spacing: 12) {
                    ForEach(agents) { backend in
                        // Product names stay the same in every language.
                        SetupChoice(title: Text(verbatim: backend.engineLabel), detail: Text(detail(for: backend)),
                                    systemImage: icon(for: backend), isSelected: agent == backend) {
                            agent = backend
                        }
                        .accessibilityIdentifier("setup.agent.\(backend.rawValue)")
                    }
                }
                // Keeps its space when empty, so the tiles never move.
                ZStack {
                    if isReady(agent) {
                        SetupModelMenu(options: modelOptions, isLoading: agent == .subscription && isLoadingFlowcyModels,
                                       selection: Binding(get: { models[agent] ?? "" }, set: { models[agent] = $0 })) {
                            Task { await loadFlowcyModels() }
                        }
                    }
                }
                .frame(height: 30)
            }
        case .buttons:
            HStack(alignment: .top, spacing: 12) {
                SetupLegend(systemImage: "sparkles", title: "Agent", detail: "Ask for a change")
                SetupLegend(systemImage: "play.fill", title: "Play", detail: "Watch your video")
                SetupLegend(systemImage: "square.and.arrow.up", title: "Export", detail: "Save or share it")
            }
        case .video:
            VStack(spacing: 12) {
                HStack(spacing: 12) {
                    ForEach(FirstFilm.Idea.allCases) { option in
                        SetupChoice(title: Text(option.title), systemImage: option.systemImage,
                                    isSelected: idea == option.title) {
                            idea = option.title
                        }
                        .accessibilityIdentifier("setup.idea.\(option.rawValue)")
                    }
                }
                TextField("Type your own idea", text: $idea)
                    .textFieldStyle(.plain)
                    .font(.system(size: 15))
                    .padding(.horizontal, 14)
                    .frame(height: 40)
                    .background(Color.primary.opacity(0.04), in: .rect(cornerRadius: 12))
                    .overlay {
                        RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.25))
                    }
                    .accessibilityIdentifier("setup.idea.custom")
            }
        }
    }

    private func icon(for backend: AgentBackend) -> String {
        switch backend {
        case .claudeCode: "asterisk"
        case .codex: "chevron.left.forwardslash.chevron.right"
        default: "sparkles"
        }
    }

    private func detail(for backend: AgentBackend) -> LocalizedStringKey {
        if backend == .subscription { return auth.isAuthenticated ? "Ready" : "Needs sign-in" }
        return isReady(backend) ? "Installed" : "Not installed"
    }

    private var modelOptions: [SetupModel.Option] {
        if agent == .subscription { return SetupModel.options(flowcy: flowcyModels) }
        return SetupModel.options(for: catalog.options(for: agent), saved: models[agent] ?? "")
    }

    // MARK: - Footer

    private var footer: some View {
        ZStack {
            Button(action: primaryAction) {
                Group {
                    if isWorking {
                        ProgressView().controlSize(.small)
                    } else {
                        Text(primaryLabel)
                    }
                }
                .font(.system(size: 16, weight: .semibold))
                .frame(minWidth: 190, minHeight: 26)
            }
            .buttonStyle(.glassProminent)
            .controlSize(.extraLarge)
            .keyboardShortcut(.defaultAction)
            .disabled(isWorking || !canContinue)
            .accessibilityIdentifier("setup.primary")

            HStack {
                if let previous = setup.step.previous {
                    Button("Back") { go(to: previous) }
                        .accessibilityIdentifier("setup.back")
                }
                Spacer()
                if let skipLabel {
                    Button(skipLabel, action: skip)
                        .accessibilityIdentifier("setup.skip")
                }
            }
            .buttonStyle(.plain)
            .font(.system(size: 14))
            .foregroundStyle(.secondary)
            .disabled(isWorking)
        }
    }

    private var primaryLabel: LocalizedStringKey {
        switch setup.step {
        case .hello: "Start"
        case .account: auth.isAuthenticated ? "Next" : "Sign In"
        case .agent:
            if isReady(agent) { "Next" } else { agent == .subscription ? "Sign In" : "Install" }
        case .buttons: "Next"
        case .video: canMakeVideo ? "Make My Video" : "Pick an Agent"
        }
    }

    private var skipLabel: LocalizedStringKey? {
        switch setup.step {
        case .hello: "Skip Setup"
        case .account: auth.isAuthenticated ? nil : "Not Now"
        case .agent: isReady(agent) ? nil : "Not Now"
        case .buttons: nil
        case .video: "Not Now"
        }
    }

    private var canContinue: Bool {
        setup.step != .video || !canMakeVideo || !trimmedIdea.isEmpty
    }

    private var trimmedIdea: String { idea.trimmingCharacters(in: .whitespacesAndNewlines) }

    // MARK: - Actions

    private func primaryAction() {
        switch setup.step {
        case .hello, .buttons:
            goNext()
        case .account:
            auth.isAuthenticated ? goNext() : AppNavigation.shared.requestSignIn()
        case .agent:
            if isReady(agent) {
                Task { await useAgent() }
            } else if agent == .subscription {
                AppNavigation.shared.requestSignIn()
            } else {
                isInstallingAgent = true
            }
        case .video:
            canMakeVideo ? makeVideo() : go(to: .agent)
        }
    }

    private func skip() {
        switch setup.step {
        case .hello, .video: setup.finish()
        default: goNext()
        }
    }

    private func goNext() {
        if let next = setup.step.next { go(to: next) }
    }

    private func go(to step: SetupStep) {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) { setup.step = step }
    }

    private func isReady(_ backend: AgentBackend) -> Bool {
        availability.isConfigured(backend, config: nil)
    }

    /// The engine new threads will use. Apple Intelligence can chat but cannot
    /// call the tools that build a film, so it does not count.
    private var canMakeVideo: Bool {
        let backend = AgentSettings.shared.defaultBackend
        guard backend != .appleIntelligence else { return false }
        let config = backend == .openAICompatible ? try? AppConfig.loadFromKeychain() : nil
        return availability.isConfigured(backend, config: config)
    }

    private func loadAgents() async {
        await agentStore.load()
        availability.refresh()
        // Setup can be replayed, so start from the current choice.
        let current = AgentSettings.shared.defaultBackend
        if agents.contains(current) { agent = current }
        let config = try? AppConfig.loadFromKeychain()
        for backend in agents where models[backend] == nil {
            models[backend] = backend.model(config: config)
        }
    }

    private func loadFlowcyModels() async {
        guard auth.isAuthenticated else {
            flowcyModels = []
            return
        }
        isLoadingFlowcyModels = true
        defer { isLoadingFlowcyModels = false }
        // The menu offers Retry when this comes back empty.
        flowcyModels = (try? await BackendModelCatalog.shared.models(capability: .chat)) ?? []
        let saved = models[.subscription] ?? (try? AppConfig.loadFromKeychain())?.subscriptionChatModel ?? ""
        models[.subscription] = SetupModel.pick(from: flowcyModels, saved: saved) ?? saved
    }

    private func useAgent() async {
        isWorking = true
        defer { isWorking = false }
        do {
            if agent == .subscription, flowcyModels.isEmpty { await loadFlowcyModels() }
            if agent == .subscription, flowcyModels.isEmpty {
                throw BackendError.badRequest(String(localized: "Flowcy’s models couldn’t be loaded. Check your connection and try again."))
            }
            try SetupModel.save(models[agent] ?? "", for: agent)
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        let settings = AgentSettings.shared
        settings.defaultBackend = agent
        // New threads copy the last engine and model picked in a thread; clear
        // them so they start on these.
        settings.lastPickedBackendRaw = ""
        let picks = AgentThread(target: .none)
        picks.modelOverridesJSON = settings.lastPickedModelOverridesJSON
        picks.setModelOverride(nil, for: agent)
        settings.lastPickedModelOverridesJSON = picks.modelOverridesJSON
        goNext()
    }

    private func makeVideo() {
        do {
            let url = try FirstFilm.make(trimmedIdea)
            setup.finish()
            openWindow(id: EditorWindowID.value, value: url)
            openWindow(id: AgentWindowID.value)
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

enum SetupModel {
    struct Option: Identifiable, Equatable {
        /// Empty means the agent's own default.
        let id: String
        let name: String
    }

    static func options(flowcy models: [PickableModel]) -> [Option] {
        models.map {
            Option(id: $0.id, name: $0.isPreferred ? String(localized: "\($0.displayName) (recommended)") : $0.displayName)
        }
    }

    /// Command-line agents: their own default first, and a saved model the list
    /// no longer has keeps its row.
    static func options(for models: [AgentModelOption], saved: String) -> [Option] {
        var options = [Option(id: "", name: String(localized: "Default"))]
        if !saved.isEmpty, !models.contains(where: { $0.id == saved }) { options.append(Option(id: saved, name: saved)) }
        return options + models.map { Option(id: $0.id, name: $0.displayName) }
    }

    /// Flowcy refuses a turn that names no model, and nothing else picks one for
    /// a new account. Keeps a saved model the catalog still offers.
    nonisolated static func pick(from models: [PickableModel], saved: String) -> String? {
        if models.contains(where: { $0.id == saved }) { return saved }
        return (models.first(where: \.isPreferred) ?? models.first)?.id
    }

    /// Saves to the same place as Settings › AI Provider.
    @MainActor
    static func save(_ model: String, for backend: AgentBackend) throws {
        let saved = try AppConfig.loadFromKeychain()
        var config = saved
        switch backend {
        case .subscription: config.subscriptionChatModel = model
        case .claudeCode: config.claudeCodeModel = model
        case .codex: config.codexModel = model
        default: return
        }
        try config.saveChanges(since: saved)
    }
}

/// The picked agent's model. It starts on a sensible one, so it can be ignored.
struct SetupModelMenu: View {
    let options: [SetupModel.Option]
    let isLoading: Bool
    @Binding var selection: String
    let retry: () -> Void

    var body: some View {
        if !options.isEmpty {
            Picker("Model", selection: $selection) {
                ForEach(options) { Text(verbatim: $0.name).tag($0.id) }
            }
            .pickerStyle(.menu)
            .controlSize(.large)
            .font(.system(size: 14))
            .fixedSize()
            .accessibilityIdentifier("setup.model")
        } else if isLoading {
            ProgressView("Loading models…")
                .progressViewStyle(SetupInlineProgress())
        } else {
            HStack(spacing: 8) {
                Text("Couldn’t load models").foregroundStyle(.secondary)
                Button("Retry", action: retry)
            }
            .font(.system(size: 14))
        }
    }
}

private struct SetupInlineProgress: ProgressViewStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            configuration.label.font(.system(size: 14)).foregroundStyle(.secondary)
        }
    }
}

/// A big tile the user can pick.
private struct SetupChoice: View {
    let title: Text
    var detail: Text?
    let systemImage: String
    let isSelected: Bool
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: systemImage)
                    .font(.system(size: 22, weight: .medium))
                    .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
                    .frame(height: 26)
                    .accessibilityHidden(true)
                title
                    .font(.system(size: 14, weight: .semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                if let detail {
                    detail
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: detail == nil ? 72 : 96)
            .background(Color.primary.opacity(isHovered || isSelected ? 0.08 : 0.04), in: .rect(cornerRadius: 14))
            .overlay {
                RoundedRectangle(cornerRadius: 14)
                    .strokeBorder(isSelected ? Color.accentColor : Color.primary.opacity(0.08),
                                  lineWidth: isSelected ? 2.5 : 1)
            }
            .contentShape(.rect(cornerRadius: 14))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// Names one editor button. Not a control, so it has no tile behind it.
private struct SetupLegend: View {
    let systemImage: String
    let title: LocalizedStringKey
    let detail: LocalizedStringKey

    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: systemImage)
                .font(.system(size: 22, weight: .medium))
                .frame(height: 28)
                .accessibilityHidden(true)
            Text(title).font(.system(size: 14, weight: .semibold))
            Text(detail)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }
}
