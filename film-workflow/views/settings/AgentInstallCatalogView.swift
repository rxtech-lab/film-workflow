#if os(macOS)
import SwiftUI
import RxAgentManagement
import RxAgentSDK

/// Shared by the Agent settings tab and the engine dropdown in chat.
struct AgentInstallCatalogView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var store = AgentManagementStore.shared
    @State private var availability = AgentBackendAvailability.shared
    @State private var entries: [AgentRegistryEntry] = []
    @State private var query = ""
    @State private var loading = false
    @State private var registryError: String?
    @State private var selectedRuntime: CLIAccountProvider?
    @State private var selectedEntry: AgentRegistryEntry?
    @State private var addCustom = false

    private var search: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var runtimes: [CLIAccountProvider] {
        CLIAccountProvider.filmDisplayOrder.filter { search.isEmpty || $0.filmDisplayName.localizedCaseInsensitiveContains(search) }
    }
    private var filteredEntries: [AgentRegistryEntry] {
        entries.filter { entry in
            search.isEmpty || [entry.name, entry.id, entry.description].contains { $0.localizedCaseInsensitiveContains(search) }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Install Client").font(.title3.weight(.semibold))
                    Text("Choose Claude Code, Codex, or an ACP registry client.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Registry").font(.headline)
                    Spacer()
                    Button("Reload Registry", systemImage: "arrow.clockwise") { Task { await load() } }
                        .labelStyle(.iconOnly).disabled(loading).help("Reload registry")
                }
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Search agents", text: $query).textFieldStyle(.plain)
                        .accessibilityIdentifier("agent.catalog.search")
                    if !query.isEmpty {
                        Button("Clear", systemImage: "xmark.circle.fill") { query = "" }
                            .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
                    }
                }
                .padding(8).background(.background, in: RoundedRectangle(cornerRadius: 6))
                .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(.quaternary) }
                Text(search.isEmpty
                    ? "\(runtimes.count + filteredEntries.count) agents available"
                    : "\(runtimes.count + filteredEntries.count) of \(CLIAccountProvider.filmDisplayOrder.count + entries.count) agents")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(runtimes) { runtime in
                        let binary = availability.executablePath(for: runtime.filmBackend)
                        AgentCard(symbol: binary == nil ? "terminal" : "checkmark.circle.fill",
                            name: runtime.filmDisplayName, badge: binary == nil ? "" : "Installed",
                            detail: binary == nil ? String(localized: "Command-line runtime") : "", path: binary) {
                            Button(binary == nil ? "Install…" : "Install Version…") { selectedRuntime = runtime }
                                .controlSize(.small)
                        }
                    }
                    ForEach(filteredEntries) { entry in
                        let client = store.clients.first { $0.registryID == entry.id }
                        AgentCard(symbol: "puzzlepiece.extension", name: entry.name, badge: "ACP",
                            detail: entry.description, version: entry.version) {
                            if client?.version == entry.version {
                                Text("Installed").font(.caption).foregroundStyle(.green)
                            } else {
                                Button(client == nil ? "Add…" : "Update…") { selectedEntry = entry }
                                    .controlSize(.small)
                            }
                        }
                    }
                    if loading {
                        HStack { ProgressView().controlSize(.small); Text("Loading registry…") }
                            .font(.caption).foregroundStyle(.secondary).padding(.vertical, 8)
                    } else if let registryError {
                        VStack(alignment: .leading, spacing: 6) {
                            Label("Registry Unavailable", systemImage: "network.slash").font(.headline)
                            Text(registryError).font(.caption).foregroundStyle(.secondary)
                            Button("Retry") { Task { await load() } }
                        }.padding(.vertical, 8)
                    } else if runtimes.isEmpty && filteredEntries.isEmpty {
                        ContentUnavailableView.search(text: search)
                    }
                }
            }
            HStack {
                Button("Add Custom Client…", systemImage: "plus") { addCustom = true }
                Spacer()
            }
        }
        .padding(24).frame(width: 620, height: 560)
        .task {
            await store.load()
            await load()
        }
        .sheet(item: $selectedRuntime) { CLIRuntimeInstallSheet(provider: $0) }
        .sheet(item: $selectedEntry) { ACPRegistryInstallSheet(entry: $0) }
        .sheet(isPresented: $addCustom) { ACPClientEditor(client: ManagedACPClient(name: "", command: "")) }
    }

    private func load() async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        do {
            entries = try await store.service.registry().filter(\.canInstall)
            registryError = nil
        } catch { registryError = error.localizedDescription }
    }
}

