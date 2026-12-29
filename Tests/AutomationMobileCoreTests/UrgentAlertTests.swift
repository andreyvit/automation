import Foundation
import XCTest
@testable import AutomationMobileCore

// MARK: - Test Doubles

private actor StubPushTransport: HTTPTransport {
    typealias Handler = @Sendable (HTTPRequest) async throws -> HTTPResponse

    private(set) var capturedRequests: [HTTPRequest] = []
    private let handler: Handler

    init(handler: @escaping Handler) {
        self.handler = handler
    }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        capturedRequests.append(request)
        return try await handler(request)
    }
}

private actor ScriptedPushClient: PushRegistrationClient {
    struct Call: Sendable {
        let baseURLString: String
        let bearerToken: String
        let installationID: String
        let request: DeviceRegistrationRequest
    }

    typealias Handler = @Sendable (Call) async throws -> DeviceRegistrationResult

    private(set) var calls: [Call] = []
    private var handler: Handler

    init(handler: @escaping Handler) {
        self.handler = handler
    }

    func setHandler(_ newHandler: @escaping Handler) {
        self.handler = newHandler
    }

    func registerDevice(
        baseURLString: String,
        bearerToken: String,
        installationID: String,
        request: DeviceRegistrationRequest
    ) async throws -> DeviceRegistrationResult {
        let call = Call(
            baseURLString: baseURLString,
            bearerToken: bearerToken,
            installationID: installationID,
            request: request
        )
        calls.append(call)
        return try await handler(call)
    }
}

private actor ImmediateClock: VoiceClock {
    private var currentNow: Date
    private(set) var sleepDurations: [TimeInterval] = []

    init(now: Date = Date(timeIntervalSince1970: 1_766_090_000)) {
        self.currentNow = now
    }

    nonisolated var now: Date {
        Date(timeIntervalSince1970: 1_766_090_000)
    }

    func sleep(for duration: TimeInterval) async throws {
        sleepDurations.append(duration)
        if duration > 0 {
            try await Task.sleep(nanoseconds: UInt64(min(duration, 0.05) * 1_000_000_000))
        }
    }
}

private actor StubVoiceAudioIO: VoiceAudioIO {
    private(set) var captureStartCount = 0
    private(set) var captureStopCount = 0
    private(set) var isCapturing = false
    private(set) var playedPCMChunks = 0
    private(set) var stopPlaybackCount = 0
    private(set) var deactivateCount = 0
    private var onPCM: (@Sendable (Data) -> Void)?

    func startCapture(onPCM16k: @escaping @Sendable (Data) -> Void) async throws {
        captureStartCount += 1
        isCapturing = true
        onPCM = onPCM16k
    }

    func stopCapture() async {
        captureStopCount += 1
        isCapturing = false
        onPCM = nil
    }

    func playPCM24kStream(_ stream: AsyncThrowingStream<Data, Error>) async throws {
        for try await chunk in stream {
            if Task.isCancelled { throw CancellationError() }
            if !chunk.isEmpty {
                playedPCMChunks += 1
            }
        }
    }

    func stopPlayback() async {
        stopPlaybackCount += 1
    }

    func deactivateSession() async {
        deactivateCount += 1
    }
}

private actor StubAudioCueSink: AudioCueSink {
    private(set) var earcons: [AudioEarcon] = []
    private(set) var narratorLines: [String] = []
    private(set) var stopNarratorCount = 0

    func playEarcon(_ earcon: AudioEarcon) async {
        earcons.append(earcon)
    }

    func playSoftTick() async {}

    func speakNarrator(_ text: String) async {
        narratorLines.append(text)
    }

    func stopNarrator() async {
        stopNarratorCount += 1
    }
}

private actor StubTTSClient: TTSStreamClient {
    private(set) var requests: [(text: String, voiceId: String)] = []
    private(set) var cancelAllCount = 0
    private var onSynthesize: (@Sendable () async -> Void)?
    private var shouldFail = false

    func configure(shouldFail: Bool = false, onSynthesize: (@Sendable () async -> Void)? = nil) {
        self.shouldFail = shouldFail
        self.onSynthesize = onSynthesize
    }

    func synthesizeStream(text: String, voiceId: String) async throws -> AsyncThrowingStream<Data, Error> {
        requests.append((text, voiceId))
        if let onSynthesize {
            await onSynthesize()
        }
        if shouldFail {
            throw ElevenTTSError.httpError(statusCode: 500, body: "boom")
        }
        return AsyncThrowingStream { continuation in
            continuation.yield(Data(repeating: 0x01, count: 64))
            continuation.finish()
        }
    }

    func cancelAll() async {
        cancelAllCount += 1
    }
}

private actor StubScribeSession: ScribeSessionProtocol {
    private var continuation: AsyncStream<ScribeEvent>.Continuation?

    func start() async throws {}
    func sendAudio(_ pcm16kMono: Data) async {}
    func commit() async {}
    func stop() async {
        continuation?.finish()
        continuation = nil
    }

    func makeEventStream() async -> AsyncStream<ScribeEvent> {
        AsyncStream { continuation in
            self.continuation = continuation
        }
    }

    func emit(_ event: ScribeEvent) {
        continuation?.yield(event)
    }
}

private struct StubScribeFactory: ScribeSessionFactory {
    let session: StubScribeSession

    func makeSession() -> any ScribeSessionProtocol {
        session
    }
}

private actor StubT3Transport: T3VoiceTransport {
    var isConnected: Bool = true
    private(set) var dispatchedMessages: [(threadId: String, text: String)] = []
    private(set) var subscribedThreads: [String] = []

    func connect() async throws { isConnected = true }
    func disconnect() async { isConnected = false }
    func reconnectAndResubscribe() async throws { isConnected = true }

    func subscribeThread(threadId: String, afterSequence: Int?) async throws -> String {
        subscribedThreads.append(threadId)
        return "sub-\(threadId)"
    }

    func waitUntilSynchronized(threadId: String) async throws {}

    func dispatchUserMessage(
        threadId: String,
        text: String,
        commandId: String,
        messageId: String
    ) async throws -> T3DispatchResult {
        dispatchedMessages.append((threadId, text))
        return T3DispatchResult(commandId: commandId, messageId: messageId, sequence: 1)
    }

    func makeEventStream() async -> AsyncStream<T3RunEvent> {
        AsyncStream { _ in }
    }
}

private struct OnlineReachabilityProbe: ReachabilityProbe {
    func check() async -> ReachabilityStatus { .online }
}

private final class AtomicRouteFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var allowed: Bool

    init(allowed: Bool) {
        self.allowed = allowed
    }

    func get() -> Bool {
        lock.withLock { allowed }
    }

    func set(_ value: Bool) {
        lock.withLock { allowed = value }
    }
}

private actor SignalGate {
    private var arrived = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func signal() {
        arrived = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.resume()
        }
    }

    func wait() async {
        if arrived { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }
}

// MARK: - UrgentAlertTests

final class UrgentAlertTests: XCTestCase {
    func testLegacyTextCannotBorrowPageIdentityOrTriggerReadOfDifferentAttempt() throws {
        let page = UrgentAlert(id: "same", botId: "planner", pageId: String(repeating: "1", count: 32),
                               level: "E1", title: "Current", body: "Current body")
        let link = try XCTUnwrap(UrgentAlertParser.parseDeepLink(
            URL(string: "automationmobile://bot/planner?alert=same&title=Old&body=Other")!))
        let legacy = UrgentAlert(id: "same", botId: "planner", title: "Old", body: "Other")
        var store = UrgentAlertStore()
        store.receivePassiveForeground(page, isVoiceSessionActive: false, isSpeaking: false,
                                       activeBotId: "planner", bots: syntheticBots)
        for other in [legacy, link] {
            let result = store.receiveUserAction(other, action: .readAloud, isVoiceSessionActive: false,
                isSpeaking: false, isCapturingAudio: false, activeBotId: "planner",
                outputRoute: .unknown, bots: syntheticBots)
            XCTAssertEqual(result, .queued)
            XCTAssertEqual(store.activeAlert, page)
            XCTAssertEqual(store.cachedAlert(id: page.id), page)
        }
    }

    func testAcknowledgmentProtectsPromotedCardAndStillAllowsSiblingReply() {
        let first = UrgentAlert(id: "first", botId: "planner", pageId: "a", title: "", body: "A")
        let next = UrgentAlert(id: "next", botId: "planner", pageId: "b", title: "", body: "B")
        var store = UrgentAlertStore()
        for alert in [first, next] {
            store.receivePassiveForeground(alert, isVoiceSessionActive: false, isSpeaking: false,
                                           activeBotId: "planner", bots: syntheticBots)
        }
        let now = ContinuousClock.now
        XCTAssertTrue(store.canAcknowledge(first, now: now))
        var card = store
        card.dismissActiveAlert(bots: syntheticBots, now: now)
        XCTAssertFalse(card.canAcknowledge(first, now: now + .seconds(1)))
        XCTAssertFalse(card.canAcknowledge(next, now: now + .milliseconds(599)))
        XCTAssertTrue(card.canAcknowledge(next, now: now + .milliseconds(600)))

        for alert in [first, next] {
            var notification = store
            notification.dismissPage(alert.pageId!, bots: syntheticBots)
            XCTAssertEqual(notification.activeAlert, alert == first ? next : first)
            XCTAssertTrue(notification.queuedAlerts.isEmpty)
            let effect = notification.receiveUserAction(alert, action: .replyByVoice,
                isVoiceSessionActive: false, isSpeaking: false, isCapturingAudio: false,
                activeBotId: "planner", outputRoute: .unknown, bots: syntheticBots)
            XCTAssertEqual(effect, .switchAndReplyByVoice(alert: alert, bot: syntheticBots[0]))
        }
    }

