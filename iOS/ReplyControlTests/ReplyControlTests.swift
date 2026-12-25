import XCTest

@MainActor final class ReplyControlTests: XCTestCase {
    func testHistoryNotice() {
        let app = XCUIApplication()
        app.launchArguments = ["--history"]
        app.launch()
        let loading = app.staticTexts["Loading history…"]
        let failed = app.staticTexts["Couldn’t load history"]
        let retry = app.buttons["Retry"]
        func verifyBlank() {
            XCTAssertFalse(loading.exists)
            XCTAssertFalse(failed.exists)
            XCTAssertFalse(retry.exists)
        }
        XCTAssertTrue(loading.waitForExistence(timeout: 4))
        app.buttons["Toggle content"].tap()
        verifyBlank()
        app.buttons["Fail"].tap()
        verifyBlank()
        app.buttons["Toggle content"].tap()
        XCTAssertTrue(failed.exists)
        XCTAssertFalse(loading.exists)
        XCTAssertGreaterThanOrEqual(retry.frame.height, 44)
        retry.tap()
        XCTAssertTrue(loading.exists)
        XCTAssertFalse(retry.exists)
        XCTAssertFalse(failed.exists)
        app.buttons["Load"].tap()
        verifyBlank()
    }

    func testReplyActions() {
        let app = XCUIApplication()
        app.launch()
        for size in ["Standard", "Large"] {
            let buttons = app.buttons.matching(identifier: "Replay reply")
            let first = buttons.element(boundBy: 0)
            XCTAssertTrue(first.waitForExistence(timeout: 4))
            let second = buttons.element(boundBy: 1)
            XCTAssertGreaterThanOrEqual(first.frame.width, 44)
            XCTAssertGreaterThanOrEqual(first.frame.height, 44)
            XCTAssertEqual(first.frame.midX, second.frame.midX, accuracy: 1)
            let image = XCTAttachment(screenshot: app.screenshot())
            image.name = size
            image.lifetime = .keepAlways
            add(image)
            let firstFrame = first.frame
            let secondFrame = second.frame
            let textFrame = app.staticTexts["Yes."].frame
            func verifyLayout() {
                XCTAssertEqual(first.frame, firstFrame)
                XCTAssertEqual(second.frame, secondFrame)
                XCTAssertEqual(app.staticTexts["Yes."].frame, textFrame)
            }
            first.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.5)).tap()
            XCTAssertEqual(app.staticTexts["result"].label, "Playing")
            verifyLayout()
            XCTAssertFalse(first.isEnabled)
            let playing = XCTAttachment(screenshot: app.screenshot())
            playing.name = "\(size)-playing"
            playing.lifetime = .keepAlways
            add(playing)
            second.tap()
            verifyLayout()
            XCTAssertTrue(first.isEnabled)
            XCTAssertEqual(app.staticTexts["result"].label, "Second")
            let end = second.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            end.withOffset(CGVector(dx: size == "Large" ? -220 : -280, dy: size == "Large" ? -48 : -34)).tap()
            XCTAssertEqual(app.staticTexts["result"].label, "Copied")
            end.withOffset(CGVector(dx: size == "Large" ? -220 : -280, dy: 0)).tap()
            XCTAssertEqual(app.staticTexts["result"].label, "Link")
            app.buttons["Resize"].tap()
        }
    }
}
