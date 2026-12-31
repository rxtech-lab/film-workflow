import FoundationModels
import RxAgentSDK
import RxAuthSwiftUI
import SwiftUI

struct FilmAgentSheet: View {
    @Environment(\.dismiss) private var dismiss
    let film: FilmAgent
    @State private var draft = ""
    @State private var choosingModel = false
    private var agent: Agent { film.agent }

    var body: some View {
        NavigationStack {
            Group {
                if film.ready || !agent.thread.messages.isEmpty { chat } else { setup }
            }
            .navigationTitle("Assistant").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close", systemImage: "xmark") { dismiss() } }
                ToolbarItemGroup(placement: .primaryAction) {
                    Button("New Chat", systemImage: "square.and.pencil") { agent.newThread() }
                        .disabled(agent.thread.messages.isEmpty)
                    Button("Model", systemImage: "cpu") { choosingModel = true }
                        .accessibilityValue(film.modelName)
                        .disabled(agent.phase.isBusy)
                }
            }
            .sheet(isPresented: $choosingModel) { FilmModelSheet(film: film) }
        }
        .presentationDetents([.large, .medium])
        .task(id: film.account.signedIn) { await film.loadModels() }
        .sensoryFeedback(trigger: agent.phase.isBusy) { _, busy in
            if busy { return .impact(weight: .light) }
            return agent.lastError == nil ? .success : .error
        }
    }

    private var chat: some View {
        AgentChatView(agent: agent, draft: $draft)
            .agentToolbar(.hidden)
            .agentTheme(theme)
            .disabled(!film.ready)
            .overlay {
                if agent.thread.messages.isEmpty {
                    ContentUnavailableView {
                        Label("Edit with \(film.modelName)", systemImage: "sparkles")
                    } description: {
                        Text("Ask for cuts, captions or timing changes. You can undo every edit.")
                    } actions: {
                        ForEach([String(localized: "Describe my timeline"), String(localized: "Add an opening title"), String(localized: "Put all my clips in order")], id: \.self) { prompt in
                            Button(prompt) { draft = prompt }.buttonStyle(.bordered)
                        }
                    }
                    .padding(.bottom, 120)
                }
            }
    }

    @ViewBuilder private var setup: some View {
        if film.loading {
            ProgressView("Loading models…").frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ContentUnavailableView {
                Label("Choose a model", systemImage: "cpu")
            } description: {
                Text(film.engine == .apple ? AppleFilmClient.unavailableReason ?? "" : film.modelError ?? String(localized: "Sign in to use Flowcy models."))
            } actions: {
                Button("Choose Model") { choosingModel = true }.buttonStyle(.borderedProminent)
            }
        }
    }

    private var theme: AgentTheme {
        var theme = AgentTheme.compact
        theme.accent = .orange
        theme.composerLines = 1...6
        return theme
    }
}

struct FilmModelSheet: View {
    @Environment(\.dismiss) private var dismiss
    let film: FilmAgent
    @State private var signingIn = false
    @State private var signingOut = false
    @State private var status: String?
    private var account: FilmAccount { film.account }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    row(String(localized: "On device"), selected: film.engine == .apple) { film.useApple() }
                        .disabled(!SystemLanguageModel.default.isAvailable)
                } header: { Text("Apple Intelligence") } footer: {
                    Text(AppleFilmClient.unavailableReason ?? String(localized: "Private and works offline. Best for short, simple edits."))
                }
                Section {
                    if !account.signedIn {
                        Button("Sign In", systemImage: "person.crop.circle") { signingIn = true }
                    } else if film.loading && film.models.isEmpty {
                        ProgressView("Loading models…")
                    } else if let error = film.modelError {
                        Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
                        Button("Try Again", systemImage: "arrow.clockwise") { Task { await film.loadModels(refresh: true) } }
                    } else {
                        ForEach(film.models) { model in
                            row(model.displayName, selected: film.engine == .flowcy && film.modelID == model.id) {
                                film.useFlowcy(model.id)
                            }
                        }
                    }
                } header: { Text("Flowcy") } footer: {
                    Text("Sends your messages and timeline details to Flowcy and uses your plan.")
                }
                if account.signedIn {
                    Section("Account") {
                        if let name = account.user?.email ?? account.user?.name { Text(name) }
                        Button("Sign Out", role: .destructive) { signingOut = true }
                    }
                }
            }
            .navigationTitle("Model").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
            .busy(status)
            .confirmationDialog("Sign out of Flowcy?", isPresented: $signingOut, titleVisibility: .visible) {
                Button("Sign Out", role: .destructive) { perform(String(localized: "Signing out…")) { await film.signOut() } }
            }
            .sheet(isPresented: $signingIn) {
                FilmSignInSheet(account: account) { perform(String(localized: "Loading models…")) { await film.didSignIn() } }
            }
        }
        .task { await account.loadUser() }
        .sensoryFeedback(.selection, trigger: [film.engine.rawValue, film.modelID])
    }

    private func row(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(title).foregroundStyle(.primary)
                Spacer()
                if selected { Image(systemName: "checkmark").foregroundStyle(.tint) }
            }.contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func perform(_ label: String, work: @escaping () async -> Void) {
        status = label
        Task {
            await work()
            status = nil
        }
    }
}

private struct FilmSignInSheet: View {
    @Environment(\.dismiss) private var dismiss
    let account: FilmAccount
    let done: () -> Void

    var body: some View {
        NavigationStack {
            RxSignInView(
                manager: account.manager,
                appearance: RxSignInAppearance(icon: .systemImage("movieclapper.fill"), title: "Sign in to RxLab",
                                               subtitle: "Use Flowcy models to edit your film.",
                                               accentColor: .orange, secondaryColor: .indigo),
                style: .web,
                onAuthSuccess: {
                    dismiss()
                    done()
                }
            )
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel", role: .cancel) { dismiss() } } }
        }
    }
}