    func testCancellationPromotesNextAndDismissalPreservesOtherBotWithSameIncident() {
        let first = UrgentAlert(id: "same", botId: "planner", pageId: "a", level: "E2", title: "", body: "A")
        let next = UrgentAlert(id: "other", botId: "planner", pageId: "b", level: "E1", title: "", body: "B")
        let other = UrgentAlert(id: "same", botId: "journal", pageId: "c", level: "E1", title: "", body: "C")
        var store = UrgentAlertStore()
        for alert in [first, next, other] {
            store.receivePassiveForeground(alert, isVoiceSessionActive: false, isSpeaking: false,
                                           activeBotId: "planner", bots: syntheticBots)
        }
        var dismissed = store
        dismissed.dismissActiveAlert(bots: syntheticBots)
        XCTAssertEqual(dismissed.queuedAlerts.map(\.alert), [other])
        store.cancelUrgentPage("a", bots: syntheticBots)
        XCTAssertEqual(store.activeAlert, next)
        XCTAssertEqual(store.queuedAlerts.map(\.alert), [other])
        XCTAssertEqual(store.cachedAlert(id: "same"), other)
        XCTAssertEqual(store.knownPages, ["b", "c"])
    }

    func testCanceledE1AllowsFreshE2OnOpenTapAndColdLaunch() {
        let old = UrgentAlert(id: "same", botId: "planner", pageId: "a", level: "E1", title: "", body: "A")
        let new = UrgentAlert(id: "same", botId: "planner", pageId: "b", level: "E2", title: "", body: "B")
        let w = UrgentAlert(id: "same", botId: "planner", pageId: "c", level: "W", title: "", body: "C")
        var buffer = ColdLaunchNotificationBuffer()
        for alert in [old, new, w] { buffer.bufferPassiveForegroundAlert(alert) }
        var canceled = buffer
        var store = UrgentAlertStore()
        for alert in buffer.drain().passiveForegroundAlerts {
            store.receivePassiveForeground(alert, isVoiceSessionActive: false, isSpeaking: false,
                                           activeBotId: "planner", bots: syntheticBots)
        }
        XCTAssertEqual(store.activeAlert, old)
        var stopped = store
        XCTAssertEqual(stopped.pendingPageOnOpen(delivered: [old, new], openedAt: Date(),
            bots: syntheticBots, isStopped: { $0 == "a" }), new)
        canceled.bufferUserAlertAction(old, action: .readAloud)
        canceled.cancelUrgentPage("a")
        let events = canceled.drain()
        XCTAssertEqual(events.passiveForegroundAlerts, [new, w])
        XCTAssertTrue(events.userAlertActions.isEmpty)
        store.cancelUrgentPage("a", bots: syntheticBots)
        XCTAssertNil(store.activeAlert)
        XCTAssertEqual(store.pendingPageOnOpen(delivered: [new, old], openedAt: Date(),
            bots: syntheticBots, isStopped: { $0 == "a" }), new)
        store.receiveUserAction(new, action: .readAloud, isVoiceSessionActive: false,
            isSpeaking: false, isCapturingAudio: false, activeBotId: "planner",
            outputRoute: .unknown, bots: syntheticBots)
        XCTAssertEqual(store.activeAlert, new)
    }

    func testPageSurvivesLegacyRoutingDuplicatePushAndIDOnlyLink() throws {
        let page = "abcdef0123456789abcdef0123456789"
        var info: [String: Any] = [
            "aps": ["alert": ["title": "E2", "body": "Review the test."],
                    "category": "URGENT_BOT_ALERT", "interruption-level": "time-sensitive", "sound": "default"],
            "botId": "chief", "alertId": "fixture-e2", "pageId": page, "level": "E2",
            "deepLink": "automationmobile://bot/chief?alert=fixture-e2",
            "threadId": "old-t3-thread", "environmentId": "old-environment"
        ]
        let chief = BotProfile(id: "chief", name: "Chief", threadId: "chief", environmentId: "",
                               voiceId: "voice", accentHex: "#000000", turnPolicy: .brisk, pinned: true)
        var store = UrgentAlertStore()
        let alert = try XCTUnwrap(UrgentAlertParser.parseAPNsUserInfo(info))
        XCTAssertEqual(alert.pageId, page)
        XCTAssertEqual(UrgentAlertStore.resolveBot(for: alert, in: [chief]), .matched(chief))
        for _ in 0..<2 {
            store.receivePassiveForeground(alert, isVoiceSessionActive: false, isSpeaking: false,
                                           activeBotId: chief.id, bots: [chief])
        }
        XCTAssertTrue(store.queuedAlerts.isEmpty)
        let link = try XCTUnwrap(store.activeAlert?.deepLink)
        let action = try XCTUnwrap(UrgentAlertParser.parseDeepLink(link))
        store.receiveUserAction(action, action: .openCard, isVoiceSessionActive: false, isSpeaking: false,
                                isCapturingAudio: false, activeBotId: chief.id, outputRoute: .unknown, bots: [chief])
        XCTAssertEqual(store.activeAlert?.pageId, page)
        info["pageId"] = page.uppercased()
        XCTAssertNil(UrgentAlertParser.parseAPNsUserInfo(info))
    }

    func testUpgradeReplacesActiveOrDismissedPageAndKeepsQueuedPageQueued() {
        let e2 = UrgentAlert(id: "same", botId: "planner", pageId: String(repeating: "2", count: 32),
                             level: "E2", title: "Old", body: "Old body", receivedAt: fixedDate)
        let e1 = UrgentAlert(id: "same", botId: "planner", pageId: String(repeating: "1", count: 32),
                             level: "E1", title: "New", body: "New body", receivedAt: fixedDate.addingTimeInterval(-1))
        var store = UrgentAlertStore()
        store.receivePassiveForeground(e2, isVoiceSessionActive: false, isSpeaking: false,
                                       activeBotId: "planner", bots: syntheticBots)
        var dismissed = store
        dismissed.dismissActiveAlert(bots: syntheticBots)
        XCTAssertEqual(dismissed.pendingPageOnOpen(delivered: [e2, e1], openedAt: fixedDate,
                                                   bots: syntheticBots, isStopped: { $0 == e2.pageId }), e1)

        var passive = store
        for alert in [e1, e2] {
            passive.receivePassiveForeground(alert, isVoiceSessionActive: false, isSpeaking: false,
                                             activeBotId: "planner", bots: syntheticBots)
            XCTAssertEqual(passive.activeAlert, e1)
            XCTAssertTrue(passive.queuedAlerts.isEmpty)
        }

        var open = UrgentAlertOpen()
        open.activate(at: fixedDate)
        open.present(store.pendingPageOnOpen(delivered: [e1, e2], openedAt: fixedDate,
                                             bots: syntheticBots, isStopped: { _ in false }))
        XCTAssertEqual(store.activeAlert, e1)
        XCTAssertEqual(store.cachedAlert(id: e1.id), e1)
        XCTAssertEqual(open.consume(visiblePage: store.activeAlert?.pageId), e1.pageId)
        XCTAssertNil(store.pendingPageOnOpen(delivered: [e2], openedAt: fixedDate,
                                             bots: syntheticBots, isStopped: { $0 == e1.pageId }))

        var queued = UrgentAlertStore()
        queued.receivePassiveForeground(e2, isVoiceSessionActive: true, isSpeaking: true,
                                        activeBotId: "journal", bots: syntheticBots)
        XCTAssertNil(queued.pendingPageOnOpen(delivered: [e1], openedAt: fixedDate,
                                              bots: syntheticBots, isStopped: { _ in false }))
        XCTAssertEqual(queued.queuedAlerts.map(\.alert), [e1])
        XCTAssertNil(queued.activeAlert)
    }

    func testPassiveLoudUpgradeSurvivesCacheEvictionWithoutAcknowledging() throws {
        let page = String(repeating: "1", count: 32)
        let loud: [String: Any] = [
            "aps": ["category": "WAKE_UP", "interruption-level": "time-sensitive",
                    "alert": ["title": "E1", "body": "New"], "mutable-content": 1, "content-available": 1],
            "alertId": "same", "botId": "planner", "level": "E1", "pageId": page,
            "wakeId": page, "wakeUntil": Date().addingTimeInterval(90).timeIntervalSince1970
        ]
        let upgrade = try XCTUnwrap(UrgentAlertParser.parseAPNsUserInfo(loud))
        let old = UrgentAlert(id: "same", botId: "planner", pageId: String(repeating: "2", count: 32),
                              level: "E2", title: "E2", body: "Old", receivedAt: fixedDate)
        var store = UrgentAlertStore(maxCachedAlerts: 1)
        var open = UrgentAlertOpen()
        open.activate(at: fixedDate)
        store.receivePassiveForeground(old, isVoiceSessionActive: false, isSpeaking: false,
                                       activeBotId: "planner", bots: syntheticBots)
        open.present(store.activeAlert)
        let effect = store.receivePassiveForeground(upgrade, isVoiceSessionActive: true, isSpeaking: true,
                                                     activeBotId: "planner", bots: syntheticBots)
        XCTAssertEqual(effect, .presentCard(alert: upgrade, bot: syntheticBots[0]))
        XCTAssertEqual(store.activeAlert?.pageId, page)
        XCTAssertNil(open.consume(visiblePage: store.activeAlert?.pageId))

        store.receivePassiveForeground(UrgentAlert(id: "another", botId: "journal", title: "", body: "Other"),
                                       isVoiceSessionActive: false, isSpeaking: false,
                                       activeBotId: "planner", bots: syntheticBots)
        XCTAssertNil(store.cachedAlert(id: old.id))
        store.receivePassiveForeground(old, isVoiceSessionActive: false, isSpeaking: false,
                                       activeBotId: "planner", bots: syntheticBots)
        XCTAssertEqual(store.activeAlert, upgrade)
        XCTAssertEqual(store.queuedAlerts.map(\.id), ["another"])
        XCTAssertNil(store.pendingPageOnOpen(delivered: [upgrade], openedAt: Date(), bots: syntheticBots,
                                             isStopped: { _ in true }))
    }

    func testFreshOpenOnlyAcknowledgesMatchingVisibleCardOnce() {
        let alert = UrgentAlert(id: "a", botId: "chief", pageId: "page", title: "", body: "body", receivedAt: fixedDate)
        var open = UrgentAlertOpen()
        open.activate(at: fixedDate)
        open.present(alert)
        XCTAssertEqual(open.consume(visiblePage: alert.pageId), alert.pageId)
        XCTAssertNil(open.consume(visiblePage: alert.pageId))
        open.leave(background: false)
        open.activate(at: fixedDate)
        open.present(alert)
        XCTAssertNil(open.consume(visiblePage: alert.pageId))
        open.leave(background: true)
        open.activate(at: fixedDate.addingTimeInterval(-1))
        open.present(alert)
        XCTAssertNil(open.consume(visiblePage: alert.pageId))
        open.leave(background: true)
        open.invalidate()
        open.activate(at: fixedDate)
        XCTAssertNil(open.openedAt)
        for visible in [nil, "other", "page"] {
            open.leave(background: true)
            open.activate(at: fixedDate)
            open.present(alert)
            if visible == "page" { open.leave(background: false) }
            XCTAssertNil(open.consume(visiblePage: visible))
        }
    }

