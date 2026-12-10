import XCTest

@MainActor
final class FlowcySettingsUITests: XCTestCase {
    func testAIProviderShowsFlowcySubscriptionAndFourDefaultModels() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer {
            app.terminate()
            try? FileManager.default.removeItem(at: home)
        }
        app.launchEnvironment["CFFIXED_USER_HOME"] = home.path
        app.launchEnvironment["CLAUDE_CONFIG_DIR"] = home.appendingPathComponent("claude").path
        app.launchEnvironment["CODEX_HOME"] = home.appendingPathComponent("codex").path
        app.launchArguments = [
            "-uiTesting", "-NSQuitAlwaysKeepsWindows", "NO",
            "-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-AppleInterfaceStyle", "Light",
        ]
        app.launch()
        app.typeKey(",", modifierFlags: .command)
        let tab = app.toolbars.descendants(matching: .any).matching(identifier: "AI Provider").firstMatch
        XCTAssertTrue(tab.waitForExistence(timeout: 10))
        tab.click()

        let settings = app.windows.containing(.any, identifier: "Video model").firstMatch
        XCTAssertTrue(settings.waitForExistence(timeout: 10))
        for title in ["Chat model", "Image model", "Transcription model", "Video model", "Manage Flowcy subscription"] {
            XCTAssertTrue(settings.descendants(matching: .any).matching(identifier: title).firstMatch.exists, title)
        }
        let filmCredits = NSPredicate(format: "label CONTAINS[c] %@ OR value CONTAINS[c] %@", "RxFilm credit", "RxFilm credit")
        XCTAssertFalse(settings.descendants(matching: .any).matching(filmCredits).firstMatch.exists)

        let attachment = XCTAttachment(screenshot: settings.screenshot())
        attachment.name = "Flowcy AI Provider Settings"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
