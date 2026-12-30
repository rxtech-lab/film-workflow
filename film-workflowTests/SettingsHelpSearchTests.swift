import Foundation
import Testing

@testable import film_workflow

@Suite("Settings in macOS Help search")
struct SettingsHelpSearchTests {
    private let search = SettingsHelpSearch()

    private func paths(_ query: String, limit: Int = 100) -> [[String]] {
        var paths: [[String]] = []
        search.searchForItems(withSearch: query, resultLimit: limit) { items in
            paths = items.map(search.localizedTitles(forItem:))
        }
        return paths
    }

    @Test("Each sidebar item is searchable by its localized name")
    func sections() {
        let root = String(localized: "Settings")
        for section in AppNavigation.SettingsSection.allCases {
            let title = String(localized: section.label.title)
            #expect(paths(title).contains([root, title]))
        }
    }

    @Test("Control keywords and words in a localized path match regardless of case or order")
    func controls() {
        let captions = String(localized: AppNavigation.SettingsSection.captions.label.title)
        let whisper = String(localized: AppNavigation.SettingsFocus.whisperModels.destination.title)
        #expect(paths("  WhIsPeR   \(captions) ") == [[String(localized: "Settings"), captions, whisper]])
        #expect(paths("key API").first?.last == String(localized: AppNavigation.SettingsFocus.openAI.destination.title))
        #expect(paths("Mapbox").first?.last == String(localized: AppNavigation.SettingsFocus.maps.destination.title))
        #expect(paths("not-a-real-setting").isEmpty)
    }

    @Test("AppKit's result limits and empty searches are respected")
    func limits() {
        let root = String(localized: "Settings")
        #expect(paths(root, limit: 2).count == 2)
        #expect(paths(root, limit: 0).isEmpty)
        #expect(paths("  \n").isEmpty)
        #expect(search.localizedTitles(forItem: "unknown").isEmpty)
    }
}