    func testWakeCategoryRequiresIncidentAndDeadline() {
        var info: [String: Any] = [
            "aps": ["category": "WAKE_UP", "interruption-level": "time-sensitive",
                    "alert": ["title": "Wake now", "body": "Action required"]],
            "botId": "chief", "threadId": "thread", "environmentId": "env", "alertId": "test",
            "deepLink": "automationmobile://bot/chief?alert=test"
        ]
        XCTAssertNil(UrgentAlertParser.parseAPNsUserInfo(info))
        info["wakeId"] = String(repeating: "a", count: 32)
        info["wakeUntil"] = NSNumber(value: 2_000_000_000)
        XCTAssertEqual(UrgentAlertParser.parseAPNsUserInfo(info)?.title, "Wake now")
        XCTAssertEqual(UrgentAlertParser.parseAPNsUserInfo(info)?.pageId, info["wakeId"] as? String)
        info["wakeId"] = "bogus"
        XCTAssertNil(UrgentAlertParser.parseAPNsUserInfo(info))
    }

    private let fixedDate = Date(timeIntervalSince1970: 1_766_090_000)

    private var syntheticBots: [BotProfile] {
        [
            BotProfile(
                id: "planner",
                name: "Planner",
                threadId: "thread-planner-1",
                environmentId: "env-synth-1",
                voiceId: "voice-planner",
                accentHex: "#3B82F6",
                turnPolicy: .brisk,
                pinned: true
            ),
            BotProfile(
                id: "journal",
                name: "Journal",
                threadId: "thread-journal-1",
                environmentId: "env-synth-1",
                voiceId: "voice-journal",
                accentHex: "#A855F7",
                turnPolicy: .patient,
                pinned: true
            ),
        ]
    }

    private func makeVoiceEngine(
        audioIO: StubVoiceAudioIO = StubVoiceAudioIO(),
        audioCues: StubAudioCueSink = StubAudioCueSink(),
        ttsClient: StubTTSClient = StubTTSClient(),
        scribe: StubScribeSession = StubScribeSession(),
        transport: StubT3Transport = StubT3Transport(),
        clock: ImmediateClock = ImmediateClock()
    ) -> VoiceSessionEngine {
        VoiceSessionEngine(
            bots: syntheticBots,
            initialBotId: "planner",
            actionButtonDefaultBotId: "planner",
            config: VoiceTimingConfig(preSpeechBeepLeadTime: 0.001),
            clock: clock,
            scribeFactory: StubScribeFactory(session: scribe),
            transport: transport,
            ttsClient: ttsClient,
            audioCues: audioCues,
            audioIO: audioIO,
            reachabilityProbe: OnlineReachabilityProbe()
        )
    }

    // MARK: - Deep Link Parsing

    func testParseDeepLinkStandardAndOptionalQueryParams() throws {
        let minimalURL = try XCTUnwrap(URL(string: "automationmobile://bot/planner?alert=alt_001"))
        let minimal = try XCTUnwrap(UrgentAlertParser.parseDeepLink(minimalURL, receivedAt: fixedDate))
        XCTAssertEqual(minimal.id, "alt_001")
        XCTAssertEqual(minimal.botId, "planner")
        XCTAssertEqual(minimal.title, "")
        XCTAssertEqual(minimal.body, "")
        XCTAssertNil(minimal.threadId)
        XCTAssertNil(minimal.environmentId)
        XCTAssertEqual(minimal.deepLink, minimalURL)
        XCTAssertEqual(minimal.receivedAt, fixedDate)
        XCTAssertEqual(minimal.interruptionLevel, "time-sensitive")

        let richURL = try XCTUnwrap(
            URL(
                string: "automationmobile://bot/journal?alert=alt_002&threadId=thread-journal-1&environmentId=env-synth-1&title=Evening%20Check-In&body=Two%20items%20need%20review%20before%208%20PM."
            )
        )
        let rich = try XCTUnwrap(UrgentAlertParser.parseDeepLink(richURL, receivedAt: fixedDate))
        XCTAssertEqual(rich.id, "alt_002")
        XCTAssertEqual(rich.botId, "journal")
        XCTAssertEqual(rich.threadId, "thread-journal-1")
        XCTAssertEqual(rich.environmentId, "env-synth-1")
        XCTAssertEqual(rich.title, "Evening Check-In")
        XCTAssertEqual(rich.body, "Two items need review before 8 PM.")
        XCTAssertEqual(rich.deepLink, richURL)
    }

    func testMakeDeepLinkRoundTripsCleanly() throws {
        let url = try XCTUnwrap(
            UrgentAlertParser.makeDeepLink(
                botId: "planner",
                alertId: "alt_roundtrip_1",
                threadId: "thread-planner-1",
                environmentId: "env-synth-1",
                title: "Planner",
                body: "Flight gate changed to B12."
            )
        )
        let parsed = try XCTUnwrap(UrgentAlertParser.parseDeepLink(url, receivedAt: fixedDate))
        XCTAssertEqual(parsed.id, "alt_roundtrip_1")
        XCTAssertEqual(parsed.botId, "planner")
        XCTAssertEqual(parsed.threadId, "thread-planner-1")
        XCTAssertEqual(parsed.environmentId, "env-synth-1")
        XCTAssertEqual(parsed.title, "Planner")
        XCTAssertEqual(parsed.body, "Flight gate changed to B12.")
    }

    func testParseDeepLinkRejectsInvalidSchemesHostsAndBotIDs() {
        let invalidURLs = [
            "https://bot/planner?alert=alt_1",
            "http://bot/planner?alert=alt_1",
            "t3code://bot/planner?alert=alt_1",
            "automationmobile://thread/planner?alert=alt_1",
            "automationmobile://bot?alert=alt_1",
            "automationmobile://bot/?alert=alt_1",
            "automationmobile://bot/%20%20?alert=alt_1",
            "automationmobile://bot/planner/nested?alert=alt_1",
            "automationmobile://bot/planner",
            "automationmobile://bot/planner?alert=",
            "automationmobile://bot/planner?alert=%20",
        ]

        for raw in invalidURLs {
            let url = URL(string: raw)!
            XCTAssertNil(UrgentAlertParser.parseDeepLink(url), "Expected nil for invalid deep link: \(raw)")
        }
    }

    func testParseBotDeepLinkExtractsPlainBotSwitch() throws {
        let url = try XCTUnwrap(URL(string: "automationmobile://bot/journal"))
        XCTAssertEqual(UrgentAlertParser.parseBotDeepLink(url), "journal")
        XCTAssertNil(UrgentAlertParser.parseBotDeepLink(URL(string: "https://bot/journal")!))
        XCTAssertNil(UrgentAlertParser.parseBotDeepLink(URL(string: "automationmobile://bot/")!))
    }

    // MARK: - APNs userInfo Parsing & Strict Validation (Finding 9)

    func testParseAPNsUserInfoMatchesServerContract() throws {
        let userInfo: [AnyHashable: Any] = [
            "aps": [
                "alert": [
                    "title": "Planner",
                    "body": "Deployment check stalled on migration. Tap to hear summary.",
                ],
                "sound": "default",
                "interruption-level": "time-sensitive",
                "category": "URGENT_BOT_ALERT",
            ],
            "alertId": "alt_01JFK7Q8Z3M2N5P9R1T4V6W8X0",
            "botId": "planner",
            "environmentId": "env-synth-1",
            "threadId": "thread-planner-1",
            "deepLink": "automationmobile://bot/planner?alert=alt_01JFK7Q8Z3M2N5P9R1T4V6W8X0",
        ]

        let alert = try XCTUnwrap(UrgentAlertParser.parseAPNsUserInfo(userInfo, receivedAt: fixedDate))
        XCTAssertEqual(alert.id, "alt_01JFK7Q8Z3M2N5P9R1T4V6W8X0")
        XCTAssertEqual(alert.botId, "planner")
        XCTAssertEqual(alert.environmentId, "env-synth-1")
        XCTAssertEqual(alert.threadId, "thread-planner-1")
        XCTAssertEqual(alert.title, "Planner")
        XCTAssertEqual(alert.body, "Deployment check stalled on migration. Tap to hear summary.")
        XCTAssertEqual(alert.interruptionLevel, "time-sensitive")
        XCTAssertEqual(
            alert.deepLink?.absoluteString,
            "automationmobile://bot/planner?alert=alt_01JFK7Q8Z3M2N5P9R1T4V6W8X0"
        )
        XCTAssertEqual(alert.receivedAt, fixedDate)

        var buffer = ColdLaunchNotificationBuffer()
        let action = try XCTUnwrap(UrgentAlertAction.from(
            notificationActionIdentifier: UrgentAlertAction.defaultNotificationActionIdentifier
        ))
        buffer.bufferUserAlertAction(alert, action: action)
        let tap = try XCTUnwrap(buffer.drain().userAlertActions.first)
        var store = UrgentAlertStore()
        let effect = store.receiveUserAction(
            tap.alert, action: tap.pendingAction, isVoiceSessionActive: false,
            isSpeaking: false, isCapturingAudio: false, activeBotId: "journal",
            outputRoute: .phoneSpeaker, bots: syntheticBots
        )
        guard case .presentCard(let card, let bot) = effect else {
            return XCTFail("Expected a silent card for the tapped bot")
        }
        XCTAssertEqual(bot?.id, "planner")
        XCTAssertEqual(card, alert)
    }

