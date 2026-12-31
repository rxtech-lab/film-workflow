import XCTest

final class SetupUITests: XCTestCase {
    @MainActor
    private func launch(suite: String = UUID().uuidString, appearance: String = "Light") -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["FLOWCYCUT_SETUP_TEST_SUITE"] = "SetupUITests.\(suite)"
        app.launchArguments = [
            // macOS reads arguments in pairs. An odd one out is opened as a
            // file, and then no window appears.
            "-uiTesting", "-skipStartupAuth", "-showSetupForTesting", "YES",
            "-AppleLanguages", "(en)", "-AppleLocale", "en_US",
            "-AppleInterfaceStyle", appearance, "-NSQuitAlwaysKeepsWindows", "NO",
        ]
        app.launch()
        return app
    }

    @MainActor
    private func expect(_ title: String, in app: XCUIApplication) {
        let predicate = NSPredicate(format: "identifier == 'setup.title' AND (label == %@ OR value == %@)", title, title)
        XCTAssertTrue(app.staticTexts.matching(predicate).firstMatch.waitForExistence(timeout: 10), title)
        let shot = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        shot.name = title
        shot.lifetime = .keepAlways
        add(shot)
    }

    /// Nobody is signed in here, so every step has to be passable without an account.
    @MainActor
    func testWalkThroughWithoutAnAccount() {
        continueAfterFailure = false
        let suite = UUID().uuidString
        let app = launch(suite: suite)
        let primary = app.buttons["setup.primary"], skip = app.buttons["setup.skip"], back = app.buttons["setup.back"]

        expect("Let’s make a video", in: app)
        XCTAssertFalse(back.exists)
        primary.click()
        expect("Sign in", in: app)
        skip.click()
        expect("Pick your agent", in: app)
        back.click()
        expect("Sign in", in: app)
        skip.click()
        app.buttons["setup.agent.subscription"].click()
        XCTAssertEqual(primary.label, "Sign In")
        skip.click()
        expect("Three buttons to know", in: app)
        primary.click()
        expect("What’s your first video?", in: app)
        app.buttons["setup.idea.moon"].click()
        XCTAssertEqual(app.textFields["setup.idea.custom"].value as? String, "A trip to the moon")
        skip.click()

        // Setup gives way to the project picker, and does not return.
        XCTAssertTrue(app.buttons["new-film.video"].waitForExistence(timeout: 10))
        app.terminate()
        let relaunched = launch(suite: suite, appearance: "Dark")
        XCTAssertTrue(relaunched.buttons["new-film.video"].waitForExistence(timeout: 10))
        XCTAssertFalse(relaunched.buttons["setup.primary"].exists)

        relaunched.menuBars.menuBarItems["File"].click()
        relaunched.menuItems["Set Up FlowcyCut…"].click()
        expect("Let’s make a video", in: relaunched)
        relaunched.buttons["setup.skip"].click()
        XCTAssertTrue(relaunched.buttons["new-film.video"].waitForExistence(timeout: 10))
    }

    /// Uses stand-in agents and a throwaway folder: nothing is sent or left behind.
    @MainActor
    func testMakesTheFirstVideo() throws {
        continueAfterFailure = false
        let films = FileManager.default.temporaryDirectory.appendingPathComponent("SetupUITests-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: films) }
        let app = XCUIApplication()
        app.launchEnvironment["FLOWCYCUT_SETUP_TEST_SUITE"] = "SetupUITests.\(UUID().uuidString)"
        app.launchEnvironment["FLOWCYCUT_SETUP_FILMS"] = films.path
        app.launchArguments = [
            "-uiTesting", "-agentPresetUITest", "-skipStartupAuth", "YES", "-showSetupForTesting", "YES",
            "-agent.defaultBackend", "claudeCode", "-agent.lastPickedBackend", "none",
            "-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-NSQuitAlwaysKeepsWindows", "NO",
        ]
        app.launch()
        let primary = app.buttons["setup.primary"]
        expect("Let’s make a video", in: app)
        primary.click()
        expect("Sign in", in: app)
        app.buttons["setup.skip"].click()
        expect("Pick your agent", in: app)
        app.buttons["setup.agent.claudeCode"].click()
        try XCTSkipUnless(primary.label == "Next", "Claude Code is not installed on this Mac")
        primary.click()
        expect("Three buttons to know", in: app)
        primary.click()
        expect("What’s your first video?", in: app)
        XCTAssertFalse(primary.isEnabled)
        app.buttons["setup.idea.moon"].click()
        primary.click()
        XCTAssertTrue(app.windows["Agent"].waitForExistence(timeout: 20))
        XCTAssertTrue(FileManager.default.fileExists(atPath: films.appendingPathComponent("A trip to the moon.flowcycut").path))
    }
}
