import AppKit

nonisolated extension AppNavigation.SettingsSection {
    var label: (title: LocalizedStringResource, icon: String) {
        switch self {
        case .aiProvider: ("AI Provider", "sparkles")
        case .models: ("Models", "shippingbox")
        case .agent: ("Agent", "person.crop.rectangle.stack")
        case .captions: ("Captions", "captions.bubble")
        case .remotion: ("Remotion", "film")
        case .externalEditors: ("External Editors", "app.connected.to.app.below.fill")
        case .mcp: ("MCP Server", "network")
        case .account: ("Account", "person.crop.circle")
        }
    }

    var keywords: String {
        switch self {
        case .account: "RxLab Flowcy usage billing sign in out"
        case .externalEditors: "Blender installation download test connection"
        case .agent: "clients install catalog ACP Claude Code Codex accounts"
        default: ""
        }
    }
}

nonisolated extension AppNavigation.SettingsFocus {
    var destination: (section: AppNavigation.SettingsSection, title: LocalizedStringResource, keywords: String) {
        switch self {
        case .subscription: (.aiProvider, "Flowcy subscription", "manage billing")
        case .subscriptionModels: (.aiProvider, "Default models", "Flowcy chat image music transcription video catalog")
        case .openAI: (.aiProvider, "OpenAI-compatible endpoint (optional)", "API key chat model Azure OpenRouter Ollama LM Studio")
        case .commandLineAgents: (.aiProvider, "Command-line agents", "CLI Claude Code Codex model reasoning effort")
        case .cloudModels: (.models, "Cloud Models", "Flowcy defaults")
        case .localModels: (.models, "Local Models", "Hugging Face import add model")
        case .videoGeneration: (.models, "Video Generation", "local video download")
        case .sharedStorage: (.models, "Shared Storage", "Finder folder RxLab")
        case .agentPreferences: (.agent, "Agent Preferences", "default engine permissions caption edits limits tool rounds")
        case .providers: (.captions, "Providers", "default narrative timing fallback")
        case .language: (.captions, "Defaults for new projects", "language hint maximum speakers")
        case .whisperModels: (.captions, "On-device Whisper models", "Whisper local offline download memory unload")
        case .transcription: (.captions, "Transcription model", "speech hosted")
        case .narrative: (.captions, "Narrative alignment", "confidence")
        case .captionLength: (.captions, "Caption length", "splitting split characters")
        case .captionAI: (.captions, "Caption AI", "engine review changes terms spelling")
        case .translation: (.captions, "Translation", "translate engine project glossary")
        case .rendering: (.remotion, "Rendering", "concurrency frames at a time")
        case .maps: (.remotion, "Maps", "Mapbox access token OpenStreetMap Apple Maps")
        case .sessions: (.mcp, "Session projects", "manage enable")
        case .network: (.mcp, "Network", "bind localhost interfaces base port")
        case .status: (.mcp, "Status", "URL connection")
        case .bearerToken: (.mcp, "Bearer token", "require authentication regenerate")
        }
    }
}

/// AppKit can ask for matches off the main thread. Only selecting a result touches app state.
nonisolated final class SettingsHelpSearch: NSObject, NSUserInterfaceItemSearching {
    private struct Entry: Sendable {
        let section: AppNavigation.SettingsSection
        let focus: AppNavigation.SettingsFocus?
        let titles: [String]
        let searchText: String

        init(section: AppNavigation.SettingsSection, focus: AppNavigation.SettingsFocus? = nil) {
            self.section = section
            self.focus = focus
            var path = [String(localized: "Settings"), String(localized: section.label.title)]
            if let focus { path.append(String(localized: focus.destination.title)) }
            titles = path
            searchText = path.joined(separator: " ") + " " + (focus?.destination.keywords ?? section.keywords)
        }
    }

    private static let entries = AppNavigation.SettingsSection.allCases.map { Entry(section: $0) }
        + AppNavigation.SettingsFocus.allCases.map { Entry(section: $0.destination.section, focus: $0) }

    func searchForItems(
        withSearch search: String, resultLimit: Int, matchedItemHandler: ([Any]) -> Void
    ) {
        let words = search.split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty, resultLimit > 0 else {
            matchedItemHandler([])
            return
        }

        let matches = Self.entries.lazy.filter { entry in
            words.allSatisfy { word in
                entry.searchText.range(of: word, options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]) != nil
            }
        }
        matchedItemHandler(Array(matches.prefix(resultLimit)))
    }

    func localizedTitles(forItem item: Any) -> [String] {
        (item as? Entry)?.titles ?? []
    }

    func performAction(forItem item: Any) {
        guard let entry = item as? Entry else { return }
        Task { @MainActor in
            AppNavigation.shared.openSettingsFromHelp(entry.section, focus: entry.focus)
        }
    }
}
