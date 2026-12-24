import XCTest
@testable import Automation

final class VoiceTargetTests: XCTestCase {
    func testOnlyExplicitPasteMayUseAnUnrecognizedControl() {
        for manual in [false, true] {
            func accepts(_ role: String, secure: Bool = false, enabled: Bool = true, editable: Bool = false) -> Bool {
                VoiceTarget.acceptsFocus(role: role, editable: editable, terminal: false,
                                         manualPaste: manual, secure: secure, enabled: enabled)
            }
            XCTAssertEqual(accepts("AXGroup"), manual)
            XCTAssertEqual(accepts("AXButton"), manual)
            XCTAssertTrue(accepts("AXTextArea"))
            XCTAssertTrue(accepts("AXWebArea", editable: true))
            XCTAssertFalse(accepts("AXTextField", secure: true))
            XCTAssertFalse(accepts("AXTextArea", enabled: false))
        }
    }

    private let insertion = VoiceInsertion("Hello", at: 3)!
    private let caret = NSRange(location: 8, length: 0)

    func testUTF16OffsetsAndExactSpelling() throws {
        let prefix = "👋🏽 "
        let text = "🇬🇪 e\u{301}\nგ!"
        let insertion = try XCTUnwrap(VoiceInsertion(text, at: prefix.utf16.count))
        XCTAssertEqual(insertion.range, NSRange(location: 5, length: 10))
        XCTAssertTrue(insertion.matches(VoiceInsertion.substring(prefix + text + "…", in: insertion.range)))
        XCTAssertFalse(insertion.matches("🇬🇪 é\nგ!"))
        XCTAssertFalse(insertion.matches(nil))
        XCTAssertNil(VoiceInsertion.substring(prefix, in: insertion.range))
        XCTAssertNil(VoiceInsertion.substring("🙂", in: NSRange(location: 0, length: 1)))
        XCTAssertNil(VoiceInsertion.substring("🙂", in: NSRange(location: 1, length: 1)))
        XCTAssertNil(VoiceInsertion("", at: 0))
        XCTAssertNil(VoiceInsertion("a", at: -1))
        XCTAssertNil(VoiceInsertion("abc", at: Int.max - 1))
    }

    func testCaretSelectsOnlyInsertionAndRechecksText() {
        var selection = caret
        var reads = [Bool]()
        var pasted = false
        XCTAssertTrue(insertion.replace(current: { true }, selection: { selection }, read: { range, selected in
            XCTAssertEqual(range, self.insertion.range)
            reads.append(selected)
            return "Hello"
        }, select: { range in
            XCTAssertEqual(range, self.insertion.range)
            selection = range
            return true
        }, paste: {
            XCTAssertEqual(selection, self.insertion.range)
            pasted = true
            return true
        }))
        XCTAssertEqual(reads, [false, true])
        XCTAssertTrue(pasted)
    }

    func testExactSelectionIsNeverMovedEvenOnFailure() {
        for success in [true, false] {
            XCTAssertEqual(insertion.replace(current: { true }, selection: { self.insertion.range },
                read: { _, selected in selected ? "Hello" : nil },
                select: { _ in XCTFail(); return false }, paste: { success }), success)
        }
    }

    func testStaleEditOtherCopyAndPartialSelection() {
        let duplicate = ">>>Hello Hello"
        for (selection, value) in [(caret, ">>>Hallo"), (caret, ">>>Hell"),
                                   (NSRange(location: 14, length: 0), duplicate),
                                   (NSRange(location: 9, length: 5), duplicate),
                                   (NSRange(location: 4, length: 4), duplicate),
                                   (NSRange(location: 7, length: 0), duplicate)] {
            XCTAssertFalse(insertion.replace(current: { true }, selection: { selection },
                read: { range, _ in VoiceInsertion.substring(value, in: range) },
                select: { _ in XCTFail(); return false }, paste: { XCTFail(); return true }))
        }
    }

    func testFailedReplacementRestoresOnlyOurSelection() {
        enum Failure: CaseIterable { case setter, ignored, changedText, moved, lostFocus, paste }
        let other = NSRange(location: 1, length: 2)
        for failure in Failure.allCases {
            var selection = caret
            var focused = true
            var changes = [NSRange]()
            XCTAssertFalse(insertion.replace(current: { focused }, selection: { selection }, read: { _, selected in
                if selected && failure == .moved { selection = other }
                return selected && failure == .changedText ? "Hallo" : "Hello"
            }, select: { range in
                changes.append(range)
                if failure != .ignored { selection = range }
                if failure == .lostFocus { focused = false }
                return failure != .setter
            }, paste: {
                XCTAssertEqual(failure, .paste)
                return false
            }))
            switch failure {
            case .moved: XCTAssertEqual(selection, other)
            case .lostFocus: XCTAssertEqual(changes, [insertion.range])
            case .ignored: XCTAssertEqual(selection, caret)
            default: XCTAssertEqual(changes, [insertion.range, caret])
            }
        }
    }
}
