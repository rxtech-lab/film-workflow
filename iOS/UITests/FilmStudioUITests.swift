import XCTest

@MainActor
final class FilmStudioUITests: XCTestCase {
    func testDirectorStartsInPreviewAndRemembersTheOutputMode() {
        let app = XCUIApplication()
        app.launchArguments = ["-uiTesting"]
        app.launch()
        continueAfterFailure = false
        let name = "Studio " + UUID().uuidString.prefix(5)
        func tap(_ label: String) {
            let button = app.buttons[label].firstMatch
            XCTAssertTrue(button.waitForExistence(timeout: 10), "Missing \(label)")
            button.tap()
        }
        tap("New Film")
        tap("Live broadcast")
        let field = app.textFields.firstMatch
        field.tap()
        field.typeText(String(name))
        tap("Save")
        tap("AI Director")
        let preview = app.buttons["Preview only"].firstMatch
        XCTAssertTrue(preview.waitForExistence(timeout: 10))
        XCTAssertTrue(preview.isSelected)
        capture(app, "Director preview")
        tap("Update stream")
        tap("Done")
        tap("Films")
        tap("Open \(name)")
        tap("AI Director")
        let direct = app.buttons["Update stream"].firstMatch
        XCTAssertTrue(direct.waitForExistence(timeout: 10))
        XCTAssertTrue(direct.isSelected)
        capture(app, "Director direct")
    }

    private func openAssistant() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-uiTesting", "-agent.engine", "apple"]
        app.launch()
        continueAfterFailure = false
        XCTAssertTrue(app.buttons["New Film"].firstMatch.waitForExistence(timeout: 10))
        app.buttons["New Film"].firstMatch.tap()
        let field = app.textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("Assistant " + UUID().uuidString.prefix(4))
        app.buttons["Save"].firstMatch.tap()
        let assistant = app.buttons["Assistant"].firstMatch
        XCTAssertTrue(assistant.waitForExistence(timeout: 20))
        assistant.tap()
        XCTAssertTrue(app.navigationBars["Assistant"].waitForExistence(timeout: 5))
        return app
    }

    func testAssistantConversationEditsTheTimeline() throws {
        let app = openAssistant()
        try XCTSkipIf(app.buttons["Choose Model"].exists, "Apple Intelligence isn’t available here.")
        let message = app.textViews.firstMatch.exists ? app.textViews.firstMatch : app.textFields.firstMatch
        message.tap()
        message.typeText("Add a caption that says Sunrise from 0 to 3 seconds")
        capture(app, "Draft")
        app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'send'")).firstMatch.tap()
        XCTAssertTrue(app.buttons["tool-call-add_caption"].firstMatch.waitForExistence(timeout: 40))
        XCTAssertTrue(app.buttons["Model"].firstMatch.wait(for: \.isEnabled, toEqual: true, timeout: 40))
        capture(app, "Conversation")
        app.buttons["Close"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Undo"].wait(for: \.isEnabled, toEqual: true, timeout: 5))
        capture(app, "Edited")
    }

    func testAssistantOffersOnlyAppleAndFlowcy() throws {
        let app = openAssistant()
        capture(app, "Assistant")
        app.buttons["Model"].firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Model"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["On device"].exists)
        let signIn = app.buttons["Sign In"].firstMatch
        XCTAssertTrue(signIn.exists)
        capture(app, "Model")
        signIn.tap()
        XCTAssertTrue(app.staticTexts["Use Flowcy models to edit your film."].waitForExistence(timeout: 10))
        capture(app, "Sign in")
    }

    private func capture(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.lifetime = .keepAlways
        attachment.name = name
        add(attachment)
    }

    func testCreateAndEdit() throws {
        let app = XCUIApplication()
        app.launch()
        continueAfterFailure = false
        let name = "Nightfall " + UUID().uuidString.prefix(4)
        XCTAssertTrue(app.buttons["New Film"].firstMatch.waitForExistence(timeout: 10))
        app.buttons["New Film"].firstMatch.tap()
        let field = app.textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText(String(name))
        let save = app.buttons["Save"].firstMatch
        XCTAssertTrue(save.wait(for: \.isEnabled, toEqual: true, timeout: 5))
        save.tap()
        XCTAssertTrue(app.buttons["Caption"].waitForExistence(timeout: 20))
        app.buttons["Caption"].tap()
        let caption = app.textFields.firstMatch
        XCTAssertTrue(caption.waitForExistence(timeout: 5))
        caption.tap()
        caption.typeText("Under the stars")
        app.buttons["Add"].firstMatch.tap()
        let play = app.buttons["Play"]
        XCTAssertTrue(play.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Export"].isEnabled)
        app.buttons["Next Frame"].tap()
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.lifetime = .keepAlways
        attachment.name = "Editor"
        add(attachment)
        if app.buttons["Library"].exists { app.buttons["Library"].tap() }
        let scene = app.buttons["3D Film"].firstMatch
        XCTAssertTrue(scene.waitForExistence(timeout: 5))
        scene.tap()
        XCTAssertTrue(app.buttons["reality.render"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["Blender"].exists)
        XCTAssertTrue(app.images["RealityKit preview"].waitForExistence(timeout: 15))
        let preview = XCTAttachment(screenshot: app.screenshot())
        preview.lifetime = .keepAlways
        preview.name = "RealityKit"
        add(preview)
        app.buttons["Cancel"].firstMatch.tap()
        if app.buttons["Done"].exists { app.buttons["Done"].firstMatch.tap() }
        app.buttons["Films"].tap()
        let open = app.buttons["Open " + name]
        XCTAssertTrue(open.waitForExistence(timeout: 5))
        open.tap()
        XCTAssertTrue(app.buttons["Export"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Export"].isEnabled)
    }
}
