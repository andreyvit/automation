import XCTest

@MainActor final class ScrollTests: XCTestCase {
    func testBottomCornersAndAdjacentControl() {
        let app = XCUIApplication()
        app.launch()
        let scroll = app.scrollViews.firstMatch
        XCTAssertTrue(scroll.waitForExistence(timeout: 5))
        let bottom = app.buttons["Scroll to bottom"]
        let corner = scroll.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 1))
        scroll.swipeDown()
        XCTAssertTrue(bottom.waitForExistence(timeout: 3))
        XCTAssertEqual(bottom.frame.width, 110, accuracy: 1)
        XCTAssertEqual(bottom.frame.height, 56, accuracy: 1)
        XCTAssertEqual(bottom.frame.maxX, scroll.frame.maxX, accuracy: 1)
        XCTAssertEqual(bottom.frame.maxY, scroll.frame.maxY, accuracy: 1)
        XCTAssertEqual(app.buttons["Below"].frame.minY, bottom.frame.maxY, accuracy: 1)
        corner.withOffset(CGVector(dx: -30, dy: 3)).tap()
        XCTAssertTrue(app.buttons["Tapped"].exists)
        XCTAssertTrue(bottom.exists)

        // Tap the transparent area at the left and right edges of the target.
        corner.withOffset(CGVector(dx: -107, dy: -3)).tap()
        XCTAssertFalse(bottom.exists)
        XCTAssertEqual(app.staticTexts["End"].frame.maxY, scroll.frame.maxY - 20, accuracy: 3)
        app.buttons["First"].tap()
        scroll.swipeUp(velocity: .slow)
        XCTAssertTrue(bottom.waitForExistence(timeout: 3))
        corner.withOffset(CGVector(dx: -3, dy: -3)).tap()
        XCTAssertFalse(bottom.exists)
        app.buttons["Grow"].tap()
        XCTAssertEqual(app.staticTexts["End"].frame.maxY, scroll.frame.maxY - 20, accuracy: 3)
        app.buttons["Last"].tap()
        XCTAssertEqual(app.staticTexts["Message 8"].frame.minY, scroll.frame.minY + 44, accuracy: 3)
    }

    func testTranscript() {
        let app = XCUIApplication()
        app.launch()
        let scroll = app.scrollViews.firstMatch
        XCTAssertTrue(scroll.waitForExistence(timeout: 5))
        let bottom = app.buttons["Scroll to bottom"]
        func tap(_ name: String) { app.buttons[name].tap() }
        func atBottom() {
            XCTAssertEqual(app.staticTexts["End"].frame.maxY, scroll.frame.maxY - 20, accuracy: 3)
            XCTAssertFalse(bottom.exists)
        }
        func playing(_ row: Int) {
            XCTAssertEqual(app.staticTexts["Message \(row)"].frame.minY, scroll.frame.minY + 44, accuracy: 3)
        }
        atBottom()
        scroll.swipeUp()
        atBottom()
        tap("Grow")
        atBottom()
        tap("Deliver")
        atBottom()
        tap("Resize")
        atBottom()
        tap("First")
        playing(2)
        tap("Cue")
        playing(2)
        tap("Last")
        playing(8)
        tap("Finish")
        atBottom()
        scroll.swipeDown()
        XCTAssertTrue(bottom.waitForExistence(timeout: 3))
        let before = app.staticTexts["Message 8"].frame.minY
        tap("Grow")
        tap("First")
        tap("Finish")
        XCTAssertEqual(app.staticTexts["Message 8"].frame.minY, before, accuracy: 3)
        bottom.tap()
        atBottom()
        scroll.swipeDown()
        let paused = app.staticTexts["Message 2"].frame.minY
        tap("Replay")
        XCTAssertEqual(app.staticTexts["Message 2"].frame.minY, paused, accuracy: 3)
        tap("First")
        playing(2)
        XCTAssertFalse(bottom.exists)
        scroll.swipeUp(velocity: .slow)
        XCTAssertTrue(bottom.waitForExistence(timeout: 3))
        XCTAssertLessThan(app.staticTexts["Message 2"].frame.minY, scroll.frame.minY)
        tap("Switch")
        atBottom()
        tap("Short")
        atBottom()
        tap("Cue")
        atBottom()
        tap("Last")
        atBottom()
        tap("Grow")
        playing(8)
        tap("Short")
        atBottom()
        scroll.swipeDown()
        XCTAssertTrue(bottom.waitForExistence(timeout: 3))
        for _ in 0..<5 where bottom.exists { scroll.swipeUp() }
        atBottom()
        tap("Finish")
        atBottom()
        scroll.swipeDown()
        XCTAssertTrue(bottom.waitForExistence(timeout: 3))
        for _ in 0..<5 where bottom.exists { scroll.swipeUp() }
        atBottom()
        tap("Tiny")
        let original = app.staticTexts["Message 8"].frame.minY
        for command in ["Cue", "Last", "Finish"] {
            tap(command)
            XCTAssertEqual(app.staticTexts["Message 8"].frame.minY, original, accuracy: 2)
            XCTAssertFalse(bottom.exists)
        }
    }
}
