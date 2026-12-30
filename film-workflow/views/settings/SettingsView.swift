import AppKit
import SwiftUI

struct SettingsView: View {
    @State private var navigation = AppNavigation.shared

    var body: some View {
        NavigationSplitView {
            List(selection: Binding($navigation.settingsSection)) {
                ForEach(AppNavigation.SettingsSection.allCases) { section in
                    let selected = navigation.settingsSection == section
                    Label {
                        Text(section.label.title)
                            .fontWeight(selected ? .semibold : .regular)
                    } icon: {
                        Image(systemName: section.label.icon)
                    }
                    .listItemTint(.monochrome)
                    .frame(minHeight: 26)
                    .accessibilityIdentifier("settings.sidebar.\(section.rawValue)")
                    .tag(section)
                }
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 180, ideal: 220, max: 260)
        } detail: {
            detail
                .frame(minWidth: 660, maxWidth: .infinity, maxHeight: .infinity)
                .navigationTitle("Settings")
        }
        .frame(minWidth: 840, idealWidth: 960, minHeight: 620, idealHeight: 680)
        .background(SettingsWindowToolbar())
    }

    @ViewBuilder private var detail: some View {
        switch navigation.settingsSection {
        case .aiProvider: AIProviderSettingsView()
        case .models: LocalModelManagerView().settingsScrollTargets(in: .models)
        case .agent: AgentSettingsView()
        case .captions: CaptionSettingsView()
        case .remotion: RemotionSettingsView().settingsScrollTargets(in: .remotion)
        case .externalEditors: ExternalEditorSettingsView()
        case .mcp: MCPSettingsView().settingsScrollTargets(in: .mcp)
        case .account: AccountSettingsView()
        }
    }
}

extension View {
    /// A request can arrive before the form is mounted or while it's already visible.
    func settingsScrollTargets(
        in section: AppNavigation.SettingsSection,
        prepare: @escaping (AppNavigation.SettingsFocus) async -> Void = { _ in }
    ) -> some View {
        let navigation = AppNavigation.shared
        return ScrollViewReader { proxy in
            self.task(id: navigation.pendingSettingsFocus) {
                guard let focus = navigation.pendingSettingsFocus, focus.destination.section == section else { return }
                await prepare(focus)
                // Let the grouped form finish laying out its rows before scrolling.
                await Task.yield()
                guard !Task.isCancelled, navigation.pendingSettingsFocus == focus else { return }
                withAnimation { proxy.scrollTo(focus, anchor: .top) }
                navigation.pendingSettingsFocus = nil
            }
        }
    }
}

/// The default preferences toolbar centers the title over both columns.
private struct SettingsWindowToolbar: NSViewRepresentable {
    final class Anchor: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            window?.toolbarStyle = .unified
        }
    }

    func makeNSView(context: Context) -> Anchor { Anchor() }
    func updateNSView(_ view: Anchor, context: Context) {}
}
