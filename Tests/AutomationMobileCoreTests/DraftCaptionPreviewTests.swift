import XCTest
@testable import AutomationMobileCore

final class DraftCaptionPreviewTests: XCTestCase {
    func testPreviewDoesNotChangeWhatGetsSent() {
        var draft = DraftBuffer(committedSegments: ["Already final."])
        var preview = DraftCaptionPreview()
        func partial(_ text: String) -> String {
            draft.applyPartial(text)
            preview.update(text)
            return preview.display(draft)
        }
        XCTAssertEqual(partial("take a train"), "Already final. take a train")
        XCTAssertEqual(partial("Take a train."), "Already final. take a train")
        XCTAssertEqual(partial(""), "Already final.")
        XCTAssertEqual(partial("book a flight"), "Already final. take a train")
        XCTAssertEqual(preview.display(draft), "Already final. take a train")
        XCTAssertEqual(draft.snapshot().text, "Already final. book a flight")
        XCTAssertEqual(partial("book a flight"), "Already final. book a flight")
        draft.applyCommitted("Book a flight!")
        preview.reset()
        XCTAssertEqual(preview.display(draft), "Already final. Book a flight!")
        XCTAssertEqual(partial("next"), "Already final. Book a flight! next")
    }

    func testReconnectAndRestorationUseActualDraft() {
        var draft = DraftBuffer(provisionalText: "one two")
        var preview = DraftCaptionPreview()
        preview.update("one two")
        draft.applyPartial("correction")
        preview.update("correction")
        XCTAssertEqual(preview.display(draft), "one two")
        draft.preserveProvisionalOnDisconnect()
        preview.reset()
        XCTAssertEqual(preview.display(draft), "correction")
        draft.applyPartial("fresh")
        preview.update("fresh")
        XCTAssertEqual(preview.display(draft), "correction fresh")
        draft.clear()
        XCTAssertEqual(preview.display(draft), "")
    }
}
