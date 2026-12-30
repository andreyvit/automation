import XCTest

@MainActor final class ReplyControlTests: XCTestCase {
    func testRecoveryCopiesDistinctDrafts() {
        let app = XCUIApplication()
        app.launchArguments = ["--recovery"]
        app.launch()
        let first = app.buttons["Copy full draft 1 of 2"]
        let second = app.buttons["Copy full draft 2 of 2"]
        XCTAssertTrue(first.waitForExistence(timeout: 4))
        XCTAssertTrue(app.staticTexts["Unsent draft from previous chat 2 of 2"].exists)
        XCTAssertGreaterThanOrEqual(second.frame.height, 44)
        XCTAssertLessThan(first.frame.maxY, second.frame.minY)
        let result = app.staticTexts["result"]
        second.tap()
        XCTAssertEqual(result.label, "Full original")
        app.buttons["Update second"].tap()
        second.tap()
        XCTAssertEqual(result.label, "Updated")
        first.tap()
        XCTAssertEqual(result.label, "Full original")
        XCTAssertEqual(app.otherElements["Current draft"].value as? String, "Draft")
        XCTAssertFalse(app.buttons["Retry"].exists)
        XCTAssertFalse(app.buttons["Send"].exists)
    }

    func testIndependentDeliveryAndCopy() {
        let app = XCUIApplication()
        app.launchArguments = ["--delivery"]
        app.launch()
        let first = app.otherElements.matching(NSPredicate(format: "label BEGINSWITH %@", "First line.")).firstMatch
        let next = app.otherElements["Next message"]
        let draft = app.otherElements["Still talking"]
        XCTAssertTrue(first.waitForExistence(timeout: 4))
        XCTAssertEqual(first.value as? String, "Sending")
        XCTAssertEqual(next.value as? String, "Sending")
        let frame = next.frame
        app.buttons["Accept second"].tap()
        XCTAssertEqual(next.value as? String, "Accepted by server")
        XCTAssertEqual(next.frame, frame)
        XCTAssertEqual(first.value as? String, "Sending")
        app.buttons["Fail first"].tap()
        XCTAssertTrue(app.staticTexts["Delivery unconfirmed. Request expired."].exists)
        XCTAssertEqual(first.value as? String ?? "", "")
        XCTAssertEqual(next.value as? String, "Accepted by server")
        XCTAssertEqual(draft.value as? String, "Draft")
        let retry = app.buttons["Retry"]
        XCTAssertFalse(retry.exists)
        let copy = app.buttons["Copy full message"]
        XCTAssertGreaterThanOrEqual(copy.frame.height, 44)
        copy.tap()
        XCTAssertTrue(app.staticTexts["Copied exact original"].exists)
        app.buttons["Allow retry"].tap()
        XCTAssertGreaterThanOrEqual(retry.frame.height, 44)
        XCTAssertFalse(retry.frame.intersects(copy.frame))
        retry.tap()
        XCTAssertFalse(copy.exists)
        XCTAssertFalse(retry.exists)
        XCTAssertEqual(first.value as? String, "Sending")
        XCTAssertEqual(next.value as? String, "Accepted by server")
        XCTAssertEqual(draft.value as? String, "Draft")
    }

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
