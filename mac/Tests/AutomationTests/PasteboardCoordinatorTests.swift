import AppKit
import Carbon.HIToolbox
import XCTest
@testable import Automation

final class PasteboardCoordinatorTests: XCTestCase {
    private final class Target: PasteboardTarget {
        var current = true
        var keys: [Int] = []

        func isStillCurrent() -> Bool { current }

        func postKey(_ code: Int, flags: CGEventFlags) -> Bool {
            XCTAssertEqual(flags, code == kVK_ANSI_V ? .maskCommand : [])
            keys.append(code)
            return true
        }
    }

    private let transient = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")

    @MainActor func testPreflightSeesPreviousCopyAndOnlyInternalWritesAreOwned() {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let clipboard = PasteboardCoordinator(board: board)
        board.clearContents()
        XCTAssertTrue(board.setString("external", forType: .string))
        let original = board.changeCount
        var seen: [String?] = []
        clipboard.preflightCaptureHandler = {
            XCTAssertTrue(Thread.isMainThread)
            seen.append(board.string(forType: .string))
        }

        XCTAssertTrue(clipboard.copyPlainText("stack", recordInHistory: false))
        let stack = board.changeCount
        XCTAssertTrue(clipboard.copyPlainText("explicit"))
        XCTAssertEqual(seen, ["external", "stack"])
        XCTAssertEqual(board.string(forType: .string), "explicit")
        XCTAssertFalse(clipboard.isOwnedGeneration(original))
        XCTAssertTrue(clipboard.isOwnedGeneration(stack))
        XCTAssertFalse(clipboard.isOwnedGeneration(board.changeCount))

        clipboard.preflightCaptureHandler = nil
        for i in 0..<64 { XCTAssertTrue(clipboard.copyPlainText(String(i), recordInHistory: false)) }
        XCTAssertFalse(clipboard.isOwnedGeneration(stack))
        XCTAssertTrue(clipboard.isOwnedGeneration(board.changeCount))
    }

    @MainActor func testDictationRestoresAllItemsAndTypesAfterReturn() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let clipboard = PasteboardCoordinator(board: board)
        let target = Target()
        let custom = NSPasteboard.PasteboardType("com.example.binary")
        let first = NSPasteboardItem(), second = NSPasteboardItem()
        XCTAssertTrue(first.setString("one", forType: .string))
        XCTAssertTrue(first.setData(Data([0, 255, 1]), forType: custom))
        XCTAssertTrue(second.setString("two", forType: .string))
        board.clearContents()
        XCTAssertTrue(board.writeObjects([first, second]))
        let original = board.changeCount
        var seen: [Int] = []
        clipboard.preflightCaptureHandler = { seen.append(board.changeCount) }

        let done = expectation(description: "restored")
        clipboard.pasteTransient(into: target, send: true, prepare: { "speech" }) { success in
            XCTAssertTrue(success)
            XCTAssertFalse(clipboard.isBusy)
            done.fulfill()
        }
        let temporary = board.changeCount
        XCTAssertTrue(clipboard.isOwnedGeneration(temporary))
        XCTAssertEqual(board.string(forType: .string), "speech")
        XCTAssertTrue(board.types?.contains(transient) == true)
        XCTAssertEqual(target.keys, [kVK_ANSI_V])
        XCTAssertTrue(clipboard.isBusy)
        XCTAssertFalse(clipboard.copyPlainText("stack", recordInHistory: false))
        wait(for: [done], timeout: 2)

        XCTAssertEqual(target.keys, [kVK_ANSI_V, kVK_Return])
        XCTAssertEqual(seen, [original, temporary])
        XCTAssertNotEqual(board.changeCount, temporary)
        XCTAssertTrue(clipboard.isOwnedGeneration(board.changeCount))
        let items = try XCTUnwrap(board.pasteboardItems)
        XCTAssertEqual(items.map { $0.string(forType: .string) }, ["one", "two"])
        XCTAssertEqual(items.first?.data(forType: custom), Data([0, 255, 1]))
        XCTAssertFalse(board.types?.contains(transient) == true)
    }

    @MainActor func testExternalCopyCancelsReturnAndRestore() {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let clipboard = PasteboardCoordinator(board: board)
        let target = Target()
        XCTAssertTrue(clipboard.copyPlainText("original"))
        let done = expectation(description: "cancelled")
        clipboard.pasteTransient(into: target, send: true, prepare: { "speech" }) { success in
            XCTAssertFalse(success)
            done.fulfill()
        }
        board.clearContents()
        XCTAssertTrue(board.setString("new copy", forType: .string))
        let external = board.changeCount
        wait(for: [done], timeout: 2)

        XCTAssertFalse(clipboard.isBusy)
        XCTAssertEqual(target.keys, [kVK_ANSI_V])
        XCTAssertEqual(board.changeCount, external)
        XCTAssertFalse(clipboard.isOwnedGeneration(external))
        XCTAssertEqual(board.string(forType: .string), "new copy")
    }

    @MainActor func testPickerAndCopyDuringPreparationBlockDictation() {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let clipboard = PasteboardCoordinator(board: board)
        let target = Target()
        XCTAssertTrue(clipboard.copyPlainText("original"))
        clipboard.isPickerBlockingAutoPaste = { true }
        clipboard.pasteTransient(into: target, send: false, prepare: { XCTFail(); return "speech" }) {
            XCTAssertFalse($0)
        }
        clipboard.isPickerBlockingAutoPaste = { false }
        clipboard.pasteTransient(into: target, send: false, prepare: {
            board.clearContents()
            XCTAssertTrue(board.setString("new copy", forType: .string))
            return "speech"
        }) { XCTAssertFalse($0) }
        XCTAssertEqual(board.string(forType: .string), "new copy")
        XCTAssertFalse(clipboard.isBusy)
        XCTAssertTrue(target.keys.isEmpty)
    }

    @MainActor func testVerbatimPasteHoldsGateThenLeavesPlainTextOnClipboard() {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let clipboard = PasteboardCoordinator(board: board)
        let target = Target()
        let text = "  The original\n"
        XCTAssertTrue(clipboard.copyPlainText("original"))
        target.current = false
        clipboard.pasteVerbatim(text, into: target) { XCTAssertFalse($0) }
        XCTAssertEqual(board.string(forType: .string), "original")

        target.current = true
        let done = expectation(description: "settled")
        clipboard.pasteVerbatim(text, into: target, settleDelay: 0) { success in
            XCTAssertTrue(success)
            XCTAssertFalse(clipboard.isBusy)
            done.fulfill()
        }
        XCTAssertTrue(clipboard.isBusy)
        clipboard.pasteTransient(into: target, send: false, prepare: { XCTFail(); return "speech" }) {
            XCTAssertFalse($0)
        }
        wait(for: [done], timeout: 2)
        XCTAssertEqual(target.keys, [kVK_ANSI_V])
        XCTAssertEqual(board.string(forType: .string), text)
        XCTAssertFalse(board.types?.contains(transient) == true)
        XCTAssertTrue(clipboard.isOwnedGeneration(board.changeCount))
    }
}
