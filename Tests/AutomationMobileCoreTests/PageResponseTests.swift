import Foundation
import XCTest
@testable import AutomationMobileCore

final class PageResponseTests: XCTestCase {
    private let id = String(repeating: "a", count: 32)
    private var alert: UrgentAlert {
        UrgentAlert(id: "incident", botId: "chief", pageId: id, level: "E2", title: "", body: "Test")
    }

    func testOnlySameDecisionCanRetryAndOnlyConfirmationCloses() throws {
        let card = alert
        var responses = PageResponses()
        responses.present(card)
        let first = try XCTUnwrap(responses.begin(card, decision: .accepted))
        XCTAssertEqual(responses.status(for: card), .sending(.accepted))
        XCTAssertNil(responses.begin(card, decision: .accepted))
        XCTAssertNil(responses.begin(card, decision: .declined))
        XCTAssertFalse(responses.finish(first, result: .retry))
        XCTAssertNil(responses.begin(card, decision: .declined))
        let retry = try XCTUnwrap(responses.begin(card, decision: .accepted))
        XCTAssertTrue(responses.finish(retry, result: .confirmed))
        XCTAssertNil(responses.begin(card, decision: .declined))
    }

    func testDismissalReplacementAndReopeningCannotBeClosedByStaleCompletion() throws {
        let original = alert
        let replacement = UrgentAlert(id: original.id, botId: original.botId,
            pageId: String(repeating: "b", count: 32), level: "E1", title: "", body: "Upgrade")
        var responses = PageResponses()
        responses.present(original)
        let first = try XCTUnwrap(responses.begin(original, decision: .declined))
        responses.present(nil)
        responses.present(replacement)
        XCTAssertNil(responses.begin(original, decision: .accepted))
        let second = try XCTUnwrap(responses.begin(replacement, decision: .accepted))
        responses.present(original)
        XCTAssertNil(responses.begin(original, decision: .declined))
        XCTAssertFalse(responses.finish(first, result: .confirmed))
        XCTAssertEqual(responses.status(for: replacement), .sending(.accepted))
        XCTAssertFalse(responses.finish(second, result: .terminal("Expired")))
        responses.present(replacement)
        XCTAssertEqual(responses.status(for: replacement), .terminal("Expired"))
        XCTAssertNil(responses.begin(replacement, decision: .accepted))
    }

    @MainActor func testOnlyAlarmStopRestoresMatchingCardOnceEvenWithoutDeliveredNotification() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let resume = AlarmPageResume(defaults: defaults)
        let card = alert
        resume.scheduled(card)
        XCTAssertNil(resume.card(delivered: [card], canceled: { _ in false }))
        resume.stopped(id)
        let reopened = AlarmPageResume(defaults: defaults)
        let other = UrgentAlert(id: card.id, botId: card.botId, pageId: "other", level: "E1", title: "", body: "New")
        XCTAssertEqual(reopened.card(delivered: [other], canceled: { _ in false }), card)
        XCTAssertTrue(UrgentAlertStore().hasReplacement(for: card, delivered: [other]))
        reopened.clear("other")
        XCTAssertEqual(reopened.candidate, id)
        reopened.clear(id)
        XCTAssertNil(resume.card(delivered: [card], canceled: { _ in false }))
        resume.stopped(id)
        XCTAssertNil(resume.card(delivered: [card], canceled: { $0 == id }))
        XCTAssertNil(resume.candidate)
    }

    func testLegacyWakeHasNoDecision() {
        let wake = UrgentAlert(id: "legacy", botId: "chief", pageId: id, legacyWake: true, title: "", body: "Test")
        XCTAssertNil(wake.decisionPageID)
        XCTAssertEqual(wake.pageId, id)
        var responses = PageResponses()
        responses.present(wake)
        XCTAssertNil(responses.begin(wake, decision: .accepted))
    }
}