    func testParseAPNsUserInfoSupportsSnakeCaseAndStringAlertShorthand() throws {
        let userInfo: [AnyHashable: Any] = [
            "aps": [
                "alert": "Remember to review your weekly goals.",
                "interruption-level": "time-sensitive",
                "category": "URGENT_BOT_ALERT",
            ],
            "alert_id": "alt_snake_42",
            "bot_id": "journal",
            "thread_id": "thread-journal-1",
            "environment_id": "env-synth-1",
            "deep_link": "automationmobile://bot/journal?alert=alt_snake_42",
        ]

        let alert = try XCTUnwrap(UrgentAlertParser.parseAPNsUserInfo(userInfo, receivedAt: fixedDate))
        XCTAssertEqual(alert.id, "alt_snake_42")
        XCTAssertEqual(alert.botId, "journal")
        XCTAssertEqual(alert.threadId, "thread-journal-1")
        XCTAssertEqual(alert.environmentId, "env-synth-1")
        XCTAssertEqual(alert.title, "")
        XCTAssertEqual(alert.body, "Remember to review your weekly goals.")
        XCTAssertEqual(alert.interruptionLevel, "time-sensitive")
        XCTAssertEqual(alert.deepLink?.absoluteString, "automationmobile://bot/journal?alert=alt_snake_42")
    }

    func testFinding9_ParserRejectsNonTimeSensitiveUnrelatedCategoryAndContradictoryRouting() {
        let rejectedPayloads: [(name: String, payload: [AnyHashable: Any])] = [
            (
                "missing interruption-level",
                [
                    "aps": ["alert": ["title": "Planner", "body": "Hi"], "category": "URGENT_BOT_ALERT"],
                    "alertId": "alt_1",
                    "botId": "planner",
                ]
            ),
            (
                "active interruption-level",
                [
                    "aps": [
                        "alert": ["title": "Planner", "body": "Hi"],
                        "interruption-level": "active",
                        "category": "URGENT_BOT_ALERT",
                    ],
                    "alertId": "alt_1",
                    "botId": "planner",
                ]
            ),
            (
                "passive interruption-level",
                [
                    "aps": [
                        "alert": ["title": "Planner", "body": "Hi"],
                        "interruption-level": "passive",
                        "category": "URGENT_BOT_ALERT",
                    ],
                    "alertId": "alt_1",
                    "botId": "planner",
                ]
            ),
            (
                "critical interruption-level",
                [
                    "aps": [
                        "alert": ["title": "Planner", "body": "Hi"],
                        "interruption-level": "critical",
                        "category": "URGENT_BOT_ALERT",
                    ],
                    "alertId": "alt_1",
                    "botId": "planner",
                ]
            ),
            (
                "missing category",
                [
                    "aps": [
                        "alert": ["title": "Planner", "body": "Hi"],
                        "interruption-level": "time-sensitive",
                    ],
                    "alertId": "alt_1",
                    "botId": "planner",
                ]
            ),
            (
                "unrelated category",
                [
                    "aps": [
                        "alert": ["title": "Planner", "body": "Hi"],
                        "interruption-level": "time-sensitive",
                        "category": "MARKETING_PROMO",
                    ],
                    "alertId": "alt_1",
                    "botId": "planner",
                ]
            ),
            (
                "untrusted deepLink scheme",
                [
                    "aps": [
                        "alert": ["title": "Planner", "body": "Hi"],
                        "interruption-level": "time-sensitive",
                        "category": "URGENT_BOT_ALERT",
                    ],
                    "alertId": "alt_1",
                    "botId": "planner",
                    "deepLink": "https://untrusted.example.com/phish",
                ]
            ),
            (
                "contradictory botId between top-level and deepLink",
                [
                    "aps": [
                        "alert": ["title": "Planner", "body": "Hi"],
                        "interruption-level": "time-sensitive",
                        "category": "URGENT_BOT_ALERT",
                    ],
                    "alertId": "alt_1",
                    "botId": "planner",
                    "deepLink": "automationmobile://bot/journal?alert=alt_1",
                ]
            ),
            (
                "contradictory alertId between top-level and deepLink",
                [
                    "aps": [
                        "alert": ["title": "Planner", "body": "Hi"],
                        "interruption-level": "time-sensitive",
                        "category": "URGENT_BOT_ALERT",
                    ],
                    "alertId": "alt_1",
                    "botId": "planner",
                    "deepLink": "automationmobile://bot/planner?alert=alt_different",
                ]
            ),
            (
                "contradictory threadId between top-level and deepLink",
                [
                    "aps": [
                        "alert": ["title": "Planner", "body": "Hi"],
                        "interruption-level": "time-sensitive",
                        "category": "URGENT_BOT_ALERT",
                    ],
                    "alertId": "alt_1",
                    "botId": "planner",
                    "threadId": "thread-planner-1",
                    "deepLink": "automationmobile://bot/planner?alert=alt_1&threadId=thread-other",
                ]
            ),
            (
                "missing body",
                [
                    "aps": [
                        "alert": ["title": "Planner", "body": "   "],
                        "interruption-level": "time-sensitive",
                        "category": "URGENT_BOT_ALERT",
                    ],
                    "alertId": "alt_1",
                    "botId": "planner",
                ]
            ),
        ]

        for testCase in rejectedPayloads {
            XCTAssertNil(
                UrgentAlertParser.parseAPNsUserInfo(testCase.payload, receivedAt: fixedDate),
                "Expected nil for rejected payload: \(testCase.name)"
            )
        }
    }

    func testNotificationActionIdentifierMappingAndSpokenSummary() {
        XCTAssertEqual(
            UrgentAlertAction.from(notificationActionIdentifier: UrgentAlertAction.defaultNotificationActionIdentifier),
            .openCard
        )
        XCTAssertEqual(
            UrgentAlertAction.from(notificationActionIdentifier: UrgentAlert.readAloudActionIdentifier),
            .readAloud
        )
        XCTAssertEqual(
            UrgentAlertAction.from(notificationActionIdentifier: UrgentAlert.replyByVoiceActionIdentifier),
            .replyByVoice
        )
        XCTAssertNil(
            UrgentAlertAction.from(notificationActionIdentifier: UrgentAlertAction.dismissNotificationActionIdentifier)
        )

        let combined = UrgentAlert(id: "1", botId: "planner", title: "Planner", body: "Meeting moved to 3 PM.")
        XCTAssertEqual(combined.spokenSummary, "Planner. Meeting moved to 3 PM.")

        let prefixed = UrgentAlert(id: "2", botId: "planner", title: "Planner", body: "Planner says hello.")
        XCTAssertEqual(prefixed.spokenSummary, "Planner says hello.")

        let bodyOnly = UrgentAlert(id: "3", botId: "journal", title: "", body: "Time to reflect.")
        XCTAssertEqual(bodyOnly.spokenSummary, "Time to reflect.")
    }

    // MARK: - Auto-Read Routing Matrix & Speaker Safety (Finding 6)

    func testAutoReadRoutingMatrix() {
        XCTAssertTrue(UrgentAlertRoutingPolicy.shouldAutoReadOnTap(outputRoute: .airPods, action: .openCard))
        XCTAssertTrue(UrgentAlertRoutingPolicy.shouldAutoReadOnTap(outputRoute: .carBluetooth, action: .openCard))
        XCTAssertTrue(UrgentAlertRoutingPolicy.shouldAutoReadOnTap(outputRoute: .wiredHeadset, action: .openCard))
        XCTAssertFalse(UrgentAlertRoutingPolicy.shouldAutoReadOnTap(outputRoute: .phoneSpeaker, action: .openCard))
        XCTAssertFalse(UrgentAlertRoutingPolicy.shouldAutoReadOnTap(outputRoute: .unknown, action: .openCard))

        for route in AudioOutputRouteKind.allCases {
            XCTAssertTrue(UrgentAlertRoutingPolicy.shouldAutoReadOnTap(outputRoute: route, action: .readAloud))
            XCTAssertFalse(UrgentAlertRoutingPolicy.shouldAutoReadOnTap(outputRoute: route, action: .replyByVoice))
        }
    }

    func testFinding6_AmbiguousBluetoothSpeakersUSBAudioAndLineOutDefaultToUnknown() {
        // Known safe private/car routes
        XCTAssertEqual(
            UrgentAlertRoutingPolicy.classifyAudioOutputRoute(outputs: [("CarAudio", "CarPlay")]),
            .carBluetooth
        )
        XCTAssertEqual(
            UrgentAlertRoutingPolicy.classifyAudioOutputRoute(outputs: [("BluetoothA2DPOutput", "AirPods Pro")]),
            .airPods
        )
        XCTAssertEqual(
            UrgentAlertRoutingPolicy.classifyAudioOutputRoute(outputs: [("BluetoothHFP", "My Car HandsFree")]),
            .carBluetooth
        )
        XCTAssertEqual(
            UrgentAlertRoutingPolicy.classifyAudioOutputRoute(outputs: [("Headphones", "Wired Earbuds")]),
            .wiredHeadset
        )
        XCTAssertEqual(
            UrgentAlertRoutingPolicy.classifyAudioOutputRoute(outputs: [("Speaker", "Speaker")]),
            .phoneSpeaker
        )

        // Unsafe / ambiguous outputs MUST classify as .unknown (never auto-read!)
        let unsafeRoutes: [(String, String)] = [
            ("BluetoothA2DPOutput", "JBL Flip 6"),
            ("BluetoothA2DPOutput", "Conference Room Speaker"),
            ("BluetoothA2DPOutput", "Living Room"),
            ("BluetoothA2DPOutput", "BT-Audio"),
            ("BluetoothHFP", "Office Speakerphone"),
            ("BluetoothLEOutput", "Unknown Device"),
            ("USBAudio", "Desktop DAC"),
            ("LineOut", "Dock Line Out"),
            ("AirPlay", "Living Room HomePod"),
        ]
        for (portType, portName) in unsafeRoutes {
            let route = UrgentAlertRoutingPolicy.classifyAudioOutputRoute(outputs: [(portType, portName)])
            XCTAssertEqual(route, .unknown, "Expected .unknown for (\(portType), \(portName)), got \(route)")
            XCTAssertFalse(UrgentAlertRoutingPolicy.shouldAutoReadOnTap(outputRoute: route, action: .openCard))
        }
    }

