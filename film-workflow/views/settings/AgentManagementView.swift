#if os(macOS)
import SwiftUI
import RxAgentSDK
import RxAgentManagement

struct AgentManagementView: View {
    var inSettings = false
    @Environment(\.dismiss) private var dismiss
    @State private var store = AgentManagementStore.shared
    @State private var availability = AgentBackendAvailability.shared
    @State private var showCatalog = false
    @State private var showPreferences = false
    @State private var editing: ManagedACPClient?
    @State private var updating: ManagedACPClient?
    @State private var removing: ManagedACPClient?
    @State private var account: ManagedACPClient?
    @State private var signOut = false
    @State private var operation: String?
    @State private var message: String?
    @State private var error: String?
    @State private var refreshID = UUID()
    @State private var registryVersions: [String: String] = [:]

    private var installedRuntimes: [CLIAccountProvider] {
        CLIAccountProvider.filmDisplayOrder.filter {
            availability.executablePath(for: $0.filmBackend) != nil
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Agent").font(.title3.weight(.semibold))
                    Text("Manage your installed agent runtimes and accounts.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Refresh", systemImage: "arrow.clockwise") { refresh() }
                    .labelStyle(.iconOnly)
                    .help("Refresh installed agents")
                Button("Install Client…") { showCatalog = true }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("agent.installClient")
            }

            ScrollView {
                LazyVStack(spacing: 8) {
                    ForEach(installedRuntimes) { provider in
                        if let binary = availability.executablePath(for: provider.filmBackend) {
                            ManagedCLIRuntimeRow(provider: provider, binary: binary, refreshID: refreshID)
                        }
                    }
                    ForEach(store.clients) { client in
                        installedACPRow(client)
                    }
                    if installedRuntimes.isEmpty && store.clients.isEmpty {
                        ContentUnavailableView("No Agents Installed", systemImage: "terminal",
                            description: Text("Choose Install Client to add Codex, Claude Code, or an ACP client."))
                    }
                }
            }
            HStack {
                Button("Agent Preferences…", systemImage: "slider.horizontal.3") { showPreferences = true }
                Spacer()
                if !inSettings { Button("Done") { dismiss() }.keyboardShortcut(.cancelAction) }
            }
        }
        .padding(24)
        .frame(width: inSettings ? nil : 620, height: inSettings ? nil : 560)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task {
            availability.refresh()
            await store.load()
            error = store.loadError
        }
        .task(id: store.clients.compactMap(\.registryID)) {
            await refreshRegistryVersions()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            availability.refresh()
            refreshID = UUID()
        }
        .onChange(of: availability.runtimeInstallRevision) { refreshID = UUID() }
        .sheet(isPresented: $showCatalog, onDismiss: refresh) { AgentInstallCatalogView() }
        .sheet(isPresented: $showPreferences) {
            NavigationStack {
                AgentPreferencesView().navigationTitle("Agent Preferences")
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { showPreferences = false } } }
            }.frame(width: 540, height: 560)
        }
        .sheet(item: $account) { ACPAccountSheet(client: $0, signOut: signOut) }
        .sheet(item: $editing) { ACPClientEditor(client: $0) }
        .sheet(item: $updating) { ACPRegistryInstallSheet(client: $0) }
        .confirmationDialog("Remove ACP client?", isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }
        ), presenting: removing) { client in
            Button("Remove", role: .destructive) {
                operation = "Removing \(client.name)…"
                Task {
                    defer { operation = nil }
                    do {
                        try await store.remove(client)
                        message = "\(client.name) removed."
                    } catch { self.error = error.localizedDescription }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { client in Text("Film Studio will remove \(client.name) and its managed files.") }
        .disabled(operation != nil)
        .overlay { if let operation { AgentOperationIndicator(title: operation) } }
        .overlay(alignment: .bottom) {
            if let message {
                HStack {
                    Text(message)
                    Button("Dismiss") { self.message = nil }
                }.padding(12).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8)).padding(.bottom, 64)
            }
        }
        .alert("Agent Management", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) { error = nil }
        } message: { Text(error ?? "") }
    }

    private func installedACPRow(_ client: ManagedACPClient) -> some View {
        let registryVersion = client.registryID.flatMap { registryVersions[$0] }
        let update = registryVersion.flatMap { $0 == client.version ? nil : $0 }
        return AgentCard(symbol: "puzzlepiece.extension", name: client.name, badge: "ACP",
            detail: client.enabled
                ? (store.selectedID == client.id ? String(localized: "Default ACP client") : String(localized: "Enabled"))
                : String(localized: "Disabled"),
            path: client.command, version: client.version, update: update) {
            Menu("Manage…") {
                Button("Sign In…") { signOut = false; account = client }
                Button("Sign Out…") { signOut = true; account = client }
                Divider()
                if client.registryID != nil {
                    if let update {
                        Button("Update to \(update)…") { updating = client }
                    } else {
                        Button("Check for Update…") { updating = client }
                    }
                }
                Button("Use as Default ACP Client") {
                    store.selectedID = client.id
                    message = "\(client.name) is the default ACP client."
                }.disabled(!client.enabled || client.id == store.selectedID)
                Button("Edit…") { editing = client }
                Divider()
                Button("Remove…", role: .destructive) { removing = client }
            }.fixedSize().controlSize(.small)
        }
    }

    private func refreshRegistryVersions() async {
        guard store.clients.contains(where: { $0.registryID != nil }) else { return }
        guard let entries = try? await store.service.registry(), !Task.isCancelled else { return }
        registryVersions = Dictionary(entries.filter(\.canInstall).map { ($0.id, $0.version) },
            uniquingKeysWith: { current, _ in current })
    }

    private func refresh() {
        availability.refresh()
        refreshID = UUID()
        Task {
            await store.load()
            error = store.loadError
            await refreshRegistryVersions()
        }
    }
}

