import XCTest

@MainActor
final class AgentInstallMenuUITests: XCTestCase {
    func testSettingsAndChatOpenTheInstallCatalog() throws {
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
            "-uiTesting", "-skipStartupAuth", "-NSQuitAlwaysKeepsWindows", "NO",
            "-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-AppleInterfaceStyle", "Light",
        ]
        app.launch()
        app.typeKey(",", modifierFlags: .command)
        let agentTab = app.toolbars.descendants(matching: .any).matching(identifier: "Agent").firstMatch
        XCTAssertTrue(agentTab.waitForExistence(timeout: 10))
        agentTab.click()
        let install = app.buttons["agent.installClient"]
        XCTAssertTrue(install.waitForExistence(timeout: 5))
        _ = app.staticTexts["Checking account…"].firstMatch.waitForNonExistence(timeout: 5)
        capture(app.windows.containing(.button, identifier: "agent.installClient").firstMatch, as: "Agent Settings")

        install.click()
        let done = app.sheets.buttons["Done"]
        XCTAssertTrue(done.waitForExistence(timeout: 10))
        XCTAssertTrue(app.sheets.staticTexts["Claude Code"].firstMatch.exists)
        _ = app.sheets.staticTexts["Loading registry…"].firstMatch.waitForNonExistence(timeout: 5)
        capture(app.sheets.firstMatch, as: "Install Client")
        let search = app.textFields["agent.catalog.search"]
        search.click()
        search.typeText("Codex")
        XCTAssertFalse(app.sheets.staticTexts["Claude Code"].firstMatch.exists)
        XCTAssertTrue(app.sheets.staticTexts["Codex"].firstMatch.exists)
        done.click()
        app.typeKey("w", modifierFlags: .command)

        app.typeKey("0", modifierFlags: [.command, .option])
        let picker = app.descendants(matching: .any).matching(identifier: "agent.engineMenu").firstMatch
        XCTAssertTrue(picker.waitForExistence(timeout: 15))
        picker.click()
        let menuInstall = app.menuItems["agent.installClient"]
        XCTAssertTrue(menuInstall.waitForExistence(timeout: 5))
        capture(app.menus.containing(.menuItem, identifier: "agent.installClient").firstMatch, as: "Chat Install Menu")
        menuInstall.click()
        XCTAssertTrue(done.waitForExistence(timeout: 5))
        XCTAssertTrue(app.sheets.staticTexts["Claude Code"].firstMatch.exists)
    }

    private func capture(_ element: XCUIElement, as name: String) {
        let attachment = XCTAttachment(screenshot: element.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
