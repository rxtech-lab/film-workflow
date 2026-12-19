import XCTest

@MainActor
final class BroadcastUITests: XCTestCase {
    func testPreviewTakeShowAndDismiss() throws {
        continueAfterFailure = false
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let app = XCUIApplication()
        app.launchEnvironment["RXFILM_BROADCAST_UI_TEST_ROOT"] = root.path
        app.launchArguments = ["-uiTesting", "-skipStartupAuth", "-AppleLanguages", "(en)", "-NSQuitAlwaysKeepsWindows", "NO"]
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
        let show = app.buttons["Show on air"]
        XCTAssertTrue(show.wait(for: \.isEnabled, toEqual: true, timeout: 5))
        let window = app.windows.firstMatch
        capture(window, "Broadcast desk")
        show.click()
        XCTAssertTrue(app.buttons["Dismiss"].waitForExistence(timeout: 5))
        app.buttons["Dismiss"].click()
        XCTAssertTrue(show.waitForExistence(timeout: 5))
        app.buttons["Outputs…"].click()
        XCTAssertTrue(app.buttons["Start"].waitForExistence(timeout: 5))
        capture(window, "Broadcast outputs")
        app.typeKey(.escape, modifierFlags: [])
        app.buttons["Director Settings"].click()
        XCTAssertTrue(app.buttons["Save"].waitForExistence(timeout: 5))
        capture(window, "Director settings")
        app.typeKey(.escape, modifierFlags: [])
        preview.click()
        XCTAssertFalse(take.isEnabled)
    }

    private func capture(_ window: XCUIElement, _ name: String) {
        let attachment = XCTAttachment(screenshot: window.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