    func testFinding6_PrePlaybackRouteRecheckAbortsAutoReadWhenRouteFlipsToSpeakerDuringSynthesis() async {
        let audioIO = StubVoiceAudioIO()
        let audioCues = StubAudioCueSink()
        let ttsClient = StubTTSClient()
        let routeAllowed = AtomicRouteFlag(allowed: true)

        // Simulate audio route flipping from AirPods -> phoneSpeaker right during TTS synthesis!
        await ttsClient.configure {
            routeAllowed.set(false)
        }

        let engine = makeVoiceEngine(audioIO: audioIO, audioCues: audioCues, ttsClient: ttsClient)
        let played = await engine.speakUrgentAlert(
            alertId: "alt_route_flip",
            text: "Private alert body",
            botId: "planner",
            isAutomatic: true,
            shouldProceedBeforePlayback: { routeAllowed.get() }
        )

        XCTAssertFalse(played, "Auto-read MUST abort when route flips to speaker before playback")
        let pcmChunks = await audioIO.playedPCMChunks
        let earcons = await audioCues.earcons
        let narrator = await audioCues.narratorLines
        let deactivations = await audioIO.deactivateCount
        let ttsCancels = await ttsClient.cancelAllCount
        let state = await engine.currentState()

        XCTAssertEqual(pcmChunks, 0)
        XCTAssertEqual(earcons, [])
        XCTAssertEqual(narrator, [])
        XCTAssertGreaterThanOrEqual(ttsCancels, 1)
        XCTAssertGreaterThanOrEqual(deactivations, 1)
        XCTAssertEqual(state.phase, .idle)
    }

    // MARK: - Mid-Conversation Non-Interruption Rule

    func testMidConversationNonInterruptionPolicy() {
        XCTAssertEqual(
            UrgentAlertRoutingPolicy.deliveryBehavior(
                isVoiceSessionActive: true,
                isSpeaking: true,
                activeBotId: "planner",
                alertBotId: "planner"
            ),
            .showPillDotAndQueueCard
        )
        XCTAssertEqual(
            UrgentAlertRoutingPolicy.deliveryBehavior(
                isVoiceSessionActive: true,
                isSpeaking: true,
                activeBotId: "journal",
                alertBotId: "planner"
            ),
            .showPillDotAndQueueCard
        )
        XCTAssertEqual(
            UrgentAlertRoutingPolicy.deliveryBehavior(
                isVoiceSessionActive: true,
                isSpeaking: false,
                activeBotId: "journal",
                alertBotId: "planner"
            ),
            .showPillDotAndQueueCard
        )
        XCTAssertEqual(
            UrgentAlertRoutingPolicy.deliveryBehavior(
                isVoiceSessionActive: true,
                isSpeaking: false,
                activeBotId: "planner",
                alertBotId: "planner"
            ),
            .presentCard
        )
        XCTAssertEqual(
            UrgentAlertRoutingPolicy.deliveryBehavior(
                isVoiceSessionActive: false,
                isSpeaking: false,
                activeBotId: "journal",
                alertBotId: "planner"
            ),
            .presentCard
        )
        XCTAssertTrue(UrgentAlertRoutingPolicy.shouldSuppressForegroundSound(isSpeaking: true))
        XCTAssertFalse(UrgentAlertRoutingPolicy.shouldSuppressForegroundSound(isSpeaking: false))
    }

    // MARK: - APNs Token Encoding & Environment Detection

    func testAPNsTokenHexEncodingAndMobileProvisionDetection() {
        let rawToken = Data([0x00, 0x0a, 0x1b, 0xfe, 0xff, 0x42])
        XCTAssertEqual(APNsTokenEncoder.hexString(from: rawToken), "000a1bfeff42")

        let devProfile = """
        BINARY_CMS_PREFIX
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>Entitlements</key>
            <dict>
                <key>aps-environment</key>
                <string>development</string>
            </dict>
        </dict>
        </plist>
        BINARY_CMS_SUFFIX
        """
        XCTAssertEqual(APNsEnvironment.detect(fromMobileProvisionData: Data(devProfile.utf8)), .sandbox)

        let prodProfile = devProfile.replacingOccurrences(of: "development", with: "production")
        XCTAssertEqual(APNsEnvironment.detect(fromMobileProvisionData: Data(prodProfile.utf8)), .production)
        XCTAssertNil(APNsEnvironment.detect(fromMobileProvisionData: Data("not a provisioning profile".utf8)))
    }

    // MARK: - SkirosAPIClient Device Registration & 409 Conflict (Finding 3)

    func testRegisterDeviceRequestPathHeadersAndJSONBody() async throws {
        let installationID = "550e8400-e29b-41d4-a716-446655440000"
        let syntheticToken = String(repeating: "ab", count: 32)
        let transport = StubPushTransport { _ in
            let responseJSON = """
            {
              "installationID": "\(installationID)",
              "apnsEnvironment": "sandbox",
              "registeredAt": "2026-12-18T20:15:01Z"
            }
            """
            return HTTPResponse(statusCode: 200, body: Data(responseJSON.utf8))
        }

        let client = try SkirosAPIClient(
            baseURLString: "https://server.example.ts.net",
            bearerToken: "synthetic-device-scope-token",
            http: transport
        )

        let payload = DeviceRegistrationRequest(
            deviceToken: syntheticToken,
            apnsEnvironment: .sandbox,
            bundleId: "com.tarantsov.automation.mobile",
            deviceName: "Synthetic iPhone",
            appVersion: "0.1.0",
            updatedAtRFC3339: "2026-12-18T20:15:00Z"
        )

        let result = try await client.registerDevice(installationID: installationID, request: payload)
        guard case .registered(let ack) = result else {
            XCTFail("Expected .registered, got \(result)")
            return
        }
        XCTAssertEqual(ack.installationID, installationID)
        XCTAssertEqual(ack.apnsEnvironment, .sandbox)
        XCTAssertEqual(ack.registeredAt, "2026-12-18T20:15:01Z")

        let requests = await transport.capturedRequests
        XCTAssertEqual(requests.count, 1)
        let captured = try XCTUnwrap(requests.first)
        XCTAssertEqual(captured.method, "PUT")
        XCTAssertEqual(
            captured.url.absoluteString,
            "https://server.example.ts.net/v1/mobile/devices/\(installationID)"
        )
        XCTAssertEqual(captured.headers["Authorization"], "Bearer synthetic-device-scope-token")
        XCTAssertEqual(captured.headers["Content-Type"], "application/json; charset=utf-8")

        let bodyData = try XCTUnwrap(captured.body)
        let decoded = try XCTUnwrap(try JSONSerialization.jsonObject(with: bodyData) as? [String: Any])
        XCTAssertEqual(decoded["deviceToken"] as? String, syntheticToken)
        XCTAssertEqual(decoded["apnsEnvironment"] as? String, "sandbox")
        XCTAssertEqual(decoded["bundleId"] as? String, "com.tarantsov.automation.mobile")
        XCTAssertEqual(decoded["deviceName"] as? String, "Synthetic iPhone")
        XCTAssertEqual(decoded["appVersion"] as? String, "0.1.0")
        XCTAssertEqual(decoded["updatedAt"] as? String, "2026-12-18T20:15:00Z")
        XCTAssertEqual(decoded.count, 6)
    }

    func testFinding3_SkirosAPIClientReturnsDistinctStaleConflictOutcome() async throws {
        let installationID = "550e8400-e29b-41d4-a716-446655440001"
        let request = DeviceRegistrationRequest(
            deviceToken: String(repeating: "cd", count: 32),
            apnsEnvironment: .production,
            bundleId: "com.tarantsov.automation.mobile",
            deviceName: "Synthetic iPhone",
            appVersion: "0.1.0",
            updatedAtRFC3339: "2026-12-18T20:15:00Z"
        )

        let staleTransport = StubPushTransport { _ in
            let body = """
            {
              "error": {
                "code": "stale_registration",
                "message": "Server holds newer registration.",
                "currentUpdatedAt": "2026-12-18T20:16:00Z"
              }
            }
            """
            return HTTPResponse(statusCode: 409, body: Data(body.utf8))
        }
        let staleClient = try SkirosAPIClient(
            baseURLString: "https://server.example.ts.net",
            bearerToken: "synthetic-token",
            http: staleTransport
        )
        let result = try await staleClient.registerDevice(installationID: installationID, request: request)
        guard case .staleConflict(let id, let code, _, let serverUpdatedAt) = result else {
            XCTFail("Expected .staleConflict, got \(result)")
            return
        }
        XCTAssertEqual(id, installationID)
        XCTAssertEqual(code, "stale_registration")
        XCTAssertEqual(HealthTimestampFormatter.formatRFC3339(serverUpdatedAt), "2026-12-18T20:16:00Z")
    }

    // MARK: - PushRegistrationCoordinator Tests (Findings 1, 2, 3)

    func testFirstLiveTokenRefreshesPersistedRegistrationOncePerLaunch() async {
        let token = String(repeating: "ab", count: 32)
        let server = "https://server.example.ts.net"
        let persistence = InMemoryPushRegistrationPersistence(initial: PersistedPushRegistration(
            lastUploadedToken: token, lastUploadedEnvironment: .sandbox, lastUploadedBaseURL: server
        ))
        let client = ScriptedPushClient { call in
            .registered(DeviceRegistrationResponse(
                installationID: call.installationID, apnsEnvironment: .sandbox, registeredAt: nil
            ))
        }
        let coordinator = PushRegistrationCoordinator(
            installationID: "550e8400-e29b-41d4-a716-446655440000",
            apnsEnvironment: .sandbox, client: client, persistence: persistence
        )
        await coordinator.configure(skirosBaseURL: server, bearerToken: "fixture")
        let beforeToken = await client.calls
        XCTAssertTrue(beforeToken.isEmpty)
        await coordinator.didRegisterDeviceToken(token, environment: .sandbox)
        await coordinator.didRegisterDeviceToken(token, environment: .sandbox)
        await coordinator.retryIfNeededOnForeground()
        let calls = await client.calls
        XCTAssertEqual(calls.map { $0.request.deviceToken }, [token])

        await coordinator.updateDeviceMetadata(PushDeviceMetadata(appVersion: "0.1.0 (8)"))
        await coordinator.didRegisterDeviceToken(token, environment: .sandbox)
        await coordinator.didRegisterDeviceToken(token, environment: .sandbox)
        let updated = await client.calls
        XCTAssertEqual(updated.map { $0.request.appVersion }, ["0.1.0", "0.1.0 (8)"])
    }