struct ACPRegistryInstallSheet: View {
    @Environment(\.dismiss) private var dismiss
    let client: ManagedACPClient?
    @State private var entry: AgentRegistryEntry?
    @State private var loading = false
    @State private var busy = false
    @State private var finished = false
    @State private var errorMessage: String?

    init(entry: AgentRegistryEntry) {
        client = AgentManagementStore.shared.clients.first { $0.registryID == entry.id }
        _entry = State(initialValue: entry)
    }

    init(client: ManagedACPClient) {
        self.client = client
    }

    private var name: String { entry?.name ?? client?.name ?? "ACP Client" }
    private var action: LocalizedStringKey {
        guard let client else { return "Install" }
        return client.version == entry?.version ? "Reinstall" : "Update"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Group {
                if client == nil { Text("Install \(name)") }
                else { Text("Update \(name)") }
            }.font(.title3.weight(.semibold))
            if let entry {
                Text(entry.description).foregroundStyle(.secondary)
                if let version = client?.version { LabeledContent("Installed version", value: version) }
                LabeledContent("Registry version", value: entry.version)
                Text("Film Studio installs and runs this third-party ACP client on your Mac.")
                    .font(.caption).foregroundStyle(.secondary)
            } else if loading {
                ProgressView("Checking registry…")
            } else {
                Button("Reload Registry") { Task { await resolve() } }
            }
            Spacer()
            HStack {
                Spacer()
                if finished {
                    Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
                } else {
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                    Button(action) { install() }.keyboardShortcut(.defaultAction).disabled(entry == nil)
                }
            }
        }
        .padding(24).frame(width: 480, height: 330)
        .task { if entry == nil { await resolve() } }
        .disabled(busy).interactiveDismissDisabled(busy)
        .overlay {
            if busy { AgentOperationIndicator(title: "Installing \(name)…") }
            else if finished {
                Label("Installed \(name) \(entry?.version ?? "").", systemImage: "checkmark.circle.fill")
                    .padding(12).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
                    .frame(maxHeight: .infinity, alignment: .bottom).padding(.bottom, 64)
            }
        }
        .alert("ACP Installation", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("OK") { errorMessage = nil }
        } message: { Text(errorMessage ?? "") }
    }

    private func resolve() async {
        guard let id = client?.registryID else { return }
        loading = true
        defer { loading = false }
        do {
            entry = try await AgentManagementStore.shared.service.registry().first { $0.id == id && $0.canInstall }
            if entry == nil { errorMessage = "The registry has no compatible release for this client." }
        } catch { errorMessage = error.localizedDescription }
    }

    private func install() {
        guard let entry else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                try await AgentManagementStore.shared.install(entry)
                finished = true
            } catch { errorMessage = error.localizedDescription }
        }
    }
}

struct CLIRuntimeInstallSheet: View {
    let provider: CLIAccountProvider
    @Environment(\.dismiss) private var dismiss
    @State private var versions: [String] = []
    @State private var version = "latest"
    @State private var loading = false
    @State private var versionError: String?
    @State private var busy = false
    @State private var progress: RuntimeInstallProgress?
    @State private var downloadStarted: Date?
    @State private var finished = false
    @State private var errorMessage: String?

