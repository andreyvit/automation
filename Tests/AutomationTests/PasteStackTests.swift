import AppKit
import Carbon.HIToolbox
import XCTest
@testable import Automation

final class PasteStackTests: XCTestCase {
    private final class Target: PasteboardTarget {
        var pastes = 0
        func isStillCurrent() -> Bool { true }
        func postKey(_ code: Int, flags: CGEventFlags) -> Bool {
            XCTAssertEqual(code, kVK_ANSI_V)
            XCTAssertEqual(flags, .maskCommand)
            pastes += 1
            return true
        }
    }

    @MainActor private func stack(_ f: ClipboardFixture) -> PasteStackController {
        PasteStackController(store: f.store, coordinator: f.coordinator, monitor: f.monitor, showHUD: false)
    }

    private func clips(_ store: ClipboardStore) throws -> [ClipboardClip] {
        for text in ["one\n", "two", "three"] {
            try store.recordCopy(text: text, sourceBundleID: nil, sourceAppName: nil)
        }
        return try store.prefixStack(throughSeq: 1)
    }

    @MainActor func testPrefixAdvanceUndoJumpAndExternalCopy() async throws {
        let f = try ClipboardFixture()
        defer { f.close() }
        let stack = stack(f)
        let clips = try clips(f.store)
        stack.startStack(fromOldestSeq: clips[0].summary.id, target: nil)
        try await f.waitFor { stack.isActive }
        XCTAssertEqual(stack.items.map(\.body), clips.map(\.body))
        XCTAssertEqual(stack.nextIndex, 0)
        XCTAssertEqual(f.board.string(forType: .string), "one\n")
        stack.observeUserPasteKeystroke()
        stack.observeUserPasteKeystroke()
        XCTAssertEqual(f.board.string(forType: .string), "one\n")
        try await f.waitFor { stack.nextIndex == 1 }
        XCTAssertEqual(f.board.string(forType: .string), "two")
        stack.stepBack()
        XCTAssertEqual(stack.nextIndex, 0)
        XCTAssertEqual(f.board.string(forType: .string), "one\n")
        stack.observeUserPasteKeystroke()
        stack.jumpTo(index: 200)
        try await Task.sleep(for: .milliseconds(220))
        XCTAssertEqual(stack.nextIndex, 2)
        XCTAssertFalse(stack.isDoneFlash)
        XCTAssertEqual(f.board.string(forType: .string), "three")
        XCTAssertTrue(f.coordinator.isOwnedGeneration(f.board.changeCount))
        stack.handleExternalCopy()
        XCTAssertFalse(stack.isActive)
        XCTAssertEqual(f.board.string(forType: .string), "three")
        let rows = try await f.store.recent()
        XCTAssertEqual(rows.map(\.id), clips.reversed().map(\.summary.id))
    }

    @MainActor func testNewCopyDuringAdvanceSurvivesEvenBeforeMonitorSeesIt() async throws {
        let f = try ClipboardFixture()
        defer { f.close() }
        let stack = stack(f)
        stack.startStack(clips: try clips(f.store), target: nil)
        stack.observeUserPasteKeystroke()
        f.copy("new external copy")
        try await f.waitFor { !stack.isActive }
        XCTAssertEqual(f.board.string(forType: .string), "new external copy")
    }

    @MainActor func testFirstPasteSettlesBeforeArmingSecondAndDismissCancelsIt() async throws {
        let f = try ClipboardFixture()
        defer { f.close() }
        let stack = stack(f)
        let target = Target()
        let clips = try clips(f.store)
        stack.begin(clips, into: target)
        XCTAssertEqual(target.pastes, 1)
        XCTAssertEqual(f.board.string(forType: .string), "one\n")
        stack.observeUserPasteKeystroke()
        try await f.waitFor { stack.nextIndex == 1 }
        XCTAssertEqual(f.board.string(forType: .string), "two")
        stack.begin(clips, into: target)
        stack.dismiss()
        try await f.waitFor { !f.coordinator.isBusy }
        XCTAssertFalse(stack.isActive)
        XCTAssertEqual(f.board.string(forType: .string), "one\n")
    }