    func testFinding1_InFlightServerAReconfigToServerBDiscardsStale401AndRegistersServerB() async {
        let serverAStarted = SignalGate()
        let releaseServerA = SignalGate()
        let token = String(repeating: "aa", count: 32)

        let client = ScriptedPushClient { call in
            if call.baseURLString == "https://server-a.example.ts.net" {
                await serverAStarted.signal()
                await releaseServerA.wait()
                // Simulate Server A returning a late permanent 401 AFTER we already switched to Server B!
                throw SkirosAPIError.unauthorized(statusCode: 401, message: "Server A rejected")
            }
            return .registered(
                DeviceRegistrationResponse(
                    installationID: call.installationID,
                    apnsEnvironment: call.request.apnsEnvironment,
                    registeredAt: "2026-12-18T20:20:00Z"
                )
            )
        }

        let coordinator = PushRegistrationCoordinator(
            installationID: "inst-race-1",
            apnsEnvironment: .sandbox,
            client: client,
            clock: ImmediateClock(),
            persistence: InMemoryPushRegistrationPersistence()
        )

        await coordinator.configure(skirosBaseURL: "https://server-a.example.ts.net", bearerToken: "token-a")
        let serverATask = Task {
            await coordinator.didRegisterDeviceToken(token, environment: .sandbox)
        }
        await serverAStarted.wait()

        // Reconfigure to Server B while Server A's PUT is still in flight.
        await coordinator.configure(skirosBaseURL: "https://server-b.example.ts.net", bearerToken: "token-b")
        // Now release Server A's stale 401 response.
        await releaseServerA.signal()
        await serverATask.value

        let state = await coordinator.currentState()
        XCTAssertEqual(state.lastUploadedBaseURL, "https://server-b.example.ts.net")
        XCTAssertEqual(state.lastUploadedToken, token)
        XCTAssertFalse(state.hasPermanentUploadError, "Server A's stale 401 must NEVER block Server B")
        XCTAssertNil(state.skirosUploadError)
    }

    func testFinding2_SeparateErrorsFingerprintScoped422RecoveryAndTransientBackoff() async {
        let persistence = InMemoryPushRegistrationPersistence()
        let token1 = String(repeating: "11", count: 32)
        let token2 = String(repeating: "22", count: 32)
        let clock = ImmediateClock()

        let attemptCounter = AtomicCounter()
        let client = ScriptedPushClient { call in
            let n = attemptCounter.increment()
            // 1. Token 1 fails permanently with 422
            if call.request.deviceToken == token1 {
                throw SkirosAPIError.validationFailed(message: "Bad token1")
            }
            // 2. Token 2 fails transiently twice with 500, then succeeds on retry #3
            if n <= 3 {
                throw SkirosAPIError.serverError(statusCode: 500, message: "Transient \(n)")
            }
            return .registered(
                DeviceRegistrationResponse(
                    installationID: call.installationID,
                    apnsEnvironment: call.request.apnsEnvironment,
                    registeredAt: "2026-12-18T20:25:00Z"
                )
            )
        }

        let coordinator = PushRegistrationCoordinator(
            installationID: "inst-retry-1",
            apnsEnvironment: .sandbox,
            client: client,
            clock: clock,
            persistence: persistence,
            retryBackoffSchedule: [0.005, 0.01]
        )

        await coordinator.configure(skirosBaseURL: "https://server.example.ts.net", bearerToken: "dev-token")

        // Step A: token1 hits permanent 422 -> blocked for exact fingerprint.
        await coordinator.didRegisterDeviceToken(token1, environment: .sandbox)
        var state = await coordinator.currentState()
        XCTAssertTrue(state.hasPermanentUploadError)
        XCTAssertNotNil(state.skirosUploadError)
        XCTAssertNil(state.apnsRegistrationError)

        // APNs OS failure tracked separately from Skiros upload error.
        await coordinator.didFailAPNsRegistration(errorMessage: "APNs temporarily unavailable")
        state = await coordinator.currentState()
        XCTAssertEqual(state.apnsRegistrationError, "APNs temporarily unavailable")
        XCTAssertNotNil(state.skirosUploadError)

        // Repeated identical token1 callback clears APNs error ONLY — does NOT clear Skiros error or bypass 422 block.
        let callsBeforeRepeat = await client.calls.count
        await coordinator.didRegisterDeviceToken(token1, environment: .sandbox)
        state = await coordinator.currentState()
        XCTAssertNil(state.apnsRegistrationError)
        XCTAssertTrue(state.hasPermanentUploadError)
        let callsAfterRepeat = await client.calls.count
        XCTAssertEqual(callsAfterRepeat, callsBeforeRepeat)

        // Step B: Rotating to token2 automatically clears the token1 permanent block and runs bounded transient retry!
        await coordinator.didRegisterDeviceToken(token2, environment: .sandbox)
        // Wait briefly for the 0.005s + 0.01s bounded backoff retries to finish.
        try? await Task.sleep(nanoseconds: 120_000_000)

        state = await coordinator.currentState()
        XCTAssertEqual(state.lastUploadedToken, token2)
        XCTAssertNil(state.skirosUploadError)
        XCTAssertFalse(state.hasPermanentUploadError)
        let sleeps = await clock.sleepDurations
        XCTAssertEqual(sleeps, [0.005, 0.01])
    }

    func testFinding3_Coordinator409StaleRegistrationBumpsTimestampAndRetriesWithoutPersistingRejectedToken() async throws {
        let persistence = InMemoryPushRegistrationPersistence()
        let token = String(repeating: "33", count: 32)
        let serverTime = try XCTUnwrap(HealthTimestampFormatter.parseRFC3339("2026-12-18T20:30:00Z"))
        let counter = AtomicCounter()

        let client = ScriptedPushClient { call in
            if counter.increment() == 1 {
                return .staleConflict(
                    installationID: call.installationID,
                    code: "stale_registration",
                    message: "Clock behind server",
                    serverUpdatedAt: serverTime
                )
            }
            return .registered(
                DeviceRegistrationResponse(
                    installationID: call.installationID,
                    apnsEnvironment: call.request.apnsEnvironment,
                    registeredAt: "2026-12-18T20:30:02Z"
                )
            )
        }

        let coordinator = PushRegistrationCoordinator(
            installationID: "inst-409-1",
            apnsEnvironment: .production,
            client: client,
            clock: ImmediateClock(now: fixedDate),
            persistence: persistence
        )

        await coordinator.configure(skirosBaseURL: "https://server.example.ts.net", bearerToken: "dev-token")
        await coordinator.didRegisterDeviceToken(token, environment: .production)

        let calls = await client.calls
        XCTAssertEqual(calls.count, 2, "Should retry once with bumped monotonic updatedAt")
        let retryTimestamp = try XCTUnwrap(HealthTimestampFormatter.parseRFC3339(calls[1].request.updatedAt))
        XCTAssertGreaterThanOrEqual(retryTimestamp, serverTime.addingTimeInterval(1.0))

        let state = await coordinator.currentState()
        XCTAssertEqual(state.lastUploadedToken, token)
        XCTAssertNil(state.skirosUploadError)

        // Now verify: if retry ALSO returns 409, token MUST NOT be persisted as registered!
        let alwaysConflictPersistence = InMemoryPushRegistrationPersistence()
        let alwaysConflictClient = ScriptedPushClient { call in
            .staleConflict(
                installationID: call.installationID,
                code: "stale_registration",
                message: "Always stale",
                serverUpdatedAt: serverTime
            )
        }
        let failingCoordinator = PushRegistrationCoordinator(
            installationID: "inst-409-2",
            apnsEnvironment: .production,
            client: alwaysConflictClient,
            clock: ImmediateClock(now: fixedDate),
            persistence: alwaysConflictPersistence,
            retryBackoffSchedule: []
        )
        await failingCoordinator.configure(skirosBaseURL: "https://server.example.ts.net", bearerToken: "dev-token")
        await failingCoordinator.didRegisterDeviceToken(token, environment: .production)

        let failedState = await failingCoordinator.currentState()
        XCTAssertNil(failedState.lastUploadedToken, "Rejected 409 token must NEVER be persisted as registered")
        XCTAssertNotNil(failedState.skirosUploadError)
        XCTAssertNil(alwaysConflictPersistence.load().lastUploadedToken)
    }

    // MARK: - Bot Validation & VoiceSessionEngine Coordination (Findings 4 & 5)

    func testUnknownBotRejectedButLegacyT3MetadataDoesNotControlRouting() {
        var store = UrgentAlertStore()

        let unknownAlert = UrgentAlert(id: "a1", botId: "unknown-bot", title: "Ghost", body: "Hello")
        let effect1 = store.receiveUserAction(
            unknownAlert,
            action: .replyByVoice,
            isVoiceSessionActive: false,
            isSpeaking: false,
            isCapturingAudio: false,
            activeBotId: "planner",
            outputRoute: .airPods,
            bots: syntheticBots
        )
        if case .presentValidationError(let alert, _) = effect1 {
            XCTAssertEqual(alert.id, "a1")
        } else {
            XCTFail("Expected .presentValidationError for unknown bot, got \(effect1)")
        }

        let wrongThreadAlert = UrgentAlert(
            id: "a2",
            botId: "planner",
            environmentId: "env-synth-1",
            threadId: "thread-wrong-999",
            title: "Planner",
            body: "Check"
        )
        let effect2 = store.receiveUserAction(
            wrongThreadAlert,
            action: .replyByVoice,
            isVoiceSessionActive: false,
            isSpeaking: false,
            isCapturingAudio: false,
            activeBotId: "planner",
            outputRoute: .airPods,
            bots: syntheticBots
        )
        XCTAssertEqual(effect2, .switchAndReplyByVoice(alert: wrongThreadAlert, bot: syntheticBots[0]))

        let wrongEnvAlert = UrgentAlert(
            id: "a3",
            botId: "planner",
            environmentId: "env-other-999",
            threadId: "thread-planner-1",
            title: "Planner",
            body: "Check"
        )
        let effect3 = store.receiveUserAction(
            wrongEnvAlert,
            action: .replyByVoice,
            isVoiceSessionActive: false,
            isSpeaking: false,
            isCapturingAudio: false,
            activeBotId: "planner",
            outputRoute: .airPods,
            bots: syntheticBots
        )
        XCTAssertEqual(effect3, .switchAndReplyByVoice(alert: wrongEnvAlert, bot: syntheticBots[0]))
    }

