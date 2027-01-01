import XCTest

@MainActor
final class BroadcastUITests: XCTestCase {
    func testPreviewLayersAndTake() throws {
        continueAfterFailure = false
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let app = XCUIApplication()
        app.launchEnvironment["RXFILM_BROADCAST_UI_TEST_ROOT"] = root.path
        app.launchArguments = ["-uiTesting", "-skipStartupAuth", "-AppleLanguages", "(en)", "-NSQuitAlwaysKeepsWindows", "NO"]
        app.launchArguments += ["-ApplePersistenceIgnoreState", "YES"]
        app.launch()
        defer { app.terminate() }
        let preview = app.buttons["broadcast.preview"]
        let take = app.buttons["broadcast.take"]
        XCTAssertTrue(preview.waitForExistence(timeout: 15))
        XCTAssertFalse(take.isEnabled)
        preview.click()
        XCTAssertTrue(take.wait(for: \.isEnabled, toEqual: true, timeout: 10))
        take.click()
        app.buttons["Close-up"].click()
        app.buttons["broadcast.graphic.preview"].click()
        let window = app.windows.firstMatch
        XCTAssertTrue(app.buttons["Clear Preview"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Show on air"].exists)
        capture(window, "Broadcast desk")
        take.click()
        app.buttons["broadcast.graphic.preview"].click()
        XCTAssertTrue(app.staticTexts["Unpublished edits"].waitForExistence(timeout: 5))
        take.click()
        XCTAssertTrue(app.staticTexts["Unpublished edits"].waitForNonExistence(timeout: 5))
        app.buttons["Outputs…"].click()
        XCTAssertTrue(app.buttons["Start"].waitForExistence(timeout: 5))
        capture(window, "Broadcast outputs")
        app.typeKey(.escape, modifierFlags: [])
        app.buttons["Director Settings"].click()
        XCTAssertTrue(app.buttons["Save to Project"].waitForExistence(timeout: 5))
        capture(window, "Director settings")
        app.buttons["Save to Project"].click()
        app.buttons["broadcast.director.activity"].click()
        XCTAssertTrue(app.buttons["Choose Agent…"].waitForExistence(timeout: 5))
        capture(window, "Director activity")
        app.typeKey(.escape, modifierFlags: [])
        preview.click()
        XCTAssertFalse(take.isEnabled)
    }

    func testWelcomeSetupCanBeSkipped() throws {
        continueAfterFailure = false
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let app = XCUIApplication()
        app.launchEnvironment["RXFILM_BROADCAST_UI_TEST_ROOT"] = root.path
        app.launchArguments = ["-uiTesting", "-skipStartupAuth", "-showBroadcastSetupForTesting",
                               "-AppleLanguages", "(en)", "-NSQuitAlwaysKeepsWindows", "NO"]
        app.launch()
        defer { app.terminate() }
        let primary = app.buttons["broadcast.welcome.primary"]
        XCTAssertTrue(primary.waitForExistence(timeout: 15))
        let window = app.windows.firstMatch
        Thread.sleep(forTimeInterval: 2)
        capture(window, "Welcome hello")
        // A double-click only starts setup. It must not turn the camera on.
        primary.doubleClick()
        // Never press Turn On here: it would ask for the real camera and microphone.
        let skip = app.buttons["broadcast.welcome.skip"]
        for (name, expected) in [("Welcome camera", "Turn on your camera"),
                                 ("Welcome microphone", "Turn on your microphone"), ("Welcome ready", "You’re ready")] {
            XCTAssertTrue(app.staticTexts[expected].waitForExistence(timeout: 5))
            Thread.sleep(forTimeInterval: 2)
            capture(window, name)
            skip.click()
        }
        XCTAssertTrue(primary.waitForNonExistence(timeout: 5))
        app.buttons["broadcast.setup"].click()
        XCTAssertTrue(primary.waitForExistence(timeout: 5))
        skip.click()
        XCTAssertTrue(primary.waitForNonExistence(timeout: 5))
    }

    private func capture(_ window: XCUIElement, _ name: String) {
        // A window screenshot shows whatever is on top, which may be another app.
        XCUIApplication().activate()
        let attachment = XCTAttachment(screenshot: window.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