    @MainActor func testSinglePasteBumpsWithoutStartingStack() async throws {
        let f = try ClipboardFixture()
        defer { f.close() }
        let stack = stack(f)
        let target = Target()
        let clips = try clips(f.store)
        stack.begin([clips[1]], into: target)
        XCTAssertFalse(stack.isActive)
        XCTAssertEqual(target.pastes, 1)
        XCTAssertEqual(f.board.string(forType: .string), "two")
        try await f.waitFor { f.monitor.revision == 1 }
        let rows = try await f.store.recent()
        XCTAssertEqual(rows.map(\.preview), ["two", "three", "one"])
    }

    @MainActor func testDeleteRebasesThenReloadsOnlyWhenCurrentIsRemoved() throws {
        let f = try ClipboardFixture()
        defer { f.close() }
        let stack = stack(f)
        let clips = try clips(f.store)
        stack.startStack(clips: clips, target: nil)
        stack.jumpTo(index: 1)
        let count = f.board.changeCount
        stack.handleClipDeleted(clips[0].summary.contentHash)
        XCTAssertEqual(stack.nextIndex, 0)
        XCTAssertEqual(f.board.changeCount, count)
        stack.handleClipDeleted(clips[1].summary.contentHash)
        XCTAssertEqual(stack.nextIndex, 0)
        XCTAssertEqual(f.board.string(forType: .string), "three")
        stack.handleClipDeleted(clips[2].summary.contentHash)
        XCTAssertFalse(stack.isActive)
    }

    @MainActor func testUndoCancelsDoneFlashAndLeavesLastItemArmed() async throws {
        let f = try ClipboardFixture()
        defer { f.close() }
        let stack = stack(f)
        stack.startStack(clips: try clips(f.store), target: nil)
        stack.jumpTo(index: 2)
        let count = f.board.changeCount
        stack.observeUserPasteKeystroke()
        try await f.waitFor { stack.isDoneFlash }
        XCTAssertEqual(stack.nextIndex, 3)
        XCTAssertEqual(f.board.changeCount, count)
        stack.stepBack()
        XCTAssertEqual(stack.nextIndex, 2)
        XCTAssertFalse(stack.isDoneFlash)
        XCTAssertEqual(f.board.string(forType: .string), "three")
        try await Task.sleep(for: .milliseconds(4150))
        XCTAssertTrue(stack.isActive)
        stack.dismiss()
    }

    @MainActor func testConcealedCopyDisarmsWithoutSaving() throws {
        let f = try ClipboardFixture()
        defer { f.close() }
        let stack = stack(f)
        stack.startStack(clips: try clips(f.store), target: nil)
        let item = NSPasteboardItem()
        XCTAssertTrue(item.setString("concealed", forType: .string))
        XCTAssertTrue(item.setData(Data(), forType: .init("org.nspasteboard.ConcealedType")))
        f.board.clearContents()
        XCTAssertTrue(f.board.writeObjects([item]))
        f.monitor.checkNow()
        XCTAssertFalse(stack.isActive)
        XCTAssertEqual(f.board.string(forType: .string), "concealed")
        XCTAssertEqual(f.monitor.revision, 0)
    }

    @MainActor func testPastePreviousIncludesCopyBeforeScheduledCheck() async throws {
        let f = try ClipboardFixture()
        defer { f.close() }
        let stack = stack(f)
        let target = Target()
        _ = try clips(f.store)
        f.monitor.onExternalCopyCaptured = { [weak stack] _ in stack?.handleExternalCopy() }
        f.copy("four")
        stack.pastePreviousItem(into: target)
        try await f.waitFor { f.monitor.revision == 2 }
        XCTAssertEqual(target.pastes, 1)
        XCTAssertEqual(f.board.string(forType: .string), "three")
        let rows = try await f.store.recent()
        XCTAssertEqual(rows.map(\.preview), ["three", "four", "two", "one"])
    }

    @MainActor func testPendingPreflightCaptureDoesNotDisarmNewStack() async throws {
        let f = try ClipboardFixture()
        defer { f.close() }
        let stack = stack(f)
        let clips = try clips(f.store)
        f.monitor.onExternalCopyCaptured = { [weak stack] _ in stack?.handleExternalCopy() }
        f.monitor.start()
        f.copy("before stack")
        stack.startStack(clips: clips, target: nil)
        try await f.waitFor { f.monitor.revision == 1 }
        XCTAssertTrue(stack.isActive)
        f.copy("after stack")
        f.monitor.checkNow()
        try await f.waitFor { !stack.isActive }
        XCTAssertEqual(f.board.string(forType: .string), "after stack")
    }
}
