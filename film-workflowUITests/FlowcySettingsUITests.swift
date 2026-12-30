import XCTest

@MainActor
final class FlowcySettingsUITests: XCTestCase {
    private func launchApp() throws -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        addTeardownBlock { @MainActor in
            app.terminate()
            try? FileManager.default.removeItem(at: home)
        }
        app.launchEnvironment["CFFIXED_USER_HOME"] = home.path
        app.launchEnvironment["CLAUDE_CONFIG_DIR"] = home.appendingPathComponent("claude").path
        app.launchEnvironment["CODEX_HOME"] = home.appendingPathComponent("codex").path
        app.launchArguments = [
            "-uiTesting", "-NSQuitAlwaysKeepsWindows", "NO",
            "-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-NSRequiresAquaSystemAppearance", "YES",
        ]
        app.launch()
        return app
    }

    func testAIProviderShowsFlowcySubscriptionAndDefaultModels() throws {
        let app = try launchApp()
        app.typeKey(",", modifierFlags: .command)
        let row = app.descendants(matching: .any).matching(identifier: "settings.sidebar.aiProvider").firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.click()

        let settings = app.windows.containing(.any, identifier: "Video model").firstMatch
        XCTAssertTrue(settings.waitForExistence(timeout: 10))
        for title in ["Chat model", "Image model", "Music model", "Transcription model", "Video model", "Manage Flowcy subscription"] {
            XCTAssertTrue(settings.descendants(matching: .any).matching(identifier: title).firstMatch.exists, title)
        }
        let filmCredits = NSPredicate(format: "label CONTAINS[c] %@ OR value CONTAINS[c] %@", "RxFilm credit", "RxFilm credit")
        XCTAssertFalse(settings.descendants(matching: .any).matching(filmCredits).firstMatch.exists)

        let attachment = XCTAttachment(screenshot: settings.screenshot())
        attachment.name = "Flowcy AI Provider Settings"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testHelpSearchOpensSettingsAndNavigatesToAnotherPane() throws {
        let app = try launchApp()
        func search(_ query: String) {
            app.activate()
            app.typeKey("/", modifierFlags: [.command, .shift])
            app.typeKey("a", modifierFlags: .command)
            app.typeText(query)
            let menu = app.menuBarItems["Help"].menus.firstMatch
            if menu.waitForExistence(timeout: 2), !menu.frame.isEmpty {
                let attachment = XCTAttachment(screenshot: menu.screenshot())
                attachment.name = "Help search for \(query)"
                attachment.lifetime = .keepAlways
                add(attachment)
            }
            app.typeKey(.downArrow, modifierFlags: [])
            app.typeKey(.return, modifierFlags: [])
        }

        search("Mapbox")
        let maps = app.descendants(matching: .any).matching(identifier: "settings.remotion.mapboxToken").firstMatch
        XCTAssertTrue(maps.waitForExistence(timeout: 8))
        let settings = app.windows.containing(.any, identifier: "settings.sidebar.remotion").firstMatch
        XCTAssertTrue(settings.exists)
        let size = settings.frame.size

        search("Shared Storage")
        let finder = settings.buttons["Show in Finder"].firstMatch
        XCTAssertTrue(finder.wait(for: \.isHittable, toEqual: true, timeout: 8))
        XCTAssertEqual(settings.frame.size, size)
    }
}