    init(provider: CLIAccountProvider, initialVersion: String? = nil) {
        self.provider = provider
        _version = State(initialValue: initialVersion ?? "latest")
        _versions = State(initialValue: initialVersion.map { [$0] } ?? [])
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Install \(provider.filmDisplayName)").font(.title3.weight(.semibold))
            Text("Choose a release to install in Film Studio’s Application Support folder.").foregroundStyle(.secondary)
            HStack {
                Picker("Version", selection: $version) {
                    Text("Latest release").tag("latest")
                    ForEach(versions, id: \.self) { Text($0).tag($0) }
                }
                if loading { ProgressView().controlSize(.small) }
            }.disabled(busy || finished)
            if let versionError {
                HStack {
                    Text(versionError).font(.caption).foregroundStyle(.secondary)
                    Button("Retry") { Task { await loadVersions() } }
                }
            }
            Spacer()
            HStack {
                Spacer()
                if finished {
                    Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
                } else {
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                    Button("Install") { install() }.keyboardShortcut(.defaultAction)
                }
            }.disabled(busy)
        }
        .padding(24).frame(width: 480, height: 330)
        .task { await loadVersions() }
        .interactiveDismissDisabled(busy)
        .overlay(alignment: .bottom) {
            if busy || finished {
                VStack(alignment: .leading, spacing: 6) {
                    if finished {
                        Label("\(provider.filmDisplayName) installed.", systemImage: "checkmark.circle.fill")
                    } else {
                        if let fraction = progress?.fraction { ProgressView(value: fraction) }
                        else { ProgressView().progressViewStyle(.linear) }
                        Text(progressLabel).font(.caption)
                    }
                }
                .padding(12).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
                .padding(.horizontal, 24).padding(.bottom, 64)
            }
        }
        .alert("Runtime Installation", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("OK") { errorMessage = nil }
        } message: { Text(errorMessage ?? "") }
    }

    private var progressLabel: String {
        guard let progress else { return String(localized: "Preparing installation…") }
        switch progress.phase {
        case .resolving: return String(localized: "Resolving release…")
        case .finalizing: return String(localized: "Verifying installation…")
        case .downloading:
            guard progress.downloadedBytes > 0 else { return String(localized: "Downloading…") }
            let downloaded = ByteCountFormatter.string(fromByteCount: progress.downloadedBytes, countStyle: .file)
            var label = "Downloaded \(downloaded)"
            if let total = progress.expectedBytes, let fraction = progress.fraction {
                let expected = ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
                label = "\(Int(fraction * 100))% · \(downloaded) of \(expected)"
            }
            if let downloadStarted {
                let seconds = Date().timeIntervalSince(downloadStarted)
                if seconds >= 1 {
                    let speed = Int64(Double(progress.downloadedBytes) / seconds)
                    label += " · " + ByteCountFormatter.string(fromByteCount: speed, countStyle: .file) + "/s"
                }
            }
            return label
        }
    }

    private func loadVersions() async {
        loading = true
        versionError = nil
        defer { loading = false }
        do { versions = try await AgentManagementStore.shared.service.runtimeVersions(provider) }
        catch { versionError = "Release list unavailable. You can still install the latest release." }
    }

    private func install() {
        busy = true
        progress = nil
        downloadStarted = nil
        Task {
            defer { busy = false }
            do {
                _ = try await AgentManagementStore.shared.service.installRuntime(provider,
                    path: await ShellEnvironment.shared.resolvedPath(), version: version) { update in
                        Task { @MainActor in
                            guard busy else { return }
                            if update.phase == .downloading {
                                guard progress?.phase != .finalizing,
                                      update.downloadedBytes >= (progress?.downloadedBytes ?? 0) else { return }
                                if downloadStarted == nil { downloadStarted = Date() }
                            }
                            progress = update
                        }
                    }
                AgentBackendAvailability.shared.runtimeDidInstall()
                finished = true
            } catch { errorMessage = error.localizedDescription }
        }
    }
}
#endif
