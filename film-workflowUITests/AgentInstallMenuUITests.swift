import XCTest

@MainActor
final class AgentInstallMenuUITests: XCTestCase {
    func testSDKSettingsAccountsAndComposerPicker() throws {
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
        app.launchArguments = [
            "-uiTesting", "-agentPresetUITest", "-skipStartupAuth", "-NSQuitAlwaysKeepsWindows", "NO",
            "-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-AppleInterfaceStyle", "Light",
        ]
        app.launch()
        app.typeKey(",", modifierFlags: .command)
        let agentRow = app.descendants(matching: .any).matching(identifier: "settings.sidebar.agent").firstMatch
        XCTAssertTrue(agentRow.waitForExistence(timeout: 10))
        app.activate()
        agentRow.click()
        let manage = app.descendants(matching: .any).matching(identifier: "manage-client-codex").firstMatch
        if !manage.waitForExistence(timeout: 3) {
            // A restored window can take focus while Settings is opening.
            app.activate()
            app.typeKey(",", modifierFlags: .command)
            agentRow.click()
        }
        XCTAssertTrue(manage.waitForExistence(timeout: 10), app.debugDescription)
        capture(app.windows.containing(.staticText, identifier: "Agent Clients").firstMatch, as: "Agent Settings")
        manage.click()
        XCTAssertTrue(app.menuItems["Switch Account"].firstMatch.waitForExistence(timeout: 5))
        let accounts = app.menuItems["Manage Accounts…"].firstMatch
        XCTAssertTrue(accounts.exists)
        accounts.click()
        XCTAssertTrue(app.sheets.firstMatch.waitForExistence(timeout: 5))
        capture(app.sheets.firstMatch, as: "Codex accounts")
        app.sheets.buttons["Done"].firstMatch.click()
        XCTAssertTrue(app.sheets.firstMatch.waitForNonExistence(timeout: 5))
        app.typeKey("w", modifierFlags: .command)

        app.activate()
        app.typeKey("0", modifierFlags: [.command, .option])
        let picker = app.buttons["agent-client-picker"].firstMatch
        XCTAssertTrue(picker.waitForExistence(timeout: 15), app.debugDescription)
        picker.click()
        let choose = app.buttons["agent-choose-model"].firstMatch
        XCTAssertTrue(choose.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(app.sliders["agent-reasoning-slider"].firstMatch.exists)
        let accountMenu = app.descendants(matching: .any).matching(identifier: "agent-composer-account-menu").firstMatch
        XCTAssertTrue(accountMenu.exists)
        capture(app.popovers.firstMatch, as: "Model and thinking level")
        capture(app.windows["agent"], as: "Chat model picker")
        choose.click()
        let model = app.buttons["agent-model-row-claude-code::sonnet"].firstMatch
        XCTAssertTrue(model.waitForExistence(timeout: 5))
        capture(app.popovers.firstMatch, as: "Available models")
        model.click()
        XCTAssertTrue((picker.value as? String)?.contains("Sonnet") == true)
        app.typeKey(.escape, modifierFlags: [])
        let install = app.buttons["agent.installClient"].firstMatch
        XCTAssertTrue(install.waitForExistence(timeout: 5))
        install.click()
        XCTAssertTrue(app.sheets.buttons["Done"].firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(app.sheets.staticTexts["Claude Code"].firstMatch.exists)
    }

    private func capture(_ element: XCUIElement, as name: String) {
        let attachment = XCTAttachment(screenshot: element.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