extension CLIAccountProvider {
    static var filmDisplayOrder: [Self] { [.claude, .codex] }
    var filmDisplayName: String { self == .claude ? "Claude Code" : "Codex" }
    var filmBackend: AgentBackend { self == .claude ? .claudeCode : .codex }
}

struct AgentCard<Actions: View>: View {
    let symbol: String
    let name: String
    let badge: String
    let detail: String
    var path: String? = nil
    var version: String? = nil
    var update: String? = nil
    @ViewBuilder var actions: () -> Actions

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: symbol)
                .foregroundStyle(symbol == "checkmark.circle.fill" ? Color.green : Color.secondary)
                .frame(width: 20)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(name).font(.body.weight(.medium))
                    if !badge.isEmpty {
                        Text(LocalizedStringKey(badge)).font(.caption.weight(.medium))
                            .foregroundStyle(badge == "Installed" ? Color.green : Color.secondary)
                    }
                    if let version, !version.isEmpty {
                        Text(version).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                if !detail.isEmpty {
                    Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(3)
                }
                if let path {
                    Text(path).font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        .textSelection(.enabled).help(path)
                }
                if let update {
                    Text("Update available: \(update)").font(.caption.weight(.medium)).foregroundStyle(.green)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
            actions()
        }
        .padding(10)
        .background(.background, in: RoundedRectangle(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary) }
    }
}

struct AgentOperationIndicator: View {
    let title: String
    var body: some View {
        ProgressView(title).padding(20)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
    }
}

private struct ManagedCLIRuntimeRow: View {
    let provider: CLIAccountProvider
    let binary: String
    let refreshID: UUID
    @State private var version = ""
    @State private var status = "Checking account…"
    @State private var busy = false
    @State private var message: String?
    @State private var signOut = false
    @State private var installing = false
    @State private var latest: String?

