import XCTest
@testable import Automation

final class VoiceKeysTests: XCTestCase {
    func testPolishCanFinishBeforeArchive() {
        XCTAssertTrue(Dictation.ready(polish: true, rawDone: false, polishDone: true, clean: "Hi"))
        XCTAssertFalse(Dictation.ready(polish: true, rawDone: true, polishDone: false, clean: ""))
        XCTAssertFalse(Dictation.ready(polish: true, rawDone: false, polishDone: true, clean: ""))
        XCTAssertTrue(Dictation.ready(polish: true, rawDone: true, polishDone: true, clean: ""))
        XCTAssertTrue(Dictation.ready(polish: false, rawDone: true, polishDone: false, clean: ""))
    }

    func testTapUsesEventTimestampsRegardlessOfCallbackDelay() {
        let start: UInt64 = 7_000_000_000
        XCTAssertTrue(VoiceKeys.isTap(down: start, up: start + 299_999_999))
        XCTAssertFalse(VoiceKeys.isTap(down: start, up: start + 300_000_000))
        XCTAssertFalse(VoiceKeys.isTap(down: start, up: start + 3_000_000_000))
        XCTAssertFalse(VoiceKeys.isTap(down: start, up: start - 1))
    }

    func testVoiceControls() {
        let cards = ShortcutCatalog.sections.filter { $0.topic == .controls && $0.title == "Voice" }
        XCTAssertEqual(cards.map(\.title), ["Voice"])
        XCTAssertEqual(cards.first?.rows.count, 8)
        XCTAssertEqual(cards.first?.rows.first { $0.name == "Hands-free" }?.keys, "Mouse 5")
    }

    func testBoardToggle() {
        let chord: CGEventFlags = [.maskCommand, .maskAlternate, .maskControl]
        XCTAssertTrue(Keyboard.togglesBoard(44, chord))
        XCTAssertFalse(Keyboard.togglesBoard(44, chord.union(.maskShift)))
        XCTAssertFalse(Keyboard.togglesBoard(44, [.maskCommand, .maskAlternate]))
        XCTAssertFalse(Keyboard.togglesBoard(43, chord))
    }

    func testVoiceBindings() {
        XCTAssertEqual(VoiceKey.match(96, .maskSecondaryFn), .dictate)
        XCTAssertEqual(VoiceKey.match(96, [.maskSecondaryFn, .maskShift]), .dictate)
        XCTAssertEqual(VoiceKey.match(96, .maskShift), .dictate)
        XCTAssertEqual(VoiceKey.match(96, .maskCommand), .send)
        XCTAssertEqual(VoiceKey.match(106, []), .send)
        XCTAssertEqual(VoiceKey.match(53, []), .cancel)
        XCTAssertEqual(VoiceKey.match(9, [.maskControl, .maskCommand]), .paste)
        XCTAssertEqual(VoiceKey.match(9, [.maskControl, .maskCommand, .maskShift]), .useRaw)
        XCTAssertEqual(VoiceKey.match(9, [.maskControl, .maskCommand, .maskAlternate]), .pasteRaw)
        XCTAssertNil(VoiceKey.match(9, .maskCommand))
        XCTAssertNil(VoiceKey.match(96, .maskAlternate))
        XCTAssertNil(VoiceKey.match(53, .maskCommand))
        XCTAssertEqual([2,3,4].compactMap(VoiceKey.mouse), [.send, .dictate, .lock])
        XCTAssertNil(VoiceKey.mouse(5))
    }
}
