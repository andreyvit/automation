import AppKit
import XCTest
@testable import Automation

final class ClipboardFormattingTests: XCTestCase {
    // MARK: URLs

    func testSplitsURLIntoHostAndPath() {
        let url = ClipboardRowFormatting.splitURL("https://github.com/andreyvit/automation/pull/12?tab=files#diff")
        XCTAssertEqual(url?.host, "github.com")
        XCTAssertEqual(url?.pathAndQuery, "/andreyvit/automation/pull/12?tab=files#diff")
    }

    func testSplitKeepsPortDropsCredentialsAndBareSlash() {
        XCTAssertEqual(ClipboardRowFormatting.splitURL("http://localhost:8080/api")?.host, "localhost:8080")
        XCTAssertEqual(ClipboardRowFormatting.splitURL("https://user:secret@example.com/x")?.host, "example.com")
        let root = ClipboardRowFormatting.splitURL("  https://example.com/\n")
        XCTAssertEqual(root?.host, "example.com")
        XCTAssertEqual(root?.pathAndQuery, "")
        XCTAssertEqual(ClipboardRowFormatting.splitURL("https://example.com?q=1")?.pathAndQuery, "?q=1")
    }

    func testSplitRejectsNonURLs() {
        XCTAssertNil(ClipboardRowFormatting.splitURL("see https://example.com"))
        XCTAssertNil(ClipboardRowFormatting.splitURL("ftp://example.com/file"))
        XCTAssertNil(ClipboardRowFormatting.splitURL("example.com/path"))
        XCTAssertNil(ClipboardRowFormatting.splitURL("https://a.com\nhttps://b.com"))
        XCTAssertNil(ClipboardRowFormatting.splitURL(""))
    }

    // MARK: Truncation

    func testMiddleTruncationKeepsBothEnds() {
        let token = "sk-ant-api03-" + String(repeating: "x", count: 80) + "-TAIL42"
        let short = ClipboardRowFormatting.middleTruncate(token, maxChars: 30)
        XCTAssertEqual(short.count, 30)
        XCTAssertTrue(short.hasPrefix("sk-ant-api03"))
        XCTAssertTrue(short.hasSuffix("TAIL42"))
        XCTAssertTrue(short.contains("…"))
    }

    func testMiddleTruncationKeepsSixAtEachEndAndLeavesShortText() {
        XCTAssertEqual(ClipboardRowFormatting.middleTruncate("short", maxChars: 3), "short")
        XCTAssertEqual(ClipboardRowFormatting.middleTruncate("abcdefghij", maxChars: 10), "abcdefghij")
        let tiny = ClipboardRowFormatting.middleTruncate("ABCDEFghijklmnopqrstUVWXYZ", maxChars: 4)
        XCTAssertEqual(tiny, "ABCDEF…UVWXYZ")
    }

    func testRowContentShapes() {
        XCTAssertEqual(ClipboardRowFormatting.rowContent(preview: "https://example.com/a", byteCount: 21),
                       .url(host: "example.com", pathAndQuery: "/a"))
        let token = String(repeating: "ab12", count: 50)
        guard case .token(let shown) = ClipboardRowFormatting.rowContent(preview: token, byteCount: token.utf8.count) else {
            return XCTFail("expected a token row")
        }
        XCTAssertEqual(shown.count, ClipboardRowFormatting.tokenMaxCharacters)
        // A token cut off by the 600-character stored preview must not pretend to know its end.
        XCTAssertEqual(ClipboardRowFormatting.rowContent(preview: token, byteCount: 100_000), .text(token))
        XCTAssertEqual(ClipboardRowFormatting.rowContent(preview: "Hello there\nfriend", byteCount: 18),
                       .text("Hello there\nfriend"))
        XCTAssertEqual(ClipboardRowFormatting.rowContent(preview: "\tlet x = 1", byteCount: 10), .text("  let x = 1"))
    }

    // MARK: Preview cap

    func testPreviewCapsAt200Lines() {
        let text = (1...500).map { "line \($0)" }.joined(separator: "\n")
        let bounded = ClipboardRowFormatting.boundedPreviewText(text)
        XCTAssertTrue(bounded.isTruncated)
        XCTAssertEqual(bounded.totalLines, 500)
        XCTAssertEqual(bounded.shownLines, 200)
        XCTAssertEqual(bounded.text.split(separator: "\n").last, "line 200")
        XCTAssertEqual(ClipboardRowFormatting.truncationNote(bounded),
                       "Showing first 200 of 500 lines · full text pastes intact")
    }

    func testPreviewCountsCRLFAsOneBreakAndKeepsShortTextWhole() {
        let crlf = (1...300).map { "r\($0)" }.joined(separator: "\r\n")
        let bounded = ClipboardRowFormatting.boundedPreviewText(crlf)
        XCTAssertEqual(bounded.shownLines, 200)
        XCTAssertEqual(bounded.totalLines, 300)

        let exact = (1...200).map { "x\($0)" }.joined(separator: "\n") + "\n"
        let whole = ClipboardRowFormatting.boundedPreviewText(exact)
        XCTAssertFalse(whole.isTruncated)
        XCTAssertEqual(whole.text, exact)
        XCTAssertNil(ClipboardRowFormatting.truncationNote(whole))
    }

