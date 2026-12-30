#if os(macOS)
import RxAgentSDK
import SwiftUI

struct AgentManagementView: View {
    private let store = AgentManagementStore.shared
    @State private var showPreferences = false
    @State private var showImportError = false

    var body: some View {
        VStack(spacing: 0) {
            AgentClientSettingsView(manager: store.manager, refreshOnAppear: false, embedded: true)
            Divider()
            HStack {
                Button("Agent Preferences…", systemImage: "slider.horizontal.3") { showPreferences = true }
                Spacer()
                if let error = store.importError {
                    Button("Couldn’t load some agents", systemImage: "exclamationmark.triangle") {
                        showImportError = true
                    }
                    .alert("Couldn’t load some agents", isPresented: $showImportError) {
                        Button("Retry") { store.refreshDownloads() }
                        Button("Cancel", role: .cancel) {}
                    } message: { Text(error) }
                } else {
                    Text("Claude Code and Codex installations are shared with RxCode.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 14)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: AppNavigation.shared.pendingSettingsFocus, initial: true) {
            guard AppNavigation.shared.pendingSettingsFocus == .agentPreferences else { return }
            showPreferences = true
            AppNavigation.shared.pendingSettingsFocus = nil
        }
        .task {
            store.refreshDownloads()
            guard !AgentManagementStore.usesPreviewClients else { return }
            await store.manager.refresh()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            store.refreshDownloads()
        }
        .onChange(of: store.manager.revision) { AgentBackendAvailability.shared.refresh() }
        .sheet(isPresented: $showPreferences) {
            NavigationStack {
                AgentPreferencesView().navigationTitle("Agent Preferences")
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { showPreferences = false } } }
            }
            .frame(width: 540, height: 560)
        }
    }
}
#endif
