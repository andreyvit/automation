import Foundation
import XCTest
@testable import AutomationMobileCore

final class PhotoOutboxTests: XCTestCase {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let date = Date(timeIntervalSinceReferenceDate: 123456789.125)
    private let bytes = Data([0xff, 0xd8, 0, 0x81, 0, 0xff, 0xd9])

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
    }

    func testRestartKeepsExactPayloadAndFIFOAcrossClockChanges() async throws {
        let store = PhotoOutbox(directory: directory)
        let a = try await store.enqueue(scope: "A", botID: "one", threadID: "t'1", jpeg: bytes, createdAt: date)
        let b = try await store.enqueue(scope: "A", botID: "two", threadID: "t2", jpeg: bytes, createdAt: .distantPast)
        XCTAssertNotEqual(a.messageID, b.messageID)
        XCTAssertNotEqual(a.commandID, b.commandID)
        XCTAssertEqual(a.wrappedText, VoicePromptBuilder.wrapUserMessage("Photo attached.", now: date))
        XCTAssertEqual(a.turn().userMessageId, a.messageID)
        XCTAssertEqual(a.turn().createdAt, date)
        XCTAssertEqual(a.turn().botId, "one")
        XCTAssertEqual(a.turn().fullText, PhotoOutbox.Item.label)
        let reopened = PhotoOutbox(directory: directory)
        let items = try await reopened.items(scope: "A")
        XCTAssertEqual(items, [a, b])
        let data = try await reopened.jpeg(for: XCTUnwrap(items.first))
        XCTAssertTrue(data == bytes)
        let attributes = try FileManager.default.attributesOfItem(atPath: directory.path)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o700)
    }

    func testRetryAndFailureSurviveRestartWithoutRevivingAcknowledgedItems() async throws {
        let store = PhotoOutbox(directory: directory)
        let item = try await store.enqueue(scope: "A", botID: "one", threadID: "thread", jpeg: bytes, createdAt: date)
        try await store.setRetryAfter(date, for: item)
        try await store.setFailed(true, for: item)
        let reopened = PhotoOutbox(directory: directory)
        let rows = try await reopened.items(scope: "A")
        let saved = try XCTUnwrap(rows.first)
        XCTAssertTrue(saved.failed)
        XCTAssertEqual(saved.retryAfter, date)
        try await reopened.setFailed(false, for: saved)
        try await reopened.setRetryAfter(nil, for: saved)
        let pending = try await store.items(scope: "A")
        XCTAssertEqual(pending, [item])
        try await store.remove(item)
        try await reopened.remove(saved)
        try await reopened.setFailed(true, for: saved)
        try await reopened.setRetryAfter(date, for: saved)
        let remaining = try await store.items(scope: "A")
        XCTAssertTrue(remaining.isEmpty)
        do {
            _ = try await store.jpeg(for: saved)
            XCTFail("An acknowledged photo must no longer be readable")
        } catch {}
    }

    func testScopeAndRouteIsolation() async throws {
        let store = PhotoOutbox(directory: directory)
        let a = try await store.enqueue(scope: "A", botID: "one", threadID: "t", jpeg: bytes, createdAt: date)
        let b = try await store.enqueue(scope: "B", botID: "one", threadID: "t", jpeg: bytes, createdAt: date)
        for (scope, bot, thread) in [("B", "one", "t"), ("A", "two", "t"), ("A", "one", "new")] {
            let wrong = PhotoOutbox.Item(scope: scope, botID: bot, threadID: thread, commandID: a.commandID,
                messageID: a.messageID, wrappedText: a.wrappedText, createdAt: date, failed: false, retryAfter: nil)
            try await store.remove(wrong)
            try await store.setFailed(true, for: wrong)
            do {
                _ = try await store.jpeg(for: wrong)
                XCTFail("Mismatched destination returned image data")
            } catch {}
        }
        let first = try await store.items(scope: "A")
        XCTAssertEqual(first, [a])
        try await store.clear(scope: "A")
        let cleared = try await store.items(scope: "A")
        let other = try await store.items(scope: "B")
        XCTAssertTrue(cleared.isEmpty)
        XCTAssertEqual(other, [b])
    }

    func testConcurrentWritersCannotLoseOrMixPhotos() async throws {
        let stores = [PhotoOutbox(directory: directory), PhotoOutbox(directory: directory)]
        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 0..<24 {
                group.addTask {
                    _ = try await stores[i % 2].enqueue(scope: "A", botID: String(i), threadID: "t",
                        jpeg: Data([UInt8(i)]), createdAt: .distantPast)
                }
            }
            try await group.waitForAll()
        }
        let rows = try await stores[0].items(scope: "A")
        XCTAssertEqual(Set(rows.map(\.messageID)).count, 24)
        XCTAssertEqual(Set(rows.map(\.commandID)).count, 24)
        for row in rows {
            let data = try await stores[1].jpeg(for: row)
            XCTAssertTrue(data == Data([try XCTUnwrap(UInt8(row.botID))]))
        }
    }

    func testUnavailableStorageDoesNotConfirmOrOverwrite() async throws {
        let sentinel = Data([1, 2, 3])
        try sentinel.write(to: directory)
        let store = PhotoOutbox(directory: directory)
        do {
            _ = try await store.enqueue(scope: "A", botID: "b", threadID: "t", jpeg: bytes, createdAt: date)
            XCTFail("Confirmed without durable storage")
        } catch {}
        XCTAssertEqual(try Data(contentsOf: directory), sentinel)
    }

    func testMaximumSizeAndBackupExclusion() async throws {
        let data = Data(repeating: 0x81, count: 4 * 1024 * 1024)
        let store = PhotoOutbox(directory: directory)
        let item = try await store.enqueue(scope: "A", botID: "b", threadID: "t", jpeg: data, createdAt: date)
        let copy = try await PhotoOutbox(directory: directory).jpeg(for: item)
        XCTAssertTrue(copy == data)
        let values = try directory.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(values.isExcludedFromBackup, true)
    }

    func testRejectedInputLeavesNoPendingMessage() async throws {
        let store = PhotoOutbox(directory: directory)
        for data in [Data(), Data(count: 4 * 1024 * 1024 + 1)] {
            do {
                _ = try await store.enqueue(scope: "A", botID: "b", threadID: "t", jpeg: data, createdAt: date)
                XCTFail("Expected invalid image")
            } catch PhotoSendError.invalidImage {}
        }
        let rows = try await store.items(scope: "A")
        XCTAssertTrue(rows.isEmpty)
    }
}
