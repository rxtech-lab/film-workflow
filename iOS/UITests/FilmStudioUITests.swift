import XCTest

@MainActor
final class FilmStudioUITests: XCTestCase {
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
