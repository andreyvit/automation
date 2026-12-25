import XCTest

@MainActor final class PhotoQueueTests: XCTestCase {
    func testSlideAndActions() {
        let app = XCUIApplication()
        app.launch()
        let key = app.buttons["More"]
        XCTAssertTrue(key.waitForExistence(timeout: 5))
        func slide(_ distance: Int) {
            let start = key.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            start.press(forDuration: 0.2, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -64 - distance * 56)),
                        withVelocity: .slow, thenHoldForDuration: 0.25)
        }
        key.tap()
        XCTAssertEqual(app.staticTexts["choice"].label, "None")
        for (index, title) in [(0,"Camera"), (1,"Photo Library"), (3,"What can I say?"), (4,"Settings")] {
            slide(index)
            XCTAssertEqual(app.staticTexts["choice"].label, title)
        }
        let progress = XCTAttachment(screenshot: app.screenshot())
        progress.name = "Progress"
        progress.lifetime = .keepAlways
        add(progress)
        slide(2)
        let retry = app.buttons["Retry photo 3"]
        XCTAssertTrue(retry.waitForExistence(timeout: 3))
        let image = XCTAttachment(screenshot: app.screenshot())
        image.name = "Pending photos"
        image.lifetime = .keepAlways
        add(image)
        retry.tap()
        XCTAssertFalse(retry.exists)
        app.buttons["Discard photo 2"].tap()
        app.buttons["Cancel"].tap()
        XCTAssertTrue(app.buttons["Discard photo 3"].exists)
        app.buttons["Discard photo 2"].tap()
        app.buttons["Discard photo"].tap()
        XCTAssertFalse(app.buttons["Discard photo 3"].exists)
        app.buttons["Done"].tap()
        app.buttons["Acknowledge"].tap()
        slide(2)
        XCTAssertEqual(app.staticTexts["choice"].label, "What can I say?")
    }
}