    func testPreviewCapsOneGiantLineByCharacters() {
        let giant = String(repeating: "a", count: 50_000)
        let bounded = ClipboardRowFormatting.boundedPreviewText(giant, maxCharacters: 1000)
        XCTAssertTrue(bounded.isTruncated)
        XCTAssertEqual(bounded.text.count, 1000)
        XCTAssertEqual(ClipboardRowFormatting.truncationNote(bounded),
                       "Showing the first 1,000 characters · full text pastes intact")
    }

    // MARK: Time and fonts

    func testRelativeTime() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let now = Date(timeIntervalSince1970: 1_797_500_000) // 2026-12-17 09:33 UTC
        func ago(_ seconds: TimeInterval) -> String {
            ClipboardRowFormatting.relativeTime(now.addingTimeInterval(-seconds), now: now, calendar: calendar)
        }
        XCTAssertEqual(ago(10), "now")
        XCTAssertEqual(ago(125), "2m")
        XCTAssertEqual(ago(3700), "1h")
        XCTAssertEqual(ago(86_400), "Yesterday")
        XCTAssertEqual(ago(3 * 86_400), "Dec 14")
        XCTAssertEqual(ago(400 * 86_400), "Nov 12, 2025")
    }

    func testMonospaceForCodeAndTokensProseOtherwise() {
        for code in ["https://example.com/x", "SELECT id FROM clips WHERE seq > 3", "git push origin main",
                     "{\"a\": 1, \"b\": [2]}", "~/Developer/andreyvit/automation", "a1b2c3d4e5f6a7b8c9d0",
                     "func paste() {\n    board.clear()\n}"] {
            XCTAssertTrue(ClipboardRowFormatting.prefersMonospace(code), code)
        }
        for prose in ["Hello", "привет", "Let's meet tomorrow at the cafe near the park.",
                      "Сегодня отличный день, пойдём гулять?\nВозьми зонт."] {
            XCTAssertFalse(ClipboardRowFormatting.prefersMonospace(prose), prose)
        }
    }

    func testPasteAllJoinsWithoutDoublingBreaks() {
        XCTAssertEqual(ClipboardRowFormatting.joinForPasteAll(["a", "b\n", "c"]), "a\nb\nc")
        XCTAssertEqual(ClipboardRowFormatting.joinForPasteAll(["only"]), "only")
        XCTAssertEqual(ClipboardRowFormatting.joinForPasteAll([]), "")
    }

    // MARK: Selection

    func testShiftRangeOrderAndReverse() {
        var selection = ClipboardSelection()
        selection.move(by: 1, extend: false, itemCount: 10)
        XCTAssertFalse(selection.isMulti)
        XCTAssertEqual(selection.prefixOrder, [1, 0])
        selection.move(by: 2, extend: true, itemCount: 10)
        XCTAssertEqual(selection.range, 1...3)
        XCTAssertEqual(selection.count, 3)
        // Oldest (largest index) pastes first.
        XCTAssertEqual(selection.stackOrder, [3, 2, 1])
        XCTAssertEqual(selection.order(of: 3), 1)
        XCTAssertNil(selection.order(of: 0))
        selection.toggleReverse()
        XCTAssertEqual(selection.stackOrder, [1, 2, 3])
        selection.move(by: 1, extend: false, itemCount: 10)
        XCTAssertFalse(selection.isMulti)
        XCTAssertFalse(selection.reversed)
        XCTAssertEqual(selection.cursor, 4)
    }

    func testSelectionClampsAndShiftClickExtends() {
        var selection = ClipboardSelection()
        selection.move(by: -5, extend: false, itemCount: 3)
        XCTAssertEqual(selection.cursor, 0)
        selection.move(by: 50, extend: false, itemCount: 3)
        XCTAssertEqual(selection.cursor, 2)
        selection.extend(to: 0)
        XCTAssertEqual(selection.range, 0...2)
        selection.clamp(itemCount: 1)
        XCTAssertFalse(selection.isMulti)
        XCTAssertEqual(selection.cursor, 0)
    }

    func testDoubleDeleteWithinTwoSeconds() {
        let hash = Data([1, 2, 3])
        let other = Data([9])
        let start = Date(timeIntervalSince1970: 1000)
        var arm = ClipboardDeleteArm()
        XCTAssertFalse(arm.press(hash, now: start))
        XCTAssertTrue(arm.isArmed(hash, now: start.addingTimeInterval(1.9)))
        XCTAssertFalse(arm.isArmed(other, now: start))
        XCTAssertTrue(arm.press(hash, now: start.addingTimeInterval(1.5)))
        XCTAssertFalse(arm.isArmed(hash, now: start.addingTimeInterval(1.6)))

        // Too slow: the second press only re-arms.
        XCTAssertFalse(arm.press(hash, now: start))
        XCTAssertFalse(arm.press(hash, now: start.addingTimeInterval(2.5)))
        XCTAssertTrue(arm.press(hash, now: start.addingTimeInterval(3)))
    }

    // MARK: Keys

    func testClipboardKeyCommands() {
        func command(_ code: UInt16, _ flags: NSEvent.ModifierFlags = []) -> ClipboardKeyCommand? {
            ClipboardKeyCommand.from(keyCode: code, flags: flags)
        }
        XCTAssertEqual(command(126, [.function, .numericPad]), .up)
        XCTAssertEqual(command(125, [.shift, .function, .numericPad]), .extendDown)
        XCTAssertEqual(command(36), .paste)
        XCTAssertEqual(command(76), .paste)
        XCTAssertEqual(command(36, .command), .stackFromHere)
        XCTAssertEqual(command(36, [.command, .shift]), .pasteAll)
        XCTAssertEqual(command(36, .option), .pasteAll)
        XCTAssertEqual(command(48), .reverse)
        XCTAssertEqual(command(51, .control), .delete)
        XCTAssertNil(command(51))
        XCTAssertEqual(command(53), .close)
        XCTAssertEqual(command(8, [.command, .capsLock]), .copy)
        XCTAssertNil(command(8, [.command, .shift]))
        XCTAssertNil(command(0))
    }

    func testTabLetterShortcuts() {
        XCTAssertEqual(AtlasTopic.allCases.map(\.rawValue), ["Controls", "Snippets", "Dictation", "Recordings", "Clipboard"])
        XCTAssertEqual(AtlasTopic.allCases.map(\.letterShortcut), ["K", "S", "D", "R", "B"])
        XCTAssertEqual(AtlasTopic(commandKeyCode: 40), .controls)
        XCTAssertEqual(AtlasTopic(commandKeyCode: 11), .clipboard)
        XCTAssertEqual(AtlasTopic(commandKeyCode: 23), .clipboard)
        XCTAssertNil(AtlasTopic(commandKeyCode: 0))
    }

    func testPanelSizesStayOverlaySizedOnClipboard() {
        let screen = NSSize(width: 2560, height: 1440)
        XCTAssertEqual(AtlasPanelMode.clipboard.size(saved: nil, visible: screen), NSSize(width: 680, height: 640))
        XCTAssertEqual(AtlasPanelMode.clipboard.size(saved: NSSize(width: 2400, height: 1400), visible: screen),
                       NSSize(width: 920, height: 760))
        XCTAssertEqual(AtlasPanelMode.clipboard.size(saved: NSSize(width: 100, height: 100), visible: screen),
                       NSSize(width: 520, height: 440))
        XCTAssertEqual(AtlasPanelMode.workspace.size(saved: nil, visible: NSSize(width: 1000, height: 700)),
                       NSSize(width: 1000, height: 700))
    }

    // MARK: Global keys

    func testGlobalClipboardShortcuts() {
        XCTAssertTrue(Keyboard.opensClipboard(9, .maskControl))
        XCTAssertTrue(Keyboard.opensClipboard(9, [.maskControl, .maskNonCoalesced]))
        XCTAssertFalse(Keyboard.opensClipboard(9, [.maskControl, .maskShift]))
        XCTAssertFalse(Keyboard.opensClipboard(9, [.maskControl, .maskCommand]))
        XCTAssertFalse(Keyboard.opensClipboard(8, .maskControl))
        XCTAssertTrue(Keyboard.pastesPrevious(9, [.maskControl, .maskShift]))
        XCTAssertFalse(Keyboard.pastesPrevious(9, .maskControl))
        XCTAssertFalse(Keyboard.pastesPrevious(9, [.maskControl, .maskShift, .maskCommand]))
        XCTAssertTrue(Keyboard.togglesBoard(44, [.maskControl, .maskAlternate, .maskCommand]))
        XCTAssertFalse(Keyboard.togglesBoard(44, [.maskControl, .maskCommand]))
    }

    func testClipboardShortcutsInCatalog() {
        let card = ShortcutCatalog.sections.first { $0.title == "Clipboard" }
        XCTAssertEqual(card?.rows.map(\.keys), ["⌃V", "⌃⇧V", "⌃⌥⌘/"])
        XCTAssertEqual(card?.rows.map(\.name), ["Clipboard history", "Paste previous item", "Show or hide Automation"])
        XCTAssertEqual(card?.topic, .controls)
        XCTAssertEqual(ShortcutCatalog.clipboardKeys, "⌃V")
        XCTAssertEqual(ShortcutCatalog.pastePreviousKeys, "⌃⇧V")
        XCTAssertEqual(ShortcutCatalog.toggleBoardKeys, "⌃⌥⌘/")
        // The Recording card keeps its home topic but shows on Controls.
        let recording = ShortcutCatalog.sections.first { $0.title == "Recording" }!
        XCTAssertTrue(AtlasTopic.controls.shows(recording))
        XCTAssertFalse(AtlasTopic.dictation.shows(recording))
    }
}
