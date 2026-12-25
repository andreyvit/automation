import XCTest

@MainActor final class ReplayKeyTests: XCTestCase {
    func testNavigation() {
        let app = XCUIApplication()
        app.launch()
        let key = app.buttons["Replay"]
        XCTAssertTrue(key.waitForExistence(timeout: 4))
        func slide(_ y: Int, _ expected: String, flick: Bool = false) {
            let start = key.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: 0, dy: y)),
                        withVelocity: flick ? .fast : .slow, thenHoldForDuration: flick ? 0 : 0.25)
            XCTAssertEqual(app.staticTexts["choice"].label, expected)
        }
        key.tap()
        XCTAssertEqual(app.staticTexts["choice"].label, "Center")
        slide(-60, "Previous")
        slide(60, "Next")
        slide(120, "Latest")
        slide(65, "Next", flick: true)
        app.buttons["At latest"].tap()
        slide(60, "None")
        slide(120, "Latest")
    }
}