    private var installedRelease: String? {
        guard let range = version.range(of: #"[0-9]+\.[0-9]+\.[0-9]+"#, options: .regularExpression) else { return nil }
        return String(version[range])
    }

    private var update: String? {
        guard let latest, let installedRelease,
              latest.compare(installedRelease, options: .numeric) == .orderedDescending else { return nil }
        return latest
    }

    private var accountDescription: String {
        switch status {
        case "Signed in": return String(localized: "Signed in")
        case "Signed out": return String(localized: "Signed out")
        case "Checking account…": return String(localized: "Checking account…")
        case "Account status unavailable": return String(localized: "Account status unavailable")
        default:
            if status.hasPrefix("Signed in as ") {
                return String(localized: "Signed in as \(String(status.dropFirst("Signed in as ".count)))")
            }
            return status
        }
    }

    var body: some View {
        AgentCard(symbol: "checkmark.circle.fill", name: provider.filmDisplayName,
            badge: "Installed", detail: accountDescription, path: binary, version: installedRelease ?? version, update: update) {
            Menu("Manage…") {
                Button(status.hasPrefix("Signed in") ? "Re-sign In…" : "Sign In…") {
                    Task {
                        do {
                            try provider.openSignIn(binary: binary, path: await ShellEnvironment.shared.resolvedPath())
                            message = "Complete sign-in in Terminal and your browser."
                        } catch { message = error.localizedDescription }
                    }
                }
                if status != "Signed out" { Button("Sign Out…") { signOut = true } }
                Divider()
                if let update {
                    Button("Update to \(update)…") { installing = true }
                } else {
                    Button("Update Runtime…") { installing = true }
                }
                Button("Refresh Status") { Task { await refresh() } }
            }.fixedSize().controlSize(.small)
        }
        .task(id: refreshID) { await refresh() }
        .task(id: installedRelease) {
            guard installedRelease != nil else { return }
            latest = try? await AgentManagementStore.shared.service.runtimeVersions(provider).first
        }
        .sheet(isPresented: $installing, onDismiss: { Task { await refresh() } }) {
            CLIRuntimeInstallSheet(provider: provider, initialVersion: update)
        }
        .disabled(busy)
        .overlay { if busy { AgentOperationIndicator(title: "Signing out…") } }
        .confirmationDialog("Sign out of \(provider.filmDisplayName)?", isPresented: $signOut, titleVisibility: .visible) {
            Button("Sign Out", role: .destructive) {
                busy = true
                Task {
                    defer { busy = false }
                    do {
                        _ = try await AgentCommand.run(binary, arguments: provider.logoutArguments, path: await ShellEnvironment.shared.resolvedPath())
                        await refresh()
                        message = accountDescription
                    } catch { message = error.localizedDescription }
                }
            }
        } message: { Text("This signs out other apps that use this CLI account.") }
        .alert(provider.filmDisplayName, isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("OK") { message = nil }
        } message: { Text(message ?? "") }
    }

    private func refresh() async {
        let path = await ShellEnvironment.shared.resolvedPath()
        let output = try? await AgentCommand.run(binary, arguments: ["--version"], path: path)
        let account = try? await provider.status(binary: binary, path: path)
        guard !Task.isCancelled else { return }
        version = output?.output.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        status = account ?? "Account status unavailable"
    }
}

struct ACPClientEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State var client: ManagedACPClient
    @State private var arguments = ""
    @State private var busy = false
    @State private var error: String?
    var body: some View {
        NavigationStack {
            Form {
                TextField("Name", text: $client.name)
                TextField("Executable path or command", text: $client.command)
                TextField("Arguments (one per line)", text: $arguments, axis: .vertical).lineLimit(3...6)
                Toggle("Enabled", isOn: $client.enabled)
            }.formStyle(.grouped).navigationTitle("ACP Client")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) { Button("Save") { save() }
                        .disabled(client.name.trimmingCharacters(in: .whitespaces).isEmpty || client.command.trimmingCharacters(in: .whitespaces).isEmpty || busy) }
                }
        }.frame(width: 500, height: 360)
            .onAppear { arguments = client.arguments.joined(separator: "\n") }
            .disabled(busy)
            .overlay { if busy { ProgressView("Saving client…").padding().background(.regularMaterial) } }
            .alert("Could Not Save", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) { Button("OK") { error = nil } } message: { Text(error ?? "") }
    }
    private func save() {
        busy = true
        Task {
            client.name = client.name.trimmingCharacters(in: .whitespacesAndNewlines)
            client.command = client.command.trimmingCharacters(in: .whitespacesAndNewlines)
            client.arguments = arguments.split(separator: "\n").map(String.init)
            let resolved = client.command.hasPrefix("/") ? client.command : await ShellEnvironment.shared.findBinary(named: client.command)
            guard let resolved, FileManager.default.isExecutableFile(atPath: resolved) else {
                error = "Executable not found. Install the tool or choose its absolute path."; busy = false; return
            }
            client.command = resolved
            do { try await AgentManagementStore.shared.save(client); dismiss() }
            catch { self.error = error.localizedDescription }
            busy = false
        }
    }
}

