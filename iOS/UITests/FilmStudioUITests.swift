import XCTest

@MainActor
final class FilmStudioUITests: XCTestCase {
    func testDirectorIsPreviewOnlyAndRemembersPermissions() {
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
        XCTAssertFalse(app.buttons["Update stream"].exists)
        let generate = app.switches["Generate overlays"].firstMatch
        XCTAssertTrue(generate.waitForExistence(timeout: 5))
        generate.coordinate(withNormalizedOffset: CGVector(dx: 0.94, dy: 0.5)).tap()
        XCTAssertEqual(generate.value as? String, "1")
        capture(app, "Director preview")
        tap("Done")
        tap("Films")
        tap("Open \(name)")
        tap("AI Director")
        XCTAssertTrue(generate.waitForExistence(timeout: 10))
        XCTAssertEqual(generate.value as? String, "1")
        XCTAssertFalse(app.buttons["Update stream"].exists)
    }

    private func broadcastWithGraphics() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-uiTesting"]
        app.launch()
        continueAfterFailure = false
        func tap(_ label: String) {
            let button = app.buttons[label].firstMatch
            XCTAssertTrue(button.waitForExistence(timeout: 10), "Missing \(label)")
            button.tap()
        }
        func name(_ text: String) {
            let field = app.textFields.firstMatch
            XCTAssertTrue(field.waitForExistence(timeout: 10))
            field.tap()
            field.typeText(text)
        }
        func scroll(to label: String) {
            for _ in 0..<4 where !app.buttons[label].firstMatch.isHittable { app.swipeUp() }
        }
        tap("New Film")
        tap("Live broadcast")
        name("Graphics " + UUID().uuidString.prefix(5))
        tap("Save")
        tap("Start preview")
        for title in ["Maya Chen", "Round two"] {
            scroll(to: "New title")
            tap("New title")
            name(title)
            tap("Save")
            XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label CONTAINS %@", title)).firstMatch.waitForExistence(timeout: 20))
        }
        return app
    }

    func testTakePreviewLayers() {
        let app = broadcastWithGraphics()
        func tap(_ label: String) {
            let button = app.buttons[label].firstMatch
            XCTAssertTrue(button.waitForExistence(timeout: 10), "Missing \(label)")
            button.tap()
        }
        let eye = app.buttons["broadcast.graphic.preview"].firstMatch
        XCTAssertTrue(eye.waitForExistence(timeout: 5))
        eye.tap()
        XCTAssertEqual(eye.label, "Preview")
        eye.tap()
        XCTAssertEqual(eye.label, "Hide Preview")
        let row = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Maya Chen'")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        let handles = app.images.matching(identifier: "broadcast.graphic.drag")
        let upper = handles.element(boundBy: 0), lower = handles.element(boundBy: 1)
        XCTAssertTrue(lower.waitForExistence(timeout: 5))
        let start = lower.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let end = upper.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2))
        start.press(forDuration: 1.0, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.7)
        XCTAssertLessThan(row.frame.midY, app.buttons.matching(NSPredicate(format: "label CONTAINS 'Round two'")).firstMatch.frame.midY)
        row.tap()
        XCTAssertFalse(app.buttons["Show on air"].exists)
        tap("Edit Layer")
        let angle = app.sliders["broadcast.layer.rotation"].firstMatch
        let opacity = app.sliders["broadcast.layer.opacity"].firstMatch
        XCTAssertTrue(angle.waitForExistence(timeout: 5))
        angle.adjust(toNormalizedSliderPosition: 0.425)
        opacity.adjust(toNormalizedSliderPosition: 0.8)
        app.sliders["broadcast.layer.width"].firstMatch.adjust(toNormalizedSliderPosition: 0.32)
        capture(app, "Edit Layer")
        tap("Save")
        let summary = row.label
        XCTAssertFalse(summary.contains("  0°") || summary.contains("100%") || summary.contains("576 ×"), summary)
        row.tap()
        tap("Position")
        tap("Top right")
        capture(app, "Moved apart")
        let take = app.buttons["Take"].firstMatch
        XCTAssertTrue(take.wait(for: \.isEnabled, toEqual: true, timeout: 10))
        take.tap()
        XCTAssertTrue(app.staticTexts["Scene 1"].firstMatch.waitForExistence(timeout: 5))
        let program = app.segmentedControls.buttons["Program"].firstMatch
        if program.exists { program.tap() }
        XCTAssertTrue(app.staticTexts["Program"].firstMatch.waitForExistence(timeout: 5))
        capture(app, "Graphics on Program")
        row.tap()
        XCTAssertTrue(app.buttons["Edit Layer"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Dismiss"].exists || app.buttons["Show on air"].exists)
    }

    func testLayerLeavesTheFrame() {
        let app = broadcastWithGraphics()
        let row = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Maya Chen'")).firstMatch
        let left = app.sliders["broadcast.layer.left"].firstMatch
        let outside = app.staticTexts.matching(NSPredicate(format: "label MATCHES 'Left, [-−][0-9]+ ?%'")).firstMatch
        func edit() {
            XCTAssertTrue(row.waitForExistence(timeout: 5))
            row.tap()
            let button = app.buttons["Edit Layer"].firstMatch
            XCTAssertTrue(button.waitForExistence(timeout: 5))
            button.tap()
            XCTAssertTrue(left.waitForExistence(timeout: 5))
        }
        edit()
        XCTAssertFalse(outside.exists)
        left.adjust(toNormalizedSliderPosition: 0.15)
        XCTAssertTrue(outside.waitForExistence(timeout: 5))
        let position = outside.label
        app.buttons["Save"].firstMatch.tap()
        XCTAssertTrue(left.waitForNonExistence(timeout: 5))
        capture(app, "Outside the frame")
        edit()
        XCTAssertEqual(outside.label, position)
    }

    func testBroadcastGraphicsAndAudience() {
        let app = broadcastWithGraphics()
        func tap(_ label: String) {
            let button = app.buttons[label].firstMatch
            XCTAssertTrue(button.waitForExistence(timeout: 10), "Missing \(label)")
            button.tap()
        }
        capture(app, "Two graphics in preview")
        for _ in 0..<4 where !app.buttons["Combine Graphics…"].firstMatch.isHittable { app.swipeUp() }
        tap("Combine Graphics…")
        XCTAssertTrue(app.navigationBars["Combine"].waitForExistence(timeout: 5))
        capture(app, "Combine")
        tap("Cancel")
        let row = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Maya Chen'")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.tap()
        capture(app, "Graphic menu")
        tap("Edit Design…")
        XCTAssertTrue(app.buttons["broadcast.graphic.editor.done"].waitForExistence(timeout: 20))
        sleep(3)
        capture(app, "Design editor")
        let done = app.buttons["broadcast.graphic.editor.done"].firstMatch
        // On narrow iPads the inspector opens as a sheet above the editor.
        let inspector = app.staticTexts["No Selection"].firstMatch
        if !done.isHittable, inspector.exists { inspector.swipeDown() }
        XCTAssertTrue(done.wait(for: \.isHittable, toEqual: true, timeout: 5))
        done.tap()
        tap("broadcast.audience")
        capture(app, "Audience")
        tap("broadcast.audience.new")
        XCTAssertTrue(app.textFields["broadcast.audience.question"].waitForExistence(timeout: 5))
        capture(app, "New vote")
        XCTAssertFalse(app.buttons["broadcast.audience.create"].isEnabled)
        tap("Cancel")
        tap("Done")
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