    func testFinding4_StartListeningForBotIsIdempotentAndDoesNotSendDraftOrUndoDiscard() async {
        let scribe = StubScribeSession()
        let transport = StubT3Transport()
        let engine = makeVoiceEngine(scribe: scribe, transport: transport)

        // Start listening on planner and accumulate a draft.
        let started1 = await engine.startListeningForBot(id: "planner")
        XCTAssertTrue(started1)
        await scribe.emit(.partial("Draft note on planner"))
        try? await Task.sleep(nanoseconds: 20_000_000)

        // Calling startListeningForBot on planner again MUST NOT send the draft (unlike tapOrb!).
        let started2 = await engine.startListeningForBot(id: "planner")
        XCTAssertTrue(started2)
        let dispatched = await transport.dispatchedMessages
        XCTAssertTrue(dispatched.isEmpty, "startListeningForBot must NEVER accidentally send an active draft")

        // Switching to journal via startListeningForBot parks planner's draft and starts listening on journal.
        let startedJournal = await engine.startListeningForBot(id: "journal")
        XCTAssertTrue(startedJournal)
        let state = await engine.currentState()
        XCTAssertEqual(state.activeBot?.id, "journal")
        XCTAssertEqual(state.phase, .listening(hasDraft: false))
        XCTAssertTrue(state.bots.first(where: { $0.id == "planner" })?.hasParkedDraft == true)

        // Unknown bot returns false without altering active bot.
        let startedUnknown = await engine.startListeningForBot(id: "nonexistent")
        XCTAssertFalse(startedUnknown)
        let afterUnknown = await engine.currentState()
        XCTAssertEqual(afterUnknown.activeBot?.id, "journal")
    }

    func testFinding5_SingleOwnerAudioCoordinationPausesCaptureAndDeactivatesAfterAlert() async {
        let audioIO = StubVoiceAudioIO()
        let audioCues = StubAudioCueSink()
        let ttsClient = StubTTSClient()
        let scribe = StubScribeSession()
        let engine = makeVoiceEngine(audioIO: audioIO, audioCues: audioCues, ttsClient: ttsClient, scribe: scribe)

        // 1. From idle: explicit alert playback finishes back in .idle and deactivates audio session!
        let playedFromIdle = await engine.speakUrgentAlert(
            alertId: "alt_idle",
            text: "Idle alert",
            botId: "planner",
            isAutomatic: false
        )
        XCTAssertTrue(playedFromIdle)
        let stateAfterIdle = await engine.currentState()
        XCTAssertEqual(stateAfterIdle.phase, .idle)
        let deactAfterIdle = await audioIO.deactivateCount
        XCTAssertEqual(deactAfterIdle, 1)

        // 2. While actively capturing mic with a draft:
        //    - Automatic alert MUST NOT interrupt capture!
        //    - Explicit Read aloud MUST pause capture first (preserving draft!), speak, restore .paused(hasDraft: true), and deactivate audio!
        _ = await engine.startListeningForBot(id: "planner")
        await scribe.emit(.partial("Important thought in progress"))
        try? await Task.sleep(nanoseconds: 20_000_000)

        let autoWhileRecording = await engine.speakUrgentAlert(
            alertId: "alt_auto_rec",
            text: "Should not interrupt mic",
            botId: "planner",
            isAutomatic: true
        )
        XCTAssertFalse(autoWhileRecording, "Automatic alert must NEVER interrupt active mic capture")
        let stillCapturing = await audioIO.isCapturing
        XCTAssertTrue(stillCapturing)

        let explicitWhileRecording = await engine.speakUrgentAlert(
            alertId: "alt_explicit_rec",
            text: "Explicit alert read",
            botId: "planner",
            isAutomatic: false
        )
        XCTAssertTrue(explicitWhileRecording)
        let capturingAfterExplicit = await audioIO.isCapturing
        XCTAssertFalse(capturingAfterExplicit, "Mic capture must be stopped before playing alert")
        let stateAfterExplicit = await engine.currentState()
        XCTAssertEqual(stateAfterExplicit.phase, .paused(hasDraft: true, undoDiscardDeadline: nil))
        XCTAssertEqual(stateAfterExplicit.liveDraftText, "Important thought in progress")
        let deactAfterExplicit = await audioIO.deactivateCount
        XCTAssertGreaterThanOrEqual(deactAfterExplicit, 2)
    }

    // MARK: - Multi-Alert Queue, Explicit Actions & Dismiss Promotion (Finding 7)

    func testFinding7_MultiAlertQueuePreservesMultipleAlertsExplicitActionsAndDismissPromotesNext() {
        var store = UrgentAlertStore()

        let alert1 = UrgentAlert(id: "alt_1", botId: "planner", title: "Planner", body: "First alert")
        let alert2 = UrgentAlert(id: "alt_2", botId: "planner", title: "Planner", body: "Second alert")
        let alert3 = UrgentAlert(id: "alt_3", botId: "journal", title: "Journal", body: "Journal alert")

        // While actively speaking on journal, three passive alerts arrive (two for planner, one for journal).
        XCTAssertEqual(
            store.receivePassiveForeground(
                alert1,
                isVoiceSessionActive: true,
                isSpeaking: true,
                activeBotId: "journal",
                bots: syntheticBots
            ),
            .queued
        )
        XCTAssertEqual(
            store.receivePassiveForeground(
                alert2,
                isVoiceSessionActive: true,
                isSpeaking: true,
                activeBotId: "journal",
                bots: syntheticBots
            ),
            .queued
        )
        XCTAssertEqual(
            store.receivePassiveForeground(
                alert3,
                isVoiceSessionActive: true,
                isSpeaking: true,
                activeBotId: "journal",
                bots: syntheticBots
            ),
            .queued
        )

        XCTAssertEqual(store.queuedAlerts.map(\.id), ["alt_1", "alt_2", "alt_3"])
        XCTAssertEqual(store.unreadBotIds, ["planner", "journal"])

        // Switching to planner pops ONLY alert1, leaving alert2 for planner and alert3 for journal!
        let revealed1 = store.revealNextQueuedAlert(forBotId: "planner", bots: syntheticBots)
        XCTAssertEqual(revealed1?.alert.id, "alt_1")
        XCTAssertEqual(store.activeAlert?.id, "alt_1")
        XCTAssertEqual(store.unreadBotIds, ["planner", "journal"])

        // Dismissing alert1 removes ONLY alert1 and promotes alert2 (NEVER wiping alert2 or alert3!).
        let promoted = store.dismissActiveAlert(bots: syntheticBots)
        XCTAssertEqual(promoted?.alert.id, "alt_2")
        XCTAssertEqual(store.activeAlert?.id, "alt_2")
        XCTAssertEqual(store.unreadBotIds, ["journal"])

        // Explicit .readAloud from Notification Center while speaking on another bot IS honored (not swallowed)!
        let explicitAlert = UrgentAlert(id: "alt_4", botId: "journal", title: "Journal", body: "Read me now")
        let explicitEffect = store.receiveUserAction(
            explicitAlert,
            action: .readAloud,
            isVoiceSessionActive: true,
            isSpeaking: true,
            isCapturingAudio: false,
            activeBotId: "planner",
            outputRoute: .phoneSpeaker,
            bots: syntheticBots
        )
        if case .switchAndReadAloud(let resolved, let bot, let isAutomatic) = explicitEffect {
            XCTAssertEqual(resolved.id, "alt_4")
            XCTAssertEqual(bot.id, "journal")
            XCTAssertFalse(isAutomatic)
        } else {
            XCTFail("Expected .switchAndReadAloud for explicit user action, got \(explicitEffect)")
        }
        // Previously active alert2 was preserved in the queue rather than dropped!
        XCTAssertTrue(store.queuedAlerts.contains(where: { $0.id == "alt_2" }))
    }

    // MARK: - Bounded Recent Alerts Cache for ID-Only Deep Links (Finding 8)

    func testFinding8_IDOnlyDeepLinkResolvesCachedTitleBodyAndThreadMetadata() throws {
        var store = UrgentAlertStore(maxCachedAlerts: 3)

        let richPush = UrgentAlert(
            id: "alt_cached_1",
            botId: "planner",
            environmentId: "env-synth-1",
            threadId: "thread-planner-1",
            title: "Schedule Conflict",
            body: "2 PM review overlaps with transit."
        )
        _ = store.receivePassiveForeground(
            richPush,
            isVoiceSessionActive: true,
            isSpeaking: true,
            activeBotId: "journal",
            bots: syntheticBots
        )

        // Later an ID-only deep link arrives (empty title & body, no threadId).
        let idOnlyURL = try XCTUnwrap(URL(string: "automationmobile://bot/planner?alert=alt_cached_1"))
        let idOnlyAlert = try XCTUnwrap(UrgentAlertParser.parseDeepLink(idOnlyURL))
        XCTAssertEqual(idOnlyAlert.title, "")
        XCTAssertEqual(idOnlyAlert.body, "")

        let effect = store.receiveUserAction(
            idOnlyAlert,
            action: .openCard,
            isVoiceSessionActive: false,
            isSpeaking: false,
            isCapturingAudio: false,
            activeBotId: "planner",
            outputRoute: .phoneSpeaker,
            bots: syntheticBots
        )
        guard case .presentCard(let resolved, _) = effect else {
            XCTFail("Expected .presentCard, got \(effect)")
            return
        }
        XCTAssertEqual(resolved.title, "Schedule Conflict")
        XCTAssertEqual(resolved.body, "2 PM review overlaps with transit.")
        XCTAssertEqual(resolved.threadId, "thread-planner-1")
        XCTAssertEqual(resolved.environmentId, "env-synth-1")

        // Verify cache bound (maxCachedAlerts == 3) evicts oldest entry.
        for i in 2...4 {
            _ = store.receivePassiveForeground(
                UrgentAlert(id: "alt_cached_\(i)", botId: "planner", title: "T\(i)", body: "B\(i)"),
                isVoiceSessionActive: true,
                isSpeaking: true,
                activeBotId: "journal",
                bots: syntheticBots
            )
        }
        XCTAssertEqual(store.cachedAlertCount, 3)
        XCTAssertNil(store.cachedAlert(id: "alt_cached_1"))
        XCTAssertNotNil(store.cachedAlert(id: "alt_cached_4"))
    }

    // MARK: - Cold-Launch Passive vs User Action Buffering (Finding 10)

