import AppKit
import SwiftUI
import Testing
@testable import film_workflow

@MainActor
struct LocalizationTests {
    @Test(arguments: [
        ("zh-CN", "zh-Hans", "新建项目"),
        ("zh-HK", "zh-Hant-HK", "新建專案"),
        ("zh-TW", "zh-Hant-TW", "新建專案"),
        ("ja-JP", "ja", "新規プロジェクト")
    ])
    func languageSelection(preference: String, catalog: String, title: String) throws {
        let selected = Bundle.preferredLocalizations(from: Bundle.main.localizations, forPreferences: [preference, "en"])
        #expect(selected.first == catalog)
        let url = try #require(Bundle.main.url(forResource: catalog, withExtension: "lproj"))
        let bundle = try #require(Bundle(url: url))
        #expect(bundle.localizedString(forKey: "New Project", value: nil, table: nil) == title)
        for key in ["NSCameraUsageDescription", "NSMicrophoneUsageDescription", "NSAudioCaptureUsageDescription"] {
            #expect(bundle.localizedString(forKey: key, value: nil, table: "InfoPlist") != key)
        }
    }

    @Test func welcomePicker() async throws {
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 790, height: 472),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let view = NSHostingView(rootView: WelcomeWindowView().background(Color(nsColor: .windowBackgroundColor)))
        window.contentView = view
        window.orderBack(nil)
        try await Task.sleep(for: .milliseconds(350))
        view.layoutSubtreeIfNeeded()
        #expect(view.fittingSize.width <= 790)
        #expect(view.fittingSize.height <= 472)
        guard let directory = ProcessInfo.processInfo.environment["FLOWCYCUT_LOCALIZATION_CAPTURE"] else { return }
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let data = try #require(bitmap.representation(using: .png, properties: [:]))
        try data.write(to: URL(fileURLWithPath: directory).appendingPathComponent("welcome.png"))
    }
}
