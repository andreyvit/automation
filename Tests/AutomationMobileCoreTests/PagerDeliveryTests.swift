import XCTest
@testable import AutomationMobileCore

final class PagerDeliveryTests: XCTestCase {
    private let id = "abcdef0123456789abcdef0123456789"

    private func loud(_ seconds: Double = 90) -> PagerDelivery {
        PagerDelivery(["aps": ["category": "WAKE_UP"], "wakeId": id,
                       "wakeUntil": Date().timeIntervalSince1970 + seconds])!
    }

    func testAcknowledgingActions() {
        for action in ["ACKNOWLEDGE", "AWAKE", "READ_ALOUD", "REPLY_BY_VOICE", "com.apple.UNNotificationDefaultActionIdentifier"] {
            XCTAssertTrue(PagerDelivery.acknowledges(action), action)
        }
        XCTAssertFalse(PagerDelivery.acknowledges(UrgentAlertAction.dismissNotificationActionIdentifier))
        XCTAssertFalse(PagerDelivery.acknowledges("unknown"))
    }

    func testSilentAcknowledgmentRetiresOnlyMatchingColdLaunchEvents() {
        let action = UrgentAlert.acknowledgeActionIdentifier
        XCTAssertTrue(PagerDelivery.acknowledges(action))
        XCTAssertNil(UrgentAlertAction.from(notificationActionIdentifier: action))
        XCTAssertNil(UrgentAlertAction.from(notificationActionIdentifier: "AWAKE"))
        var buffer = ColdLaunchNotificationBuffer()
        let old = UrgentAlert(id: "same", botId: "chief", pageId: id, title: "", body: "old")
        let newer = UrgentAlert(id: "same", botId: "chief", pageId: String(repeating: "a", count: 32), title: "", body: "new")
        for alert in [old, newer] {
            buffer.bufferPassiveForegroundAlert(alert)
            buffer.bufferUserAlertAction(alert, action: .openCard)
        }
        buffer.cancelUrgentPage(id)
        let result = buffer.drain()
        XCTAssertEqual(result.passiveForegroundAlerts, [newer])
        XCTAssertEqual(result.userAlertActions.map(\.alert), [newer])
    }

