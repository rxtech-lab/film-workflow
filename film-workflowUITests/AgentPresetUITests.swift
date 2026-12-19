#if DEBUG
import XCTest

@MainActor
final class AgentPresetUITests: XCTestCase {
    func testPickRemoveSendAndRecallPresets() throws {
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
            "-uiTesting", "-agentPresetUITest", "-skipStartupAuth", "-NSQuitAlwaysKeepsWindows", "NO",
            "-AppleLanguages", "(en)", "-AppleLocale", "en_US",
        ]
        app.launch()
        app.typeKey("0", modifierFlags: [.command, .option])

        let window = app.windows.containing(.any, identifier: "agent-preset-editor").firstMatch
        let editor = window.descendants(matching: .any).matching(identifier: "agent-preset-editor").firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 15), app.debugDescription)
        editor.click()
        app.typeText("Create a city teaser @")
        let music = window.buttons["agent-preset-filter-Music"]
        XCTAssertTrue(music.waitForExistence(timeout: 5))
        for category in ["Remotion", "Style", "3D"] {
            XCTAssertTrue(window.buttons["agent-preset-filter-\(category)"].exists, category)
        }
        music.click()
        let neonDrive = window.buttons["agent-preset-option-music-01"]
        XCTAssertTrue(neonDrive.waitForExistence(timeout: 5))
        capture(window, as: "Music presets")
        app.typeText("neon")
        XCTAssertTrue(window.buttons["agent-preset-option-music-02"].waitForNonExistence(timeout: 5))
        XCTAssertTrue(neonDrive.exists)
        app.typeKey(.return, modifierFlags: [])

        let removeMusic = window.buttons["agent-preset-remove-music-01"]
        XCTAssertTrue(removeMusic.waitForExistence(timeout: 5))
        XCTAssertFalse(music.exists)
        app.typeText("with a sweeping skyline reveal @")
        let style = window.buttons["agent-preset-filter-Style"]
        XCTAssertTrue(style.waitForExistence(timeout: 5))
        style.click()
        let goldenHour = window.buttons["agent-preset-option-style-01"]
        XCTAssertTrue(goldenHour.waitForExistence(timeout: 5))
        XCTAssertFalse(neonDrive.exists)
        goldenHour.click()

        let removeStyle = window.buttons["agent-preset-remove-style-01"]
        XCTAssertTrue(removeStyle.waitForExistence(timeout: 5))
        XCTAssertTrue(removeMusic.exists)
        capture(window, as: "Preset chips and thumbnails")
        removeMusic.click()
        XCTAssertTrue(removeMusic.waitForNonExistence(timeout: 5))
        XCTAssertTrue(removeStyle.exists)
        let remainingText = try XCTUnwrap(editor.value as? String)
        XCTAssertTrue(remainingText.contains("Create a city teaser"))
        XCTAssertTrue(remainingText.contains("with a sweeping skyline reveal"))
        XCTAssertFalse(remainingText.contains("Neon Drive"))
        capture(window, as: "After removing the music preset")

        // The local preview client keeps the transcript and history paths live
        // without submitting the draft to a provider.
        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(removeStyle.waitForNonExistence(timeout: 5))
        let sent = window.descendants(matching: .any).matching(identifier: "agent-user-message").firstMatch
        XCTAssertTrue(sent.waitForExistence(timeout: 5))
        let sentText = [sent.label, sent.value as? String ?? ""].joined(separator: " ")
        XCTAssertTrue(sentText.contains("@Golden Hour"))
        XCTAssertFalse(sentText.contains("Neon Drive"))
        XCTAssertFalse(sentText.contains("Backlight the subject"))
        app.typeKey(.upArrow, modifierFlags: [])
        XCTAssertTrue(removeStyle.waitForExistence(timeout: 5))
        XCTAssertFalse(removeMusic.exists)
        let recalled = try XCTUnwrap(editor.value as? String)
        XCTAssertEqual(recalled.trimmingCharacters(in: .whitespaces), remainingText.trimmingCharacters(in: .whitespaces))
        capture(window, as: "Recalled preset")
    }

    private func capture(_ window: XCUIElement, as name: String) {
        let attachment = XCTAttachment(screenshot: window.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
#endif
