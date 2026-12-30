import Foundation
import XCTest
@testable import AutomationMobileCore

final class VoiceOutboxTests: XCTestCase {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
    }

    private func store(server: String = "server", installation: String = "phone") -> VoiceDraftStore {
        VoiceDraftStore(directory: directory, server: server, installation: installation)
    }

    private func bot(_ id: String = "bot", environment: String = "env", thread: String = "thread",
                     route: String? = "route") -> BotProfile {
        BotProfile(id: id, name: id, threadId: thread, environmentId: environment, voiceId: "voice",
                   accentHex: "ffffff", turnPolicy: .patient, pinned: false, routeId: route)
    }

    private func item(_ id: Int, text: String = "hello") -> VoiceOutboxItem {
        VoiceOutboxItem(commandId: "cmd-\(id)", messageId: "msg-\(id)", text: text,
                        wrappedText: "<voice_context>Note</voice_context>\n" + text, routeId: "route",
                        createdAt: Date(timeIntervalSinceReferenceDate: 123456789.125 - Double(id)))
    }

    func testRestartKeepsExactLongTranscriptAndFrozenHeader() throws {
        let text = (1...5297).map { "Слово\($0)👩🏽‍💻e\u{301}零" }.joined(separator: " \n") + "\0!"
        let send = item(1, text: text)
        try store().save(text, for: bot())
        try store().saveOutbox([send], for: bot(), clearingDraft: true)
        let reopened = store()
        XCTAssertEqual(try reopened.load(bot()), "")
        let items = try reopened.loadOutbox(bot())
        XCTAssertEqual(items, [send])
        let saved = try XCTUnwrap(items.first)
        XCTAssertTrue(saved.text.utf8.elementsEqual(text.utf8))
        XCTAssertTrue(saved.wrappedText.utf8.elementsEqual(send.wrappedText.utf8))
        let attributes = try FileManager.default.attributesOfItem(atPath: directory.path)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o700)
        XCTAssertEqual(try directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
    }

    func testAcceptancePreservesNextDraftAndQuestion() throws {
        let first = item(1), second = item(2)
        try store().saveOutbox([first, second], for: bot())
        try store().save("next", for: bot(), requestId: "question")
        XCTAssertEqual(try store().loadOutbox(bot()), [first, second])
        var failed = second
        failed.failure = "Unavailable"
        failed.retryable = false
        failed.rejectionCount = 3
        XCTAssertTrue(failed.sameSubmission(as: second))
        try store().saveOutbox([failed], for: bot())
        XCTAssertEqual(try store().loadOutbox(bot()), [failed])
        try store().saveOutbox([], for: bot())
        XCTAssertTrue(try store().loadOutbox(bot()).isEmpty)
        let draft = try store().loadDraft(bot())
        XCTAssertEqual(draft.text, "next")
        XCTAssertEqual(draft.requestId, "question")
        try store().save("", for: bot())
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }

    func testScopeAndRoute() throws {
        try store().saveOutbox([item(1)], for: bot())
        XCTAssertTrue(try store(server: "other").loadOutbox(bot()).isEmpty)
        XCTAssertTrue(try store(installation: "other").loadOutbox(bot()).isEmpty)
        for other in [bot("other"), bot(environment: "other"), bot(thread: "other")] {
            XCTAssertTrue(try store().loadOutbox(other).isEmpty)
        }
        XCTAssertEqual(try store().loadOutbox(bot(route: "replacement")), [item(1)])
    }

    func testDuplicateIDsCannotReplaceSendOrClearDraft() throws {
        let first = item(1)
        try store().saveOutbox([first], for: bot())
        try store().save("new thought", for: bot())
        let duplicateCommand = VoiceOutboxItem(commandId: first.commandId, messageId: "new",
            text: "changed", wrappedText: "changed", routeId: "route", createdAt: first.createdAt)
        let duplicateMessage = VoiceOutboxItem(commandId: "new", messageId: first.messageId,
            text: "changed", wrappedText: "changed", routeId: "route", createdAt: first.createdAt)
        for duplicate in [first, duplicateCommand, duplicateMessage] {
            XCTAssertThrowsError(try store().saveOutbox([first, duplicate], for: bot(), clearingDraft: true))
        }
        XCTAssertEqual(try store().loadOutbox(bot()), [first])
        XCTAssertEqual(try store().load(bot()), "new thought")
    }

    func testCorruptSnapshotSurvivesFailedWrite() throws {
        try store().saveOutbox([item(1)], for: bot())
        let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: directory,
            includingPropertiesForKeys: nil).first)
        let damaged = try Data(contentsOf: file).dropLast()
        try damaged.write(to: file)
        XCTAssertThrowsError(try store().loadOutbox(bot()))
        XCTAssertThrowsError(try store().save("next", for: bot()))
        XCTAssertThrowsError(try store().saveOutbox([], for: bot()))
        XCTAssertEqual(try Data(contentsOf: file), damaged)
    }

    func testOldEngineCannotReviveAcceptedSendOrOverwriteNewDraft() throws {
        let old = store(), current = store()
        try old.saveOutbox([item(1)], for: bot())
        XCTAssertEqual(try current.loadSnapshot(bot()).outbox, [item(1)])
        try current.saveOutbox([], for: bot())
        XCTAssertThrowsError(try old.saveOutbox([item(1)], for: bot()))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
        try current.save("new", for: bot())
        XCTAssertThrowsError(try old.save("", for: bot()))
        XCTAssertEqual(try store().load(bot()), "new")
    }

    func testReplacementOwnsWritesBeforeItMakesFirstChange() throws {
        let old = store(), current = store()
        _ = try old.loadSnapshot(bot())
        try old.saveOutbox([item(1)], for: bot())
        XCTAssertEqual(try current.loadSnapshot(bot()).outbox, [item(1)])
        XCTAssertThrowsError(try old.saveOutbox([], for: bot()))
        XCTAssertEqual(try old.loadOutbox(bot()), [item(1)])
        XCTAssertEqual(try old.loadDraft(bot()).text, "")
        XCTAssertThrowsError(try old.save("stale", for: bot()))
        XCTAssertThrowsError(try old.loadSnapshot(bot()))
        let inspector = store()
        XCTAssertEqual(try inspector.loadOutbox(bot()), [item(1)])
        XCTAssertThrowsError(try inspector.saveOutbox([], for: bot()))
        XCTAssertEqual(try store().loadOutbox(bot()), [item(1)])
        try current.save("next draft", for: bot())
        try current.saveOutbox([], for: bot())
        XCTAssertEqual(try store().load(bot()), "next draft")
        XCTAssertTrue(try store().loadOutbox(bot()).isEmpty)
    }

    func testRetryCannotChangeBytesUnderSameID() throws {
        let first = item(1, text: "é")
        let changed = item(1, text: "e\u{301}")
        XCTAssertEqual(first.text, changed.text)
        try store().saveOutbox([first], for: bot())
        XCTAssertThrowsError(try store().saveOutbox([changed], for: bot()))
        let saved = try XCTUnwrap(store().loadOutbox(bot()).first)
        XCTAssertTrue(saved.text.utf8.elementsEqual(first.text.utf8))
    }

    func testOlderSendWithoutRetryMetadata() throws {
        let original = item(1)
        let data = try JSONEncoder().encode(original)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNil(json["retryable"])
        XCTAssertNil(json["rejectionCount"])
        XCTAssertNil(json["retryAfter"])
        var restored = try JSONDecoder().decode(VoiceOutboxItem.self, from: data)
        XCTAssertNil(restored.retryable)
        XCTAssertNil(restored.rejectionCount)
        XCTAssertNil(restored.retryAfter)
        try store().saveOutbox([restored], for: bot())
        restored.retryable = true
        restored.rejectionCount = 1
        restored.retryAfter = original.createdAt.addingTimeInterval(90.5)
        try store().saveOutbox([restored], for: bot())
        XCTAssertEqual(try store().loadOutbox(bot()), [restored])
        XCTAssertTrue(restored.sameSubmission(as: original))
    }

    func testUpgradePlainDraftAndQuestion() throws {
        try store().save("initial", for: bot())
        let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: directory,
            includingPropertiesForKeys: nil).first)
        let text = #"{"requestId":"not a question","text":"plain"}"#
        try Data(text.utf8).write(to: file)
        XCTAssertEqual(try store().load(bot()), text)
        XCTAssertNil(try store().loadDraft(bot()).requestId)
        let question = BotQuestion(requestId: "original", text: text)
        try (Data([0xff]) + JSONEncoder().encode(question)).write(to: file)
        try store().saveOutbox([item(1)], for: bot())
        let saved = try store().loadSnapshot(bot())
        XCTAssertEqual(saved.text, text)
        XCTAssertEqual(saved.requestId, "original")
        XCTAssertEqual(saved.outbox, [item(1)])
    }

    func testRouteChangeParksDraftAndQuestionThroughSendAndAcceptance() throws {
        let a = bot(route: "A"), b = bot()
        let first = store()
        try first.save("answer on A", for: a, requestId: "question A")
        let second = store()
        let blank = try second.loadSnapshot(b)
        XCTAssertEqual(blank.text, "")
        XCTAssertNil(blank.requestId)
        XCTAssertNil(blank.draftRouteId)
        try second.save("draft on B", for: b)
        XCTAssertEqual(try second.loadSnapshot(a).text, "answer on A")
        XCTAssertEqual(try second.loadSnapshot(b).text, "draft on B")
        try second.saveOutbox([item(1)], for: b, clearingDraft: true)
        XCTAssertNil(try second.loadSnapshot(b).draftRouteId)
        let restarted = store()
        let original = try restarted.loadSnapshot(a)
        XCTAssertEqual(original.outbox, [item(1)])
        XCTAssertEqual(original.draftRouteId, "A")
        XCTAssertEqual(original.text, "answer on A")
        XCTAssertEqual(original.requestId, "question A")
        try restarted.saveOutbox([], for: b)
        try restarted.save("", for: b)
        XCTAssertEqual(try store().load(a), "answer on A")
        XCTAssertEqual(try store().load(b), "")
        try restarted.save("", for: a)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }

    func testHandoffWithoutPriorReadCannotClearAnotherRoute() throws {
        let a = bot(route: "A"), b = bot()
        try store().save("stay on A", for: a)
        try store().saveOutbox([item(1)], for: b, clearingDraft: true)
        XCTAssertEqual(try store().load(a), "stay on A")
        XCTAssertEqual(try store().load(b), "")
        try store().save("offline", for: bot(route: nil))
        XCTAssertEqual(try store().load(a), "stay on A")
        XCTAssertEqual(try store().load(b), "")
        XCTAssertEqual(try store().load(bot(route: nil)), "offline")
    }

    func testLegacyDraftPinsOnlyWhenKnownRouteTakesOwnership() throws {
        let a = bot(route: "A"), b = bot(route: "B")
        try store().save("initial", for: a)
        let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: directory,
            includingPropertiesForKeys: nil).first)
        let legacy = Data([0xfe]) + Data(#"{"text":"legacy","requestId":"q","outbox":[]}"#.utf8)
        try legacy.write(to: file)
        XCTAssertEqual(try store().load(b), "legacy")
        XCTAssertEqual(try store().loadSnapshot(bot(route: nil)).text, "legacy")
        XCTAssertEqual(try Data(contentsOf: file), legacy)
        XCTAssertEqual(try store().loadSnapshot(a).draftRouteId, "A")
        XCTAssertEqual(try store().loadSnapshot(b).text, "")
        XCTAssertNil(try store().loadDraft(b).requestId)
        XCTAssertEqual(try store().loadDraft(a).requestId, "q")
        XCTAssertEqual(try store().load(a), "legacy")
    }

    func testFirstKnownRouteAdoptsFreshDictationOnce() throws {
        let missing = bot(route: nil), a = bot(route: "A"), b = bot(route: "B")
        try store().save("fresh", for: missing)
        let bound = try store().loadSnapshot(a)
        XCTAssertEqual(bound.text, "fresh")
        XCTAssertEqual(bound.draftRouteId, "A")
        XCTAssertTrue(bound.recoveryDrafts.isEmpty)
        let other = try store().loadSnapshot(b)
        XCTAssertEqual(other.text, "")
        XCTAssertEqual(other.recoveryDrafts.map(\.text), ["fresh"])
        XCTAssertEqual(try store().load(a), "fresh")
    }

    func testPreviouslyKnownEmptyChatCannotRelabelLaterUnboundDraft() throws {
        let original = store(), missing = store()
        _ = try original.loadSnapshot(bot(route: "A"))
        _ = try missing.loadSnapshot(bot(route: nil))
        try missing.save("while disconnected", for: bot(route: nil))
        let changed = try store().loadSnapshot(bot(route: "B"))
        XCTAssertEqual(changed.text, "")
        XCTAssertEqual(changed.recoveryDrafts.map(\.text), ["while disconnected"])
    }

    func testMissingRouteEditsStayWithOriginalChat() throws {
        let missing = bot(route: nil), a = bot(route: "A"), b = bot(route: "B")
        try store().save("start", for: a, requestId: "qA")
        let offline = try store().loadSnapshot(missing)
        XCTAssertEqual(offline.text, "start")
        XCTAssertEqual(offline.draftRouteId, "A")
        try store().save("edited", for: missing, requestId: "qA")
        let returned = try store().loadSnapshot(a)
        XCTAssertEqual(returned.text, "edited")
        XCTAssertEqual(returned.requestId, "qA")
        XCTAssertTrue(returned.recoveryDrafts.isEmpty)
        try store().save("more edits", for: missing, requestId: "qA")
        let changed = try store().loadSnapshot(b)
        XCTAssertEqual(changed.text, "")
        XCTAssertNil(changed.requestId)
        XCTAssertEqual(changed.recoveryDrafts.map(\.routeID), ["A"])
        XCTAssertEqual(changed.recoveryDrafts.map(\.text), ["more edits"])
        XCTAssertEqual(try store().load(missing), "")
        XCTAssertEqual(try store().load(a), "more edits")
    }

    func testDifferentQuestionDuringMissingRoutePreservesBothAnswers() throws {
        let a = bot(route: "A")
        try store().save("original", for: a, requestId: "qA")
        try store().save("other", for: bot(route: nil), requestId: "unknown")
        let returned = try store().loadSnapshot(a)
        XCTAssertEqual(returned.text, "original")
        XCTAssertEqual(returned.requestId, "qA")
        XCTAssertEqual(returned.recoveryDrafts.map(\.text), ["other"])
    }

    func testNewUnboundAnswerNeverAdoptsKnownChat() throws {
        try store().save("answer", for: bot(route: nil), requestId: "unknown")
        let active = try store().loadSnapshot(bot())
        XCTAssertEqual(active.text, "")
        XCTAssertNil(active.requestId)
        XCTAssertEqual(active.recoveryDrafts.map(\.text), ["answer"])
        try store().save("current", for: bot(), requestId: "current question")
        let restarted = try store().loadSnapshot(bot())
        XCTAssertEqual(restarted.requestId, "current question")
        XCTAssertEqual(restarted.recoveryDrafts.map(\.text), ["answer"])
    }

    func testRepeatedMissingRouteCollisionsSurviveRelaunchSeparately() throws {
        let a = bot(route: "A"), b = bot(route: "B"), missing = bot(route: nil)
        try store().save("original", for: a, requestId: "qA")
        for words in ["first", "second"] {
            XCTAssertEqual(try store().loadSnapshot(b).text, "")
            try store().save(words, for: missing)
            let active = try store().loadSnapshot(a)
            XCTAssertEqual(active.text, "original")
            XCTAssertEqual(active.requestId, "qA")
        }
        let restarted = try store().loadSnapshot(a)
        XCTAssertEqual(restarted.recoveryDrafts.map(\.text), ["first", "second"])
        XCTAssertEqual(restarted.recoveryDrafts.map(\.routeID), ["", ""])
        try store().save("", for: a)
        XCTAssertEqual(try store().loadSnapshot(b).recoveryDrafts.map(\.text), ["first", "second"])
    }
}