    func testServerPayloads() throws {
        // Synthetic server/testdata/pager fixtures. A cancel has no routable alert.
        let gentle = #"{"aps":{"alert":{"title":"E1: Fixture","body":"Review the test.","subtitle":"Alarm rings soon unless you open this"},"category":"URGENT_BOT_ALERT","interruption-level":"time-sensitive","sound":"default"},"alertId":"fixture-e1","botId":"chief","pageId":"abcdef0123456789abcdef0123456789","level":"E1","deepLink":"automationmobile://bot/chief?alert=fixture-e1"}"#
        let w = #"{"aps":{"alert":{"title":"W: Fixture","body":"By 10:00, review the test."},"category":"URGENT_BOT_ALERT","interruption-level":"time-sensitive","sound":"default"},"alertId":"fixture-w","botId":"chief","pageId":"0123456789abcdef0123456789abcdef","level":"W","deepLink":"automationmobile://bot/chief?alert=fixture-w"}"#
        let loud = #"{"aps":{"alert":{"title":"E1: Fixture","body":"Review the test."},"category":"WAKE_UP","interruption-level":"time-sensitive","mutable-content":1,"content-available":1},"alertId":"fixture-e1","botId":"chief","pageId":"abcdef0123456789abcdef0123456789","level":"E1","deepLink":"automationmobile://bot/chief?alert=fixture-e1","wakeId":"abcdef0123456789abcdef0123456789","wakeUntil":1798180000}"#
        let cancel = #"{"aps":{"alert":{"title":"E1: Fixture","body":"Alex took over."},"category":"URGENT_BOT_ALERT","interruption-level":"time-sensitive","mutable-content":1,"content-available":1},"alertId":"fixture-e1","botId":"chief","pageId":"abcdef0123456789abcdef0123456789","level":"E1","deepLink":"automationmobile://bot/chief?alert=fixture-e1","canceled":true}"#
        for fixture in [gentle, w, loud, cancel] {
            var info = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(fixture.utf8)) as? [String: Any])
            if fixture == loud { info["wakeUntil"] = Date().timeIntervalSince1970 + 90 }
            let page = try XCTUnwrap(PagerDelivery(info))
            XCTAssertEqual(page.id, info["pageId"] as? String)
            XCTAssertEqual(page.canceled, fixture == cancel)
            XCTAssertEqual(page.expiry != nil, fixture == loud)
            let alert = UrgentAlertParser.parseAPNsUserInfo(info)
            XCTAssertEqual(alert != nil, fixture != cancel)
        }
    }

    @MainActor func testStopDuringScheduleAndLaterRetry() async {
        let page = loud()
        var stopped = false
        var cancellations = 0
        var attempts = 0
        for _ in 0..<2 {
            let rang = await page.ring(isStopped: { stopped }, hasAlarm: { false }, schedule: { _ in
                attempts += 1
                let duplicate = await page.ring(isStopped: { false }, hasAlarm: { false },
                                                schedule: { _ in XCTFail() }, cancel: { XCTFail() })
                XCTAssertFalse(duplicate)
                stopped = true
            }, cancel: { cancellations += 1 })
            XCTAssertFalse(rang)
        }
        XCTAssertEqual(attempts, 1)
        XCTAssertEqual(cancellations, 1)
    }

    @MainActor func testTemporaryReadFailureDuringSchedulingAllowsLaterRetry() async {
        let page = loud()
        var readable = true
        var cancellations = 0
        let first = await page.ring(isStopped: { !readable }, hasAlarm: { false },
                                    schedule: { _ in readable = false }, cancel: { cancellations += 1 })
        XCTAssertFalse(first)
        XCTAssertEqual(cancellations, 1)
        let unknown = await page.ring(isStopped: { !readable }, hasAlarm: { false },
                                      schedule: { _ in XCTFail() }, cancel: { XCTFail() })
        XCTAssertFalse(unknown)
        readable = true
        let retry = await page.ring(isStopped: { !readable }, hasAlarm: { false },
                                    schedule: { _ in }, cancel: { XCTFail() })
        XCTAssertTrue(retry)
    }

    @MainActor func testExistingAlarmAndExpiry() async {
        for (seconds, exists) in [(90.0, true), (903, false), (2, false), (-1, false)] {
            let rang = await loud(seconds).ring(isStopped: { false }, hasAlarm: { exists },
                                                schedule: { _ in XCTFail() }, cancel: { XCTFail() })
            XCTAssertFalse(rang)
        }
    }

    @MainActor func testSuspensionDuringAlarmLookupConsumesGrant() async throws {
        let page = loud(5)
        var now = try XCTUnwrap(page.expiry).addingTimeInterval(-5)
        let rang = await page.ring(isStopped: { false }, hasAlarm: {
            now.addTimeInterval(3)
            return false
        }, schedule: { _ in XCTFail("Too late to schedule") }, cancel: { XCTFail() }, now: { now })
        XCTAssertFalse(rang)
    }

    @MainActor func testFixedStartAndExpiryWhileScheduling() async throws {
        let page = loud(5)
        let expiry = try XCTUnwrap(page.expiry)
        var now = expiry.addingTimeInterval(-5)
        var cancellations = 0
        let rang = await page.ring(isStopped: { false }, hasAlarm: { false }, schedule: { fireDate in
            now.addTimeInterval(3)
            XCTAssertEqual(fireDate, expiry.addingTimeInterval(-2))
            now = expiry
        }, cancel: { cancellations += 1 }, now: { now })
        XCTAssertFalse(rang)
        XCTAssertEqual(cancellations, 1)
    }

    @MainActor func testPendingAcrossLaunches() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = PagerAckOutbox(defaults: defaults)
        first.enqueue(id)
        first.enqueue(id)
        let restored = PagerAckOutbox(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        XCTAssertEqual(restored.ids, [id])
        restored.enqueue("0123456789abcdef0123456789abcdef")
        restored.sent(id)
        XCTAssertEqual(first.ids, ["0123456789abcdef0123456789abcdef"])
    }

    @MainActor func testOfflineRetryAndRecovery() async {
        var attempts = 0
        await PagerDelivery.retryAck(interval: .milliseconds(1)) { timeout in
            XCTAssertLessThanOrEqual(timeout, 5)
            attempts += 1
            return attempts == 3
        }
        XCTAssertEqual(attempts, 3)
        await PagerDelivery.retryAck(budget: .milliseconds(20)) { timeout in
            XCTAssertLessThanOrEqual(timeout, 0.020)
            attempts += 1
            return false
        }
        XCTAssertEqual(attempts, 4)
    }
}
