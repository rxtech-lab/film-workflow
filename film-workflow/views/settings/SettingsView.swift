import SwiftUI

struct SettingsView: View {
    // Bound to the shared navigation so callers can deep-link a section.
    @State private var navigation = AppNavigation.shared

    var body: some View {
        TabView(selection: $navigation.settingsSection) {
            AIProviderSettingsView()
                .tabItem {
                    Label("AI Provider", systemImage: "sparkles")
                }
                .tag(AppNavigation.SettingsSection.aiProvider)

            LocalModelManagerView()
                .tabItem { Label("Models", systemImage: "shippingbox") }
                .tag(AppNavigation.SettingsSection.models)

            AgentSettingsView()
                .tabItem {
                    Label("Agent", systemImage: "bubble.left.and.bubble.right")
                }
                .tag(AppNavigation.SettingsSection.agent)

            CaptionSettingsView()
                .tabItem {
                    Label("Captions", systemImage: "captions.bubble")
                }
                .tag(AppNavigation.SettingsSection.captions)

            RemotionSettingsView()
                .tabItem { Label("Remotion", systemImage: "film") }
                .tag(AppNavigation.SettingsSection.remotion)

            ExternalEditorSettingsView()
                .tabItem { Label("External Editors", systemImage: "app.connected.to.app.below.fill") }
                .tag(AppNavigation.SettingsSection.externalEditors)

            MCPSettingsView()
                .tabItem {
                    Label("MCP Server", systemImage: "network")
                }
                .tag(AppNavigation.SettingsSection.mcp)

            AccountSettingsView()
                .tabItem {
                    Label("Account", systemImage: "person.crop.circle")
                }
                .tag(AppNavigation.SettingsSection.account)
        }
        #if os(macOS)
        // Taller than the other tabs need: the Whisper model list is long.
        .frame(width: 560, height: 660)
        #endif
    }
}
