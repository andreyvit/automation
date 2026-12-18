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

    func testRecordingCountdownUsesActualStopDeadline() {
        let start = DispatchTime.now()
        let deadline = start + .seconds(20)
        func warning(_ ms: Int) -> VoiceCountdown? {
            VoiceCountdown(deadline: deadline, now: start + .milliseconds(ms))
        }
        XCTAssertNil(warning(4999))
        XCTAssertEqual(warning(5000)?.label, "Stops in 15s")
        XCTAssertEqual(warning(5999)?.seconds, 15)
        XCTAssertEqual(warning(6000)?.seconds, 14)
        XCTAssertEqual(warning(14999)?.urgent, false)
        XCTAssertEqual(warning(15000)?.urgent, true)
        XCTAssertEqual(warning(19999)?.label, "Stops in 1s")
        XCTAssertEqual(warning(20000)?.label, "Stopping")
        XCTAssertEqual(warning(20200)?.seconds, 0)
    }

    func testDictationControls() {
        let cards = ShortcutCatalog.sections.filter { $0.topic == .dictation }
        XCTAssertEqual(cards.map(\.title), ["Dictation"])
        XCTAssertEqual(AtlasTopic.dictation.rawValue, "Dictation")
        XCTAssertEqual(AtlasTopic.dictation.letterShortcut, "D")
        XCTAssertEqual(AtlasTopic.dictation.shortcut, "3")
        XCTAssertEqual(cards.first?.rows.count, 8)
        XCTAssertEqual(cards.first?.rows.first { $0.keys == "F5" }?.detail, "Mic · Mouse 5")
        XCTAssertEqual(cards.first?.rows.first { $0.name == "Send" }?.detail, "Mouse 4 · ⌘F5")
    }

    func testBoardToggle() {
        let chord: CGEventFlags = [.maskCommand, .maskAlternate, .maskControl]
        XCTAssertTrue(Keyboard.togglesBoard(44, chord))
        XCTAssertFalse(Keyboard.togglesBoard(44, chord.union(.maskShift)))
        XCTAssertFalse(Keyboard.togglesBoard(44, [.maskCommand, .maskAlternate]))
        XCTAssertFalse(Keyboard.togglesBoard(43, chord))
    }

    func testRightCommandThresholds() {
        let right = CGEventFlags.maskCommand.union(CGEventFlags(rawValue: 0x10))
        XCTAssertEqual(CommandHold.previewMS, 300)
        for ms in [1, 299, 300, 499, 500, 1600] {
            var hold = CommandHold()
            XCTAssertEqual(hold.update(.flagsChanged, key: 54, flags: right, time: 10, canStart: true), .begin)
            XCTAssertEqual(hold.update(.flagsChanged, key: 54, flags: [], time: 10 + UInt64(ms) * 1_000_000,
                                       canStart: false), ms < 500 ? .discard : .finish)
        }
    }

    func testEarlyCommandShortcutsDiscardDictation() {
        let right = CGEventFlags.maskCommand.union(CGEventFlags(rawValue: 0x10))
        var hold = CommandHold()
        XCTAssertNil(hold.update(.flagsChanged, key: 55, flags: .maskCommand, time: 0, canStart: true))
        XCTAssertNil(hold.update(.flagsChanged, key: 54, flags: right.union(.maskAlternate), time: 0, canStart: true))
        XCTAssertNil(hold.update(.flagsChanged, key: 54, flags: right, time: 0, canStart: false))
        for (type, code) in [(CGEventType.keyDown, 8), (.keyDown, 48), (.flagsChanged, 61), (.leftMouseDown, 0)] {
            XCTAssertEqual(hold.update(.flagsChanged, key: 54, flags: right, time: 0, canStart: true), .begin)
            XCTAssertEqual(hold.update(type, key: code, flags: right, time: 499_000_000, canStart: false), .discard)
            XCTAssertNil(hold.update(.flagsChanged, key: 54, flags: [], time: 700_000_000, canStart: true))
        }
    }

    func testAcceptedHoldSurvivesInterruptions() {
        let right = CGEventFlags.maskCommand.union(CGEventFlags(rawValue: 0x10))
        for escape in [false, true] {
            var hold = CommandHold()
            XCTAssertEqual(hold.update(.flagsChanged, key: 54, flags: right, time: 0, canStart: true), .begin)
            for (type, key) in [(CGEventType.flagsChanged, 56), (.keyDown, 48), (.leftMouseDown, 0),
                                (.rightMouseDown, 1), (.otherMouseDown, 6), (.keyDown, 8)] {
                XCTAssertNil(hold.update(type, key: key, flags: right.union(.maskShift),
                                         time: 500_000_000, canStart: false))
            }
            if escape {
                XCTAssertEqual(hold.update(.keyDown, key: 53, flags: right.union(.maskShift),
                                           time: 5_000_000_000, canStart: false), .cancel)
            }
            XCTAssertEqual(hold.update(.flagsChanged, key: 54, flags: .maskShift,
                                       time: 6_000_000_000, canStart: false), escape ? nil : .finish)
        }
    }

    func testTapResetRetainsAcceptedSpeech() {
        var hold = CommandHold()
        let right = CGEventFlags.maskCommand.union(CGEventFlags(rawValue: 0x10))
        for ms in [499, 500, 10_000] {
            XCTAssertEqual(hold.update(.flagsChanged, key: 54, flags: right, time: 0, canStart: true), .begin)
            XCTAssertEqual(hold.release(at: UInt64(ms) * 1_000_000), ms < 500 ? .discard : .finish)
            XCTAssertNil(hold.release(at: 20_000_000_000))
        }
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
        XCTAssertNil(VoiceKey.mouse(2), "Wheel clicks belong to the foreground app")
        XCTAssertEqual(VoiceKey.mouse(3), .send)
        XCTAssertEqual(VoiceKey.mouse(4), .dictate)
        XCTAssertNil(VoiceKey.mouse(5))
    }
}