private struct ACPAccountSheet: View {
    let client: ManagedACPClient
    let signOut: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var session = ACPAccountSession()
    @State private var methods: [ACPAccountMethod] = []
    @State private var supportsLogout = false
    @State private var busy = false
    @State private var status = ""
    @State private var error: String?
    @State private var actionTask: Task<Void, Never>?
    @State private var confirmSignOut = false
    var body: some View {
        NavigationStack {
            Form {
                if signOut {
                    if supportsLogout {
                        Button("Sign Out", role: .destructive) { confirmSignOut = true }
                    } else if !busy {
                        Text("This client does not advertise ACP sign-out. Use its provider’s account settings or CLI to sign out.").foregroundStyle(.secondary)
                    }
                } else {
                    ForEach(methods) { method in
                        Button(method.name) { authenticate(method) }.disabled(method.type != "agent" && method.type != "terminal")
                        if let description = method.description { Text(description).font(.caption).foregroundStyle(.secondary) }
                    }
                    if methods.isEmpty && !busy { Text("This client does not advertise a sign-in method. Manage its credentials through the provider’s CLI.").foregroundStyle(.secondary) }
                    if methods.contains(where: { $0.type == "env_var" }) {
                        Text("Environment-key methods require configuration in the provider’s own CLI.").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }.formStyle(.grouped).disabled(busy).navigationTitle(client.name)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } } }
        }.frame(width: 520, height: 360)
            .task {
                busy = true
                do {
                    let info = try await session.initialize(client: client)
                    methods = info.methods; supportsLogout = info.logout
                } catch { self.error = error.localizedDescription }
                busy = false
            }
            .onDisappear { actionTask?.cancel(); Task { await session.close() } }
            .overlay { if busy { ProgressView("Connecting to client…").padding(24).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12)) } }
            .confirmationDialog("Sign out of this client?", isPresented: $confirmSignOut, titleVisibility: .visible) {
                Button("Sign Out", role: .destructive) {
                    busy = true
                    actionTask = Task {
                        do { try await session.signOut(); status = "Signed out." }
                        catch { self.error = error.localizedDescription }
                        busy = false
                    }
                }
            }
            .alert("ACP Account", isPresented: Binding(get: { error != nil || !status.isEmpty }, set: { if !$0 { error = nil; status = "" } })) {
                Button("OK") { error = nil; status = "" }
            } message: { Text(error ?? status) }
    }
    private func authenticate(_ method: ACPAccountMethod) {
        busy = true
        actionTask = Task {
            do {
                if method.type == "terminal" {
                    try AgentTerminalAction.open(command: method.terminalCommand ?? client.command,
                        arguments: method.terminalCommand == nil ? client.arguments + method.arguments : method.arguments,
                        environment: method.environment, path: await ShellEnvironment.shared.resolvedPath())
                    status = "Complete sign-in in Terminal and your browser."
                } else {
                    try await session.authenticate(method: method.id)
                    status = "The client accepted the sign-in request. Complete any provider steps, then refresh models to check access."
                }
            } catch { self.error = error.localizedDescription }
            busy = false
        }
    }
}
#endif