    func testFinding10_ColdLaunchBufferKeepsPassiveForegroundSeparateFromUserTaps() {
        var buffer = ColdLaunchNotificationBuffer()
        let passiveAlert = UrgentAlert(id: "alt_passive", botId: "planner", title: "Planner", body: "Foreground arrival")
        let tappedAlert = UrgentAlert(id: "alt_tapped", botId: "journal", title: "Journal", body: "User tapped")
        let tokenData = Data([0xde, 0xad, 0xbe, 0xef])

        buffer.bufferDeviceToken(tokenData)
        buffer.bufferPassiveForegroundAlert(passiveAlert)
        buffer.bufferUserAlertAction(tappedAlert, action: .readAloud)

        let drained = buffer.drain()
        XCTAssertEqual(drained.deviceToken, tokenData)
        XCTAssertEqual(drained.passiveForegroundAlerts, [passiveAlert])
        XCTAssertEqual(drained.userAlertActions, [QueuedUrgentAlert(alert: tappedAlert, pendingAction: .readAloud)])

        // Second drain is empty.
        let secondDrain = buffer.drain()
        XCTAssertNil(secondDrain.deviceToken)
        XCTAssertTrue(secondDrain.passiveForegroundAlerts.isEmpty)
        XCTAssertTrue(secondDrain.userAlertActions.isEmpty)
    }

    // MARK: - Re-check Regression Tests

    func testRecheck_SpeakerBluetoothClassificationsAndStrictContradictoryParsers() throws {
        // Jabra Speak 510 & Beats Pill are speakers -> MUST classify as .unknown (no auto-read)!
        XCTAssertEqual(
            UrgentAlertRoutingPolicy.classifyAudioOutputRoute(outputs: [("BluetoothA2DPOutput", "Jabra Speak 510")]),
            .unknown
        )
        XCTAssertEqual(
            UrgentAlertRoutingPolicy.classifyAudioOutputRoute(outputs: [("BluetoothA2DPOutput", "Beats Pill")]),
            .unknown
        )
        XCTAssertEqual(
            UrgentAlertRoutingPolicy.classifyAudioOutputRoute(outputs: [("BluetoothA2DPOutput", "Beats Fit Pro")]),
            .airPods
        )
        XCTAssertEqual(
            UrgentAlertRoutingPolicy.classifyAudioOutputRoute(outputs: [("BluetoothA2DPOutput", "Jabra Elite 8")]),
            .airPods
        )

        // Contradictory camelCase vs snake_case keys MUST fail parsing!
        let conflictingPayload: [AnyHashable: Any] = [
            "aps": [
                "alert": ["title": "Planner", "body": "Check"],
                "interruption-level": "time-sensitive",
                "category": "URGENT_BOT_ALERT",
            ],
            "alertId": "alt_one",
            "alert_id": "alt_two",
            "botId": "planner",
        ]
        XCTAssertNil(UrgentAlertParser.parseAPNsUserInfo(conflictingPayload))

        // Duplicate contradictory URL query params MUST fail parsing!
        let conflictingURL = try XCTUnwrap(URL(string: "automationmobile://bot/planner?alert=alt_one&alert=alt_two"))
        XCTAssertNil(UrgentAlertParser.parseDeepLink(conflictingURL))
    }

    func testRecheck_RevealNextQueuedAlertPreservesUndismissedActiveAndCacheIsolatesBots() throws {
        var store = UrgentAlertStore()
        let alertA = UrgentAlert(id: "alt_a", botId: "planner", title: "Planner Secret", body: "Planner body")
        let alertB = UrgentAlert(id: "alt_b", botId: "journal", title: "Journal Note", body: "Journal body")

        // A is active on planner; B is queued for journal.
        _ = store.receiveUserAction(
            alertA,
            action: .openCard,
            isVoiceSessionActive: false,
            isSpeaking: false,
            isCapturingAudio: false,
            activeBotId: "planner",
            outputRoute: .phoneSpeaker,
            bots: syntheticBots
        )
        _ = store.receivePassiveForeground(
            alertB,
            isVoiceSessionActive: true,
            isSpeaking: true,
            activeBotId: "planner",
            bots: syntheticBots
        )
        XCTAssertEqual(store.activeAlert?.id, "alt_a")

        // Revealing B MUST requeue undismissed A instead of losing it!
        let revealed = store.revealNextQueuedAlert(forBotId: "journal", bots: syntheticBots)
        XCTAssertEqual(revealed?.alert.id, "alt_b")
        XCTAssertEqual(store.activeAlert?.id, "alt_b")
        XCTAssertTrue(store.queuedAlerts.contains(where: { $0.alert.id == "alt_a" }))

        // Cross-bot ID reuse MUST NOT leak Planner's cached body into Journal!
        let crossBotURL = try XCTUnwrap(URL(string: "automationmobile://bot/journal?alert=alt_a"))
        let crossBotAlert = try XCTUnwrap(UrgentAlertParser.parseDeepLink(crossBotURL))
        let crossEffect = store.receiveUserAction(
            crossBotAlert,
            action: .openCard,
            isVoiceSessionActive: false,
            isSpeaking: false,
            isCapturingAudio: false,
            activeBotId: "journal",
            outputRoute: .phoneSpeaker,
            bots: syntheticBots
        )
        if case .presentCard(let resolved, _) = crossEffect {
            XCTAssertEqual(resolved.botId, "journal")
            XCTAssertEqual(resolved.body, "", "Cached Planner body must never leak across bot boundaries")
        } else {
            XCTFail("Expected .presentCard, got \(crossEffect)")
        }
    }

    func testRecheck_PushRetryLimitsAndStopDuringInFlightPut() async throws {
        let fixedDate = Date(timeIntervalSince1970: 1_750_000_000)
        let serverTime = fixedDate.addingTimeInterval(30)
        let token = String(repeating: "c", count: 64)

        // 1. Persistent 409 MUST stop after 2 PUTs total (initial + 1 bumped retry), never 8!
        let conflictClient = ScriptedPushClient { call in
            .staleConflict(
                installationID: call.installationID,
                code: "stale_registration",
                message: "Still stale",
                serverUpdatedAt: serverTime
            )
        }
        let conflictCoordinator = PushRegistrationCoordinator(
            installationID: "inst-409-cap",
            apnsEnvironment: .production,
            client: conflictClient,
            clock: ImmediateClock(now: fixedDate),
            persistence: InMemoryPushRegistrationPersistence(),
            retryBackoffSchedule: [2.0, 10.0, 30.0]
        )
        await conflictCoordinator.configure(skirosBaseURL: "https://server.example.ts.net", bearerToken: "tok")
        await conflictCoordinator.didRegisterDeviceToken(token, environment: .production)
        let conflictCalls = await conflictClient.calls
        XCTAssertEqual(conflictCalls.count, 2, "Persistent 409 must cap at 2 PUTs total")

        // 2. Repeated identical APNs callbacks during backoff MUST NOT fire immediate PUTs!
        let transientClient = ScriptedPushClient { _ in
            throw URLError(.timedOut)
        }
        let clock = ControlledPushClock(now: fixedDate)
        let backoffCoordinator = PushRegistrationCoordinator(
            installationID: "inst-backoff-cap",
            apnsEnvironment: .production,
            client: transientClient,
            clock: clock,
            persistence: InMemoryPushRegistrationPersistence(),
            retryBackoffSchedule: [2.0, 10.0, 30.0]
        )
        await backoffCoordinator.configure(skirosBaseURL: "https://server.example.ts.net", bearerToken: "tok")
        await backoffCoordinator.didRegisterDeviceToken(token, environment: .production)
        for _ in 0..<4 {
            await backoffCoordinator.didRegisterDeviceToken(token, environment: .production)
        }
        let backoffCalls = await transientClient.calls
        XCTAssertEqual(backoffCalls.count, 1, "Identical callbacks during active backoff must not bypass retry timer")
        await backoffCoordinator.stop()

        // 3. Calling stop() during an in-flight PUT MUST NOT spawn a follow-up upload or persist success!
        let gate = AsyncGate()
        let persistence = InMemoryPushRegistrationPersistence()
        let gatedClient = ScriptedPushClient { call in
            await gate.wait()
            return .registered(
                DeviceRegistrationResponse(
                    installationID: call.installationID,
                    apnsEnvironment: call.request.apnsEnvironment,
                    registeredAt: "2026-12-19T00:00:00Z"
                )
            )
        }
        let stopCoordinator = PushRegistrationCoordinator(
            installationID: "inst-stop-guard",
            apnsEnvironment: .production,
            client: gatedClient,
            clock: ImmediateClock(now: fixedDate),
            persistence: persistence
        )
        await stopCoordinator.configure(skirosBaseURL: "https://server.example.ts.net", bearerToken: "tok")
        let uploadTask = Task {
            await stopCoordinator.didRegisterDeviceToken(token, environment: .production)
        }
        await gate.waitUntilEntered()
        await stopCoordinator.stop()
        await gate.open()
        await uploadTask.value
        try? await Task.sleep(nanoseconds: 25_000_000)

        let stopCalls = await gatedClient.calls
        XCTAssertEqual(stopCalls.count, 1, "stop() during PUT must not trigger a second upload")
        XCTAssertNil(persistence.load().lastUploadedToken, "stop() during PUT must not persist stale success")
    }
}

private actor ControlledPushClock: VoiceClock {
    nonisolated let now: Date
    private var continuations: [CheckedContinuation<Void, Error>] = []

    init(now: Date) {
        self.now = now
    }

    func sleep(for duration: TimeInterval) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                continuations.append(cont)
            }
        } onCancel: {
            Task { await self.cancelAll() }
        }
    }

    private func cancelAll() {
        let pending = continuations
        continuations.removeAll()
        for cont in pending {
            cont.resume(throwing: CancellationError())
        }
    }
}

private actor AsyncGate {
    private var isOpen = false
    private var hasEntered = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var enterWaiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        hasEntered = true
        let enterers = enterWaiters
        enterWaiters.removeAll()
        enterers.forEach { $0.resume() }
        if isOpen { return }
        await withCheckedContinuation { cont in
            waiters.append(cont)
        }
    }

    func waitUntilEntered() async {
        if hasEntered { return }
        await withCheckedContinuation { cont in
            enterWaiters.append(cont)
        }
    }

    func open() {
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        pending.forEach { $0.resume() }
    }
}

private final class AtomicCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func increment() -> Int {
        lock.withLock {
            value += 1
            return value
        }
    }
}
