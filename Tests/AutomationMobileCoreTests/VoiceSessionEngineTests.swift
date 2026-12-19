import Foundation
import XCTest
@testable import AutomationMobileCore

// MARK: - Deterministic Fake Clock & Timeline Test Doubles

private final class FakeVoiceClock: VoiceClock, @unchecked Sendable {
    private struct Sleeper {
        let id: UUID
        let deadline: Date
        let continuation: CheckedContinuation<Void, Error>
    }

    private let lock = NSLock()
    private var currentTime: Date
    private var sleepers: [Sleeper] = []

    init(start: Date = Date(timeIntervalSince1970: 1_700_000_000)) {
        self.currentTime = start
    }

    var now: Date {
        lock.withLock { currentTime }
    }

    var elapsed: TimeInterval {
        lock.withLock { currentTime.timeIntervalSince1970 - 1_700_000_000 }
    }

    func sleep(for duration: TimeInterval) async throws {
        guard duration > 0 else { return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.lock()
                if Task.isCancelled {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                let deadline = currentTime.addingTimeInterval(duration)
                sleepers.append(Sleeper(id: id, deadline: deadline, continuation: continuation))
                sleepers.sort { $0.deadline < $1.deadline }
                lock.unlock()
            }
        } onCancel: {
            self.cancelSleeper(id: id)
        }
    }

    private func cancelSleeper(id: UUID) {
        let removed: Sleeper? = lock.withLock {
            guard let idx = sleepers.firstIndex(where: { $0.id == id }) else { return nil }
            return sleepers.remove(at: idx)
        }
        removed?.continuation.resume(throwing: CancellationError())
    }

    /// Advances virtual time step-by-step, waking sleepers in exact chronological order
    /// and letting engine tasks process each wake before advancing further.
    func advance(by seconds: TimeInterval) async {
        let target = lock.withLock { currentTime.addingTimeInterval(seconds) }

        while true {
            await settleTasks()
            let nextDue: Sleeper? = lock.withLock {
                guard let first = sleepers.first, first.deadline <= target else {
                    currentTime = target
                    return nil
                }
                currentTime = first.deadline
                return sleepers.removeFirst()
            }
            guard let nextDue else { break }
            nextDue.continuation.resume()
            await settleTasks()
        }
        await settleTasks()
    }

    func settleTasks(iterations: Int = 20) async {
        for _ in 0..<iterations {
            await Task.yield()
        }
    }

    var pendingSleeperCount: Int {
        lock.withLock { sleepers.count }
    }

    func waitUntil(
        timeoutSeconds: TimeInterval = 1.0,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ predicate: () async -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if await predicate() {
                return
            }
            try? await Task.sleep(nanoseconds: 1_000_000) // 1 ms real wait for actor task handoff
        }
        let finalResult = await predicate()
        XCTAssertTrue(finalResult, "Timed out waiting for condition", file: file, line: line)
    }
}

private struct TimelineEntry: Equatable, Sendable {
    let time: TimeInterval
    let kind: String
}

private final class TimelineRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private let clock: FakeVoiceClock
    private var entries: [TimelineEntry] = []

    init(clock: FakeVoiceClock) {
        self.clock = clock
    }

    func record(_ kind: String) {
        let t = (clock.elapsed * 1000).rounded() / 1000
        lock.withLock {
            entries.append(TimelineEntry(time: t, kind: kind))
        }
    }

    func snapshot() -> [TimelineEntry] {
        lock.withLock { entries }
    }
}

private final class FakeAudioCueSink: AudioCueSink, @unchecked Sendable {
    private let lock = NSLock()
    private let recorder: TimelineRecorder
    private var suspendNarratorText: String?
    private var narratorGate: CheckedContinuation<Void, Never>?
    private var narratorWaiting = false

    init(recorder: TimelineRecorder) {
        self.recorder = recorder
    }

    func suspendNextNarrator(matching text: String) {
        lock.withLock { suspendNarratorText = text }
    }

    var isNarratorSuspended: Bool {
        lock.withLock { narratorWaiting }
    }

    func releaseSuspendedNarrator() {
        let gate: CheckedContinuation<Void, Never>? = lock.withLock {
            narratorWaiting = false
            let existing = narratorGate
            narratorGate = nil
            return existing
        }
        gate?.resume()
    }

    func playEarcon(_ earcon: AudioEarcon) async {
        guard !Task.isCancelled else { return }
        recorder.record("earcon:\(earcon.rawValue)")
    }

    func playSoftTick() async {
        guard !Task.isCancelled else { return }
        recorder.record("softTick")
    }

    func speakNarrator(_ text: String) async {
        guard !Task.isCancelled else { return }
        recorder.record("narrator:\(text)")
        let shouldSuspend: Bool = lock.withLock {
            if suspendNarratorText == text {
                suspendNarratorText = nil
                return true
            }
            return false
        }
        if shouldSuspend {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                lock.withLock {
                    narratorWaiting = true
                    narratorGate = continuation
                }
            }
        }
    }

    func stopNarrator() async {
        recorder.record("stopNarrator")
    }
}

private final class FakeVoiceAudioIO: VoiceAudioIO, @unchecked Sendable {
    private let lock = NSLock()
    private let recorder: TimelineRecorder
    private var _isCapturing = false
    private var _deactivatedCount = 0
    private var _pcmHandler: (@Sendable (Data) -> Void)?
    private var _onsetHandler: (@Sendable () -> Void)?

    init(recorder: TimelineRecorder) {
        self.recorder = recorder
    }

    var isCapturing: Bool { lock.withLock { _isCapturing } }
    var deactivatedCount: Int { lock.withLock { _deactivatedCount } }

    func emitPCM(_ data: Data) {
        let handler = lock.withLock { _pcmHandler }
        handler?(data)
    }

    func triggerLocalSpeechOnset() {
        let handler = lock.withLock { _onsetHandler }
        handler?()
    }

    func startCapture(onPCM16k: @escaping @Sendable (Data) -> Void) async throws {
        try await startCapture(onPCM16k: onPCM16k, onLocalSpeechOnset: nil)
    }

    func startCapture(
        onPCM16k: @escaping @Sendable (Data) -> Void,
        onLocalSpeechOnset: (@Sendable () -> Void)?
    ) async throws {
        try Task.checkCancellation()
        lock.withLock {
            _isCapturing = true
            _pcmHandler = onPCM16k
            _onsetHandler = onLocalSpeechOnset
        }
        recorder.record("mic:start")
    }

    func stopCapture() async {
        let wasCapturing = lock.withLock {
            let prev = _isCapturing
            _isCapturing = false
            _pcmHandler = nil
            _onsetHandler = nil
            return prev
        }
        if wasCapturing {
            recorder.record("mic:stop")
        }
    }

    func playPCM24kStream(_ stream: AsyncThrowingStream<Data, Error>) async throws {
        recorder.record("ttsPlay:start")
        for try await _ in stream {
            if Task.isCancelled { throw CancellationError() }
        }
        recorder.record("ttsPlay:end")
    }

    func stopPlayback() async {
        // No-op beyond cancellation in fake audio IO.
    }

    func deactivateSession() async {
        lock.withLock { _deactivatedCount += 1 }
        recorder.record("audio:deactivate")
    }
}

private actor FakeScribeSession: ScribeSessionProtocol {
    private var continuation: AsyncStream<ScribeEvent>.Continuation?
    private(set) var started = false
    private(set) var stopped = false
    private(set) var commitCount = 0
    var shouldFailStart: Bool
    var autoEmitOnCommit: String? = ""
    var emitCommitAutomatically = true
    var stallSendAudio = false
    private var sendAudioWaiters: [CheckedContinuation<Void, Never>] = []

    init(shouldFailStart: Bool = false) {
        self.shouldFailStart = shouldFailStart
    }

    func setShouldFailStart(_ value: Bool) { shouldFailStart = value }
    func setAutoEmitOnCommit(_ text: String?) { autoEmitOnCommit = text }
    func setEmitCommitAutomatically(_ value: Bool) { emitCommitAutomatically = value }
    func setStallSendAudio(_ value: Bool) { stallSendAudio = value }

    func releaseStalledSendAudio() {
        let waiters = sendAudioWaiters
        sendAudioWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    func makeEventStream() -> AsyncStream<ScribeEvent> {
        AsyncStream { continuation in
            self.continuation = continuation
        }
    }

    func start() async throws {
        try Task.checkCancellation()
        if shouldFailStart {
            throw URLError(.cannotConnectToHost)
        }
        started = true
        continuation?.yield(.connected)
    }

    func sendAudio(_ pcm16kMono: Data) async {
        if stallSendAudio {
            await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    if Task.isCancelled {
                        continuation.resume()
                        return
                    }
                    sendAudioWaiters.append(continuation)
                }
            } onCancel: {
                Task { await self.releaseStalledSendAudio() }
            }
        }
    }

    func commit() async {
        commitCount += 1
        if emitCommitAutomatically, let text = autoEmitOnCommit {
            continuation?.yield(.committed(text))
        }
    }

    func stop() async {
        stopped = true
        continuation?.finish()
    }

    func emit(_ event: ScribeEvent) {
        continuation?.yield(event)
    }
}

private final class FakeScribeFactory: ScribeSessionFactory, @unchecked Sendable {
    private let lock = NSLock()
    private var sessions: [FakeScribeSession] = []
    private var failAfterCount: Int?

    var latestSession: FakeScribeSession? {
        lock.withLock { sessions.last }
    }

    var sessionCount: Int {
        lock.withLock { sessions.count }
    }

    func failSessions(startingAt index: Int?) {
        lock.withLock { failAfterCount = index }
    }

    func makeSession() -> any ScribeSessionProtocol {
        let shouldFail: Bool = lock.withLock {
            let idx = sessions.count
            if let limit = failAfterCount {
                return idx >= limit
            }
            return false
        }
        let session = FakeScribeSession(shouldFailStart: shouldFail)
        lock.withLock { sessions.append(session) }
        return session
    }
}

private actor FakeT3Transport: T3VoiceTransport {
    struct DispatchedMessage: Equatable, Sendable {
        let threadId: String
        let text: String
        let commandId: String
        let messageId: String
    }

    var isConnected: Bool = true
    var shouldFailConnect = false
    var shouldFailDispatch = false
    var shouldFailReconnect = false
    var shouldFailSubscribe = false
    var shouldFailSync = false
    private(set) var reconnectCount = 0
    private(set) var eventStreamCount = 0
    private(set) var dispatched: [DispatchedMessage] = []
    private(set) var attemptedDispatches: [DispatchedMessage] = []
    private(set) var subscribedThreads: [String] = []
    private(set) var unsubscribedThreads: [String] = []
    private var continuations: [UUID: AsyncStream<T3RunEvent>.Continuation] = [:]
    private var dispatchGate: CheckedContinuation<Void, Never>?
    private var connectGate: CheckedContinuation<Void, Never>?
    var suspendDispatch = false
    var suspendConnect = false
    var preAckHook: (@Sendable (DispatchedMessage) async -> Void)?

    var isDispatchSuspended: Bool { dispatchGate != nil }
    var isConnectSuspended: Bool { connectGate != nil }

    func setConnected(_ value: Bool) { isConnected = value }
    func setShouldFailConnect(_ value: Bool) { shouldFailConnect = value }
    func setShouldFailDispatch(_ value: Bool) { shouldFailDispatch = value }
    func setShouldFailReconnect(_ value: Bool) { shouldFailReconnect = value }
    func setShouldFailSubscribe(_ value: Bool) { shouldFailSubscribe = value }
    func setShouldFailSync(_ value: Bool) { shouldFailSync = value }
    func setSuspendDispatch(_ value: Bool) { suspendDispatch = value }
    func setSuspendConnect(_ value: Bool) { suspendConnect = value }
    func setPreAckHook(_ hook: (@Sendable (DispatchedMessage) async -> Void)?) { preAckHook = hook }

    func releaseSuspendedDispatch() {
        if let gate = dispatchGate {
            dispatchGate = nil
            gate.resume()
        }
    }

    func releaseSuspendedConnect() {
        if let gate = connectGate {
            connectGate = nil
            gate.resume()
        }
    }

    func connect() async throws {
        try Task.checkCancellation()
        if suspendConnect {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                self.connectGate = continuation
            }
        }
        try Task.checkCancellation()
        if shouldFailConnect {
            throw T3WebSocketError.connectionClosed("Unreachable")
        }
        isConnected = true
    }

    func disconnect() async {
        isConnected = false
    }

    func reconnectAndResubscribe() async throws {
        try Task.checkCancellation()
        reconnectCount += 1
        if shouldFailReconnect {
            throw T3WebSocketError.connectionClosed("Reconnect failed")
        }
        try await connect()
        emit(.reconnected)
    }

    func subscribeThread(threadId: String, afterSequence: Int?) async throws -> String {
        try Task.checkCancellation()
        if shouldFailSubscribe {
            throw T3WebSocketError.rpcFailed("Subscribe failed")
        }
        subscribedThreads.append(threadId)
        return "req-\(subscribedThreads.count)"
    }

    func unsubscribeThread(threadId: String) async throws {
        unsubscribedThreads.append(threadId)
    }

    func waitUntilSynchronized(threadId: String) async throws {
        if shouldFailSync {
            throw T3WebSocketError.rpcFailed("Sync failed")
        }
    }

    func dispatchUserMessage(
        threadId: String,
        text: String,
        commandId: String,
        messageId: String
    ) async throws -> T3DispatchResult {
        try Task.checkCancellation()
        let msg = DispatchedMessage(threadId: threadId, text: text, commandId: commandId, messageId: messageId)
        attemptedDispatches.append(msg)
        if let preAckHook {
            await preAckHook(msg)
        }
        if suspendDispatch {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                self.dispatchGate = continuation
            }
        }
        try Task.checkCancellation()
        if shouldFailDispatch {
            throw T3WebSocketError.connectionClosed("Dispatch failed")
        }
        dispatched.append(msg)
        return T3DispatchResult(commandId: commandId, messageId: messageId, sequence: dispatched.count)
    }

    func makeEventStream() -> AsyncStream<T3RunEvent> {
        eventStreamCount += 1
        let id = UUID()
        return AsyncStream { continuation in
            self.continuations[id] = continuation
        }
    }

    func emit(_ event: T3RunEvent) {
        for continuation in continuations.values {
            continuation.yield(event)
        }
    }
}

private actor FakeTTSClient: TTSStreamClient {
    struct Call: Equatable, Sendable {
        let text: String
        let voiceId: String
    }

    private let recorder: TimelineRecorder
    private(set) var calls: [Call] = []
    var shouldFail = false
    var failError: Error = ElevenTTSError.httpError(statusCode: 503, body: "unavailable")

    init(recorder: TimelineRecorder) {
        self.recorder = recorder
    }

    func setShouldFail(_ value: Bool) {
        shouldFail = value
    }

    func synthesizeStream(text: String, voiceId: String) async throws -> AsyncThrowingStream<Data, Error> {
        calls.append(Call(text: text, voiceId: voiceId))
        recorder.record("tts:\(voiceId):\(text)")
        if shouldFail {
            throw failError
        }
        return AsyncThrowingStream { continuation in
            continuation.yield(Data(repeating: 0x01, count: 64))
            continuation.finish()
        }
    }

    func cancelAll() async {}
}

private final class FakeReachabilityProbe: ReachabilityProbe, @unchecked Sendable {
    private let lock = NSLock()
    private var status: ReachabilityStatus

    init(status: ReachabilityStatus = .online) {
        self.status = status
    }

    func setStatus(_ newStatus: ReachabilityStatus) {
        lock.withLock { status = newStatus }
    }

    func check() async -> ReachabilityStatus {
        lock.withLock { status }
    }
}

private final class ScriptedGatekeeper: TurnEndGatekeeper, @unchecked Sendable {
    private let lock = NSLock()
    private var outcome: GatekeeperOutcome

    init(outcome: GatekeeperOutcome = .wait) {
        self.outcome = outcome
    }

    func setOutcome(_ newOutcome: GatekeeperOutcome) {
        lock.withLock { outcome = newOutcome }
    }

    func evaluate(
        draftTail: String,
        botLastSentence: String?,
        policy: TurnPolicy,
        afterBargeIn: Bool
    ) async -> GatekeeperOutcome {
        lock.withLock { outcome }
    }
}

// MARK: - Test Harness Builder

private struct EngineHarness {
    let clock: FakeVoiceClock
    let recorder: TimelineRecorder
    let audioCues: FakeAudioCueSink
    let audioIO: FakeVoiceAudioIO
    let scribeFactory: FakeScribeFactory
    let transport: FakeT3Transport
    let tts: FakeTTSClient
    let reachability: FakeReachabilityProbe
    let gatekeeper: ScriptedGatekeeper
    let engine: VoiceSessionEngine

    static let chiefBot = BotProfile(
        id: "bot-chief",
        name: "Chief",
        threadId: "thread-chief",
        environmentId: "env-synthetic",
        voiceId: "voice-chief",
        accentHex: "#3B82F6",
        turnPolicy: .brisk,
        pinned: true
    )

    static let patientBot = BotProfile(
        id: "bot-reflect",
        name: "Reflect",
        threadId: "thread-reflect",
        environmentId: "env-synthetic",
        voiceId: "voice-reflect",
        accentHex: "#10B981",
        turnPolicy: .patient,
        pinned: true
    )

    static let helperBot = BotProfile(
        id: "bot-helper",
        name: "Helper",
        threadId: "thread-helper",
        environmentId: "env-synthetic",
        voiceId: "voice-helper",
        accentHex: "#F59E0B",
        turnPolicy: .brisk,
        pinned: true
    )

    static func make(
        initialBotId: String = chiefBot.id,
        connected: Bool = true,
        reachabilityStatus: ReachabilityStatus = .online,
        gatekeeperOutcome: GatekeeperOutcome = .wait
    ) async -> EngineHarness {
        let clock = FakeVoiceClock()
        let recorder = TimelineRecorder(clock: clock)
        let audioCues = FakeAudioCueSink(recorder: recorder)
        let audioIO = FakeVoiceAudioIO(recorder: recorder)
        let scribeFactory = FakeScribeFactory()
        let transport = FakeT3Transport()
        await transport.setConnected(connected)
        let tts = FakeTTSClient(recorder: recorder)
        let reachability = FakeReachabilityProbe(status: reachabilityStatus)
        let gatekeeper = ScriptedGatekeeper(outcome: gatekeeperOutcome)

        let engine = VoiceSessionEngine(
            bots: [chiefBot, patientBot, helperBot],
            initialBotId: initialBotId,
            actionButtonDefaultBotId: chiefBot.id,
            clock: clock,
            scribeFactory: scribeFactory,
            transport: transport,
            ttsClient: tts,
            audioCues: audioCues,
            audioIO: audioIO,
            reachabilityProbe: reachability,
            gatekeeper: gatekeeper
        )
        await engine.startObservingTransport()

        return EngineHarness(
            clock: clock,
            recorder: recorder,
            audioCues: audioCues,
            audioIO: audioIO,
            scribeFactory: scribeFactory,
            transport: transport,
            tts: tts,
            reachability: reachability,
            gatekeeper: gatekeeper,
            engine: engine
        )
    }
}

// MARK: - Scripted Fake-Clock Timeline Regression Tests

final class VoiceSessionEngineTests: XCTestCase {
    /// Scenario 1: Happy turn — ready earcon -> draft builds across Scribe auto-commit ->
    /// tap sends with <voice_mode> -> sent earcon -> reply arrives ->
    /// pre-speech beep >= 120 ms before TTS -> auto-listen!
    func testScenario1_HappyTurnWithAutoCommitPreSpeechBeepAndAutoListen() async throws {
        let h = await EngineHarness.make()
        defer { Task { await h.engine.shutdown() } }

        // Start listening
        await h.engine.tapOrb()
        await h.clock.settleTasks()

        let stateListening = await h.engine.currentState()
        XCTAssertEqual(stateListening.phase, .listening(hasDraft: false))
        XCTAssertEqual(stateListening.orbLabel, "Listening")

        // Scribe emits partial, then ~36s auto-commit (must NOT dispatch!), then second segment.
        let scribe = try XCTUnwrap(h.scribeFactory.latestSession)
        await scribe.emit(.partial("Check my afternoon"))
        await h.clock.waitUntil {
            await h.engine.currentState().liveDraftText == "Check my afternoon"
        }
        await h.clock.advance(by: 36.0)
        await scribe.emit(.committed("Check my afternoon calendar"))
        await h.clock.waitUntil {
            await h.engine.currentState().liveDraftText == "Check my afternoon calendar"
        }

        let dispatchedBeforeTap = await h.transport.dispatched
        XCTAssertTrue(dispatchedBeforeTap.isEmpty, "Scribe auto-commit must never auto-dispatch")

        await scribe.emit(.partial("and tell me when I am free"))
        await h.clock.waitUntil {
            await h.engine.currentState().liveDraftText == "Check my afternoon calendar and tell me when I am free"
        }

        let stateDrafting = await h.engine.currentState()
        XCTAssertEqual(stateDrafting.phase, .listening(hasDraft: true))
        XCTAssertEqual(stateDrafting.liveDraftText, "Check my afternoon calendar and tell me when I am free")

        // Tap orb sends wrapped <voice_mode> turn
        await h.engine.tapOrb()
        await h.clock.settleTasks()

        let dispatched = await h.transport.dispatched
        XCTAssertEqual(dispatched.count, 1)
        XCTAssertEqual(dispatched[0].threadId, EngineHarness.chiefBot.threadId)
        XCTAssertTrue(dispatched[0].text.contains("<voice_mode>"))
        XCTAssertTrue(dispatched[0].text.hasSuffix("Check my afternoon calendar and tell me when I am free"))

        let stateWorking = await h.engine.currentState()
        if case .working = stateWorking.phase {
            // Expected
        } else {
            XCTFail("Expected .working, got \(stateWorking.phase)")
        }

        // Bot completes turn
        await h.transport.emit(.completed(
            threadId: EngineHarness.chiefBot.threadId,
            runId: "run-1",
            userMessageId: dispatched[0].messageId,
            answerText: "You are free from two to four."
        ))
        await h.clock.waitUntil {
            h.recorder.snapshot().contains(where: { $0.kind == "earcon:preSpeechBeep" })
                && h.clock.pendingSleeperCount > 0
        }

        // Immediately after completion, pre-speech beep has played, but TTS has NOT started yet (< 120 ms).
        let timelineBeforeLead = h.recorder.snapshot()
        XCTAssertTrue(timelineBeforeLead.contains(where: { $0.kind == "earcon:preSpeechBeep" }))
        XCTAssertFalse(timelineBeforeLead.contains(where: { $0.kind.hasPrefix("tts:") }), "TTS must wait >= 120 ms after pre-speech beep")

        // Advance 0.12 s -> TTS starts, completes, and engine auto-listens!
        await h.clock.advance(by: 0.12)
        await h.clock.waitUntil {
            await h.engine.currentState().phase == .listening(hasDraft: false)
        }

        let timeline = h.recorder.snapshot()
        let beepEntry = try XCTUnwrap(timeline.first(where: { $0.kind == "earcon:preSpeechBeep" }))
        let ttsEntry = try XCTUnwrap(timeline.first(where: { $0.kind == "tts:voice-chief:You are free from two to four." }))
        XCTAssertGreaterThanOrEqual(ttsEntry.time - beepEntry.time, 0.12 - 0.0001)

        // Exact ordered milestones
        let kinds = timeline.map(\.kind)
        let readyIdx = try XCTUnwrap(kinds.firstIndex(of: "earcon:ready"))
        let sentIdx = try XCTUnwrap(kinds.firstIndex(of: "earcon:sent"))
        let beepIdx = try XCTUnwrap(kinds.firstIndex(of: "earcon:preSpeechBeep"))
        let ttsIdx = try XCTUnwrap(kinds.firstIndex(of: "tts:voice-chief:You are free from two to four."))
        let autoListenIdx = try XCTUnwrap(kinds.lastIndex(of: "earcon:ready"))
        XCTAssertLessThan(readyIdx, sentIdx)
        XCTAssertLessThan(sentIdx, beepIdx)
        XCTAssertLessThan(beepIdx, ttsIdx)
        XCTAssertLessThan(ttsIdx, autoListenIdx)

        let finalState = await h.engine.currentState()
        XCTAssertEqual(finalState.phase, .listening(hasDraft: false))
        XCTAssertEqual(finalState.currentSessionTurns.count, 2)
    }

    /// Scenario 2: Slow wait on Chief (.brisk: 8 s tick, 30 s "Still on it", 45 s tick)
    /// vs Patient bot (.patient: 8 s tick, 30 s soft tick ONLY, 45 s tick — NO "Still on it"!).
    func testScenario2_SlowWaitCuesBriskVsPatient() async throws {
        // Part A: Brisk bot (Chief)
        let brisk = await EngineHarness.make(initialBotId: EngineHarness.chiefBot.id)
        defer { Task { await brisk.engine.shutdown() } }

        await brisk.engine.tapOrb()
        await brisk.clock.settleTasks()
        let briskScribe = try XCTUnwrap(brisk.scribeFactory.latestSession)
        await briskScribe.emit(.partial("Run deep analysis"))
        await brisk.clock.waitUntil {
            await brisk.engine.currentState().liveDraftText == "Run deep analysis"
        }
        await brisk.engine.tapOrb()
        await brisk.clock.waitUntil {
            brisk.clock.pendingSleeperCount > 0
        }

        // Advance through 8s, 30s, 45s
        await brisk.clock.advance(by: 46.0)

        let briskTimeline = brisk.recorder.snapshot()
        XCTAssertTrue(briskTimeline.contains(TimelineEntry(time: 8.0, kind: "softTick")))
        XCTAssertTrue(briskTimeline.contains(TimelineEntry(time: 30.0, kind: "narrator:Still on it")))
        XCTAssertTrue(briskTimeline.contains(TimelineEntry(time: 45.0, kind: "softTick")))

        // Part B: Patient bot (Reflect)
        let patient = await EngineHarness.make(initialBotId: EngineHarness.patientBot.id)
        defer { Task { await patient.engine.shutdown() } }

        await patient.engine.tapOrb()
        await patient.clock.settleTasks()
        let patientScribe = try XCTUnwrap(patient.scribeFactory.latestSession)
        await patientScribe.emit(.partial("Thinking through my week"))
        await patient.clock.waitUntil {
            await patient.engine.currentState().liveDraftText == "Thinking through my week"
        }

        // Verify 8 s silence holding hint on patient bot before sending!
        await patient.clock.advance(by: 8.0)
        let holdingState = await patient.engine.currentState()
        XCTAssertEqual(holdingState.phase, .holding)
        XCTAssertEqual(holdingState.orbLabel, #"Holding · say "go ahead" or tap"#)

        // Tap sends from .holding
        await patient.engine.tapOrb()
        await patient.clock.waitUntil {
            patient.clock.pendingSleeperCount > 0
        }
        let sendTime = patient.clock.elapsed

        await patient.clock.advance(by: 46.0)

        let patientTimeline = patient.recorder.snapshot()
        XCTAssertFalse(
            patientTimeline.contains(where: { $0.kind == "narrator:Still on it" }),
            "Patient bot must NEVER speak 'Still on it'"
        )
        XCTAssertTrue(patientTimeline.contains(TimelineEntry(time: sendTime + 8.0, kind: "softTick")))
        XCTAssertTrue(patientTimeline.contains(TimelineEntry(time: sendTime + 30.0, kind: "softTick")))
        XCTAssertTrue(patientTimeline.contains(TimelineEntry(time: sendTime + 45.0, kind: "softTick")))
    }

    /// Scenario 3: Busy bot (`queued`) speaks "<Bot> is busy, I queued it";
    /// `waitingForApproval` speaks "Needs you in T3" and stops slow-wait ticks.
    func testScenario3_BusyQueuedAndWaitingForApprovalStopsTicks() async throws {
        let h = await EngineHarness.make()
        defer { Task { await h.engine.shutdown() } }

        await h.engine.tapOrb()
        await h.clock.settleTasks()
        let scribe = try XCTUnwrap(h.scribeFactory.latestSession)
        await scribe.emit(.partial("Deploy the release"))
        await h.clock.waitUntil {
            await h.engine.currentState().liveDraftText == "Deploy the release"
        }
        await h.engine.tapOrb()
        await h.clock.settleTasks()

        let firstDispatched = await h.transport.dispatched.first
        let msgId = try XCTUnwrap(firstDispatched?.messageId)

        // Busy queue event
        await h.transport.emit(.queued(
            threadId: EngineHarness.chiefBot.threadId,
            runId: "run-busy",
            userMessageId: msgId,
            position: 1,
            held: true
        ))
        await h.clock.waitUntil {
            await h.engine.currentState().orbLabel == "Queued"
                && h.recorder.snapshot().contains(where: { $0.kind == "narrator:Chief is busy, I queued it" })
        }

        let queuedState = await h.engine.currentState()
        XCTAssertEqual(queuedState.orbLabel, "Queued")
        XCTAssertTrue(h.recorder.snapshot().contains(where: { $0.kind == "narrator:Chief is busy, I queued it" }))

        // Transitions to working, then hits waitingForApproval at +5 s (before 8 s tick!)
        await h.transport.emit(.working(
            threadId: EngineHarness.chiefBot.threadId,
            runId: "run-busy",
            userMessageId: msgId
        ))
        await h.clock.waitUntil {
            if case .working(let id, _) = await h.engine.currentState().phase, id == "run-busy" {
                return true
            }
            return false
        }
        await h.clock.advance(by: 5.0)

        await h.transport.emit(.waitingForApproval(
            threadId: EngineHarness.chiefBot.threadId,
            runId: "run-busy",
            userMessageId: msgId
        ))
        await h.clock.waitUntil {
            await h.engine.currentState().phase == .waitingForApproval(runId: "run-busy")
                && h.recorder.snapshot().contains(where: { $0.kind == "narrator:Needs you in T3" })
        }

        let approvalState = await h.engine.currentState()
        XCTAssertEqual(approvalState.phase, .waitingForApproval(runId: "run-busy"))
        XCTAssertEqual(approvalState.orbLabel, "Needs you in T3")
        XCTAssertTrue(h.recorder.snapshot().contains(where: { $0.kind == "narrator:Needs you in T3" }))

        // Advance 40 s -> zero slow-wait ticks or "Still on it" while waitingForApproval!
        await h.clock.advance(by: 40.0)
        let afterWait = h.recorder.snapshot()
        XCTAssertFalse(afterWait.contains(where: { $0.kind == "softTick" }))
        XCTAssertFalse(afterWait.contains(where: { $0.kind == "narrator:Still on it" }))

        // Tap orb while waitingForApproval triggers Open in T3
        await h.engine.tapOrb()
        let tappedState = await h.engine.currentState()
        XCTAssertEqual(tappedState.openInT3ThreadId, EngineHarness.chiefBot.threadId)
    }

    /// Scenario 4: Reply arriving while user is actively speaking/drafting is held until user sends or pauses.
    func testScenario4_ReplyWhileUserSpeakingIsHeldUntilPause() async throws {
        let h = await EngineHarness.make()
        defer { Task { await h.engine.shutdown() } }

        // Dispatch turn 1
        await h.engine.tapOrb()
        await h.clock.settleTasks()
        let scribe1 = try XCTUnwrap(h.scribeFactory.latestSession)
        await scribe1.emit(.partial("First question"))
        await h.clock.waitUntil {
            await h.engine.currentState().liveDraftText == "First question"
        }
        await h.engine.tapOrb()
        await h.clock.settleTasks()

        // Tap orb while .working -> starts listening for follow-up!
        await h.engine.tapOrb()
        await h.clock.settleTasks()
        let scribe2 = try XCTUnwrap(h.scribeFactory.latestSession)
        await scribe2.emit(.partial("Also check flights"))
        await h.clock.waitUntil {
            await h.engine.currentState().liveDraftText == "Also check flights"
        }

        // Turn 1 reply arrives while user is actively drafting!
        await h.transport.emit(.completed(
            threadId: EngineHarness.chiefBot.threadId,
            runId: "run-first",
            userMessageId: nil,
            answerText: "Here is the answer to your first question."
        ))
        await h.clock.waitUntil {
            await h.engine.currentState().currentSessionTurns.contains(where: { $0.role == .assistant })
        }
        await h.clock.advance(by: 1.0)

        // Engine MUST NOT talk over the user!
        let stillListening = await h.engine.currentState()
        XCTAssertEqual(stillListening.phase, .listening(hasDraft: true))
        XCTAssertEqual(stillListening.liveDraftText, "Also check flights")
        XCTAssertFalse(h.recorder.snapshot().contains(where: { $0.kind == "earcon:preSpeechBeep" }))

        // User long-presses to pause keeping draft -> held reply now plays!
        await h.engine.longPressOrb()
        await h.clock.waitUntil {
            h.recorder.snapshot().contains(where: { $0.kind == "earcon:preSpeechBeep" })
                && h.clock.pendingSleeperCount > 0
        }
        await h.clock.advance(by: 0.2)
        await h.clock.waitUntil {
            await h.engine.currentState().phase == .paused(hasDraft: true, undoDiscardDeadline: nil)
        }

        let timeline = h.recorder.snapshot()
        XCTAssertTrue(timeline.contains(where: { $0.kind == "earcon:preSpeechBeep" }))
        XCTAssertTrue(timeline.contains(where: { $0.kind == "tts:voice-chief:Here is the answer to your first question." }))

        // Draft is still preserved in paused state after held reply finishes!
        let pausedAfter = await h.engine.currentState()
        XCTAssertEqual(pausedAfter.phase, .paused(hasDraft: true, undoDiscardDeadline: nil))
        XCTAssertEqual(pausedAfter.liveDraftText, "Also check flights")
    }

    /// Scenario 4b: Reply held while user is speaking plays immediately after user sends their follow-up.
    func testScenario4b_ReplyWhileUserSpeakingPlaysWhenUserSendsFollowUp() async throws {
        let h = await EngineHarness.make()
        defer { Task { await h.engine.shutdown() } }

        await h.engine.tapOrb()
        await h.clock.settleTasks()
        let scribe1 = try XCTUnwrap(h.scribeFactory.latestSession)
        await scribe1.emit(.partial("First question"))
        await h.clock.waitUntil { await h.engine.currentState().liveDraftText == "First question" }
        await h.engine.tapOrb()
        await h.clock.settleTasks()

        // Tap orb to listen for follow-up
        await h.engine.tapOrb()
        await h.clock.settleTasks()
        let scribe2 = try XCTUnwrap(h.scribeFactory.latestSession)
        await scribe2.emit(.partial("Second question"))
        await h.clock.waitUntil { await h.engine.currentState().liveDraftText == "Second question" }

        // Reply 1 arrives while user is actively drafting follow-up -> held!
        await h.transport.emit(.completed(
            threadId: EngineHarness.chiefBot.threadId,
            runId: "run-1",
            userMessageId: nil,
            answerText: "Answer one."
        ))
        await h.clock.waitUntil {
            await h.engine.currentState().currentSessionTurns.contains(where: { $0.role == .assistant })
        }
        XCTAssertFalse(h.recorder.snapshot().contains(where: { $0.kind == "earcon:preSpeechBeep" }))

        // User sends follow-up -> dispatches follow-up, plays sent earcon, then plays held Answer one!
        await h.engine.tapOrb()
        await h.clock.waitUntil {
            h.recorder.snapshot().contains(where: { $0.kind == "earcon:preSpeechBeep" })
                && h.clock.pendingSleeperCount > 0
        }
        await h.clock.advance(by: 0.2)
        await h.clock.waitUntil {
            h.recorder.snapshot().contains(where: { $0.kind == "tts:voice-chief:Answer one." })
        }

        let dispatchedCount = await h.transport.dispatched.count
        XCTAssertEqual(dispatchedCount, 2)
    }

    /// Scenario 5: Bot switching mid-draft parks draft on old pill and holds background reply until switched back.
    func testScenario5_BotSwitchingParksDraftAndHoldsBackgroundReply() async throws {
        let h = await EngineHarness.make(initialBotId: EngineHarness.chiefBot.id)
        defer { Task { await h.engine.shutdown() } }

        // Start drafting on Chief
        await h.engine.tapOrb()
        await h.clock.settleTasks()
        let chiefScribe = try XCTUnwrap(h.scribeFactory.latestSession)
        await chiefScribe.emit(.partial("Draft for chief"))
        await h.clock.waitUntil {
            await h.engine.currentState().liveDraftText == "Draft for chief"
        }

        // Switch to Reflect mid-draft
        await h.engine.selectBot(id: EngineHarness.patientBot.id)
        await h.clock.settleTasks()

        let onReflect = await h.engine.currentState()
        XCTAssertEqual(onReflect.activeBot?.id, EngineHarness.patientBot.id)
        XCTAssertEqual(onReflect.liveDraftText, "")
        let chiefPill = try XCTUnwrap(onReflect.bots.first(where: { $0.id == EngineHarness.chiefBot.id }))
        XCTAssertTrue(chiefPill.hasParkedDraft, "Old bot pill must show parked draft dot")
        XCTAssertTrue(h.recorder.snapshot().contains(where: { $0.kind == "tts:voice-reflect:Reflect" }))

        // Background reply arrives for Chief while Reflect is active!
        await h.transport.emit(.completed(
            threadId: EngineHarness.chiefBot.threadId,
            runId: "run-bg-chief",
            userMessageId: nil,
            answerText: "Background chief update."
        ))
        await h.clock.waitUntil {
            h.recorder.snapshot().contains(where: { $0.kind == "softTick" })
        }
        await h.clock.advance(by: 0.5)

        // Must play soft chime + set unread dot, NOT speak Chief's reply while on Reflect!
        let onReflectAfterBg = await h.engine.currentState()
        let chiefPillAfterBg = try XCTUnwrap(onReflectAfterBg.bots.first(where: { $0.id == EngineHarness.chiefBot.id }))
        XCTAssertTrue(chiefPillAfterBg.hasUnreadReply)
        XCTAssertTrue(h.recorder.snapshot().contains(where: { $0.kind == "softTick" }))
        XCTAssertFalse(h.recorder.snapshot().contains(where: { $0.kind.contains("Background chief update.") }))

        // Switch back to Chief -> speaks Chief's held reply AND keeps Chief's parked draft!
        await h.engine.selectBot(id: EngineHarness.chiefBot.id)
        await h.clock.waitUntil {
            h.recorder.snapshot().contains(where: { $0.kind == "earcon:preSpeechBeep" })
                && h.clock.pendingSleeperCount > 0
        }
        await h.clock.advance(by: 0.2)
        await h.clock.waitUntil {
            h.recorder.snapshot().contains(where: { $0.kind == "tts:voice-chief:Background chief update." })
        }

        XCTAssertTrue(h.recorder.snapshot().contains(where: { $0.kind == "tts:voice-chief:Background chief update." }))
        let backOnChief = await h.engine.currentState()
        XCTAssertEqual(backOnChief.activeBot?.id, EngineHarness.chiefBot.id)
        XCTAssertEqual(backOnChief.liveDraftText, "Draft for chief")
        let clearedPill = try XCTUnwrap(backOnChief.bots.first(where: { $0.id == EngineHarness.chiefBot.id }))
        XCTAssertFalse(clearedPill.hasUnreadReply)
    }

    /// Scenario 6: Preflight reachability — Skiros reachable + T3 host unreachable ->
    /// "Host is asleep, holding your message"; neither reachable ->
    /// "Offline, holding your message", draft preserved.
    func testScenario6_PreflightReachabilityAsleepVsOfflinePreservesDraft() async throws {
        // Case A: Host asleep (Skiros reachable, T3 host unreachable)
        let asleep = await EngineHarness.make(connected: true, reachabilityStatus: .hostAsleep)
        defer { Task { await asleep.engine.shutdown() } }

        await asleep.engine.tapOrb()
        await asleep.clock.settleTasks()
        let scribeA = try XCTUnwrap(asleep.scribeFactory.latestSession)
        await scribeA.emit(.partial("Hold this message while asleep"))
        await asleep.clock.waitUntil {
            await asleep.engine.currentState().liveDraftText == "Hold this message while asleep"
        }

        // Host drops before send
        await asleep.transport.setConnected(false)
        await asleep.engine.tapOrb()
        await asleep.clock.settleTasks()

        let asleepState = await asleep.engine.currentState()
        XCTAssertEqual(asleepState.phase, .offline(reason: .hostAsleep, hasDraft: true))
        XCTAssertEqual(asleepState.liveDraftText, "Hold this message while asleep")
        XCTAssertTrue(asleep.recorder.snapshot().contains(where: { $0.kind == "earcon:error" }))
        XCTAssertTrue(asleep.recorder.snapshot().contains(where: { $0.kind == "narrator:Host is asleep, holding your message" }))

        // Case B: Neither reachable (Offline) at session start
        let offline = await EngineHarness.make(connected: false, reachabilityStatus: .offline)
        defer { Task { await offline.engine.shutdown() } }

        await offline.engine.tapOrb()
        await offline.clock.settleTasks()

        let offlineState = await offline.engine.currentState()
        XCTAssertEqual(offlineState.phase, .offline(reason: .networkDown, hasDraft: false))
        XCTAssertTrue(offline.recorder.snapshot().contains(where: { $0.kind == "earcon:error" }))
        XCTAssertTrue(offline.recorder.snapshot().contains(where: { $0.kind == "narrator:Offline, holding your message" }))

        // Also verify HTTPReachabilityProbe classification directly!
        let skirosOnlyHTTP = StubReachabilityHTTP { url in
            if url.host == "t3.example.ts.net" {
                throw URLError(.cannotConnectToHost)
            }
            return HTTPResponse(statusCode: 200, body: Data())
        }
        let probeAsleep = HTTPReachabilityProbe(
            t3BaseURL: URL(string: "https://t3.example.ts.net"),
            skirosBaseURL: URL(string: "https://server.example.ts.net"),
            http: skirosOnlyHTTP,
            clock: FakeVoiceClock()
        )
        let asleepResult = await probeAsleep.check()
        XCTAssertEqual(asleepResult, .hostAsleep)

        let bothDownHTTP = StubReachabilityHTTP { _ in
            throw URLError(.notConnectedToInternet)
        }
        let probeOffline = HTTPReachabilityProbe(
            t3BaseURL: URL(string: "https://t3.example.ts.net"),
            skirosBaseURL: URL(string: "https://server.example.ts.net"),
            http: bothDownHTTP,
            clock: FakeVoiceClock()
        )
        let offlineResult = await probeOffline.check()
        XCTAssertEqual(offlineResult, .offline)
    }

    /// Scenario 7: Idle cutoff — 45 s empty -> paused; 5 min with draft -> paused with draft preserved;
    /// long-press discard offers 5 s undo!
    func testScenario7_IdleCutoffEmpty45sDraft5MinAndDiscardUndoWindow() async throws {
        // Part A: 45 s empty draft cutoff
        let empty = await EngineHarness.make()
        defer { Task { await empty.engine.shutdown() } }

        await empty.engine.tapOrb()
        await empty.clock.advance(by: 44.0)
        let before45 = await empty.engine.currentState()
        XCTAssertEqual(before45.phase, .listening(hasDraft: false))

        await empty.clock.advance(by: 1.0)
        let at45 = await empty.engine.currentState()
        XCTAssertEqual(at45.phase, .paused(hasDraft: false, undoDiscardDeadline: nil))
        XCTAssertTrue(empty.recorder.snapshot().contains(where: { $0.kind == "narrator:Mic off" }))
        XCTAssertGreaterThan(empty.audioIO.deactivatedCount, 0)

        // Part B: 5 min (300 s) with draft -> paused keeping draft + long-press discard + 5 s undo!
        let drafted = await EngineHarness.make()
        defer { Task { await drafted.engine.shutdown() } }

        await drafted.engine.tapOrb()
        await drafted.clock.settleTasks()
        let scribe = try XCTUnwrap(drafted.scribeFactory.latestSession)
        await scribe.emit(.partial("Important thought to keep"))
        await drafted.clock.waitUntil {
            await drafted.engine.currentState().liveDraftText == "Important thought to keep"
        }

        // Must NOT cut off at 45 s when draft is in progress!
        await drafted.clock.advance(by: 299.0)
        let at299 = await drafted.engine.currentState()
        XCTAssertEqual(at299.phase, .listening(hasDraft: true))

        await drafted.clock.advance(by: 1.0)
        let at300 = await drafted.engine.currentState()
        XCTAssertEqual(at300.phase, .paused(hasDraft: true, undoDiscardDeadline: nil))
        XCTAssertEqual(at300.orbLabel, "Paused · draft kept")
        XCTAssertEqual(at300.liveDraftText, "Important thought to keep")

        // Long-press in paused(draft) discards with 5 s undo window
        await drafted.engine.longPressOrb()
        await drafted.clock.settleTasks()
        let discardedState = await drafted.engine.currentState()
        XCTAssertTrue(discardedState.canUndoDiscard)
        XCTAssertEqual(discardedState.liveDraftText, "")

        // Undo within 5 s restores draft!
        await drafted.clock.advance(by: 2.0)
        await drafted.engine.undoDiscard()
        await drafted.clock.settleTasks()
        let restoredState = await drafted.engine.currentState()
        XCTAssertFalse(restoredState.canUndoDiscard)
        XCTAssertEqual(restoredState.phase, .paused(hasDraft: true, undoDiscardDeadline: nil))
        XCTAssertEqual(restoredState.liveDraftText, "Important thought to keep")

        // Discard again and let 5 s window expire -> undo is no longer available
        await drafted.engine.longPressOrb()
        await drafted.clock.advance(by: 5.0)
        let expiredState = await drafted.engine.currentState()
        XCTAssertFalse(expiredState.canUndoDiscard)
        XCTAssertEqual(expiredState.liveDraftText, "")
    }

    /// Scenario 8: Replay tap on earlier bot reply + ElevenLabs TTS failure falling back to narrator +
    /// `<screen_only>` skipped in TTS while shown in UI state.
    func testScenario8_ReplayTapTTSFallbackToNarratorAndScreenOnlySplit() async throws {
        let h = await EngineHarness.make()
        defer { Task { await h.engine.shutdown() } }

        // Complete a turn whose reply contains `<screen_only>` details.
        await h.engine.tapOrb()
        await h.clock.settleTasks()
        let scribe = try XCTUnwrap(h.scribeFactory.latestSession)
        await scribe.emit(.partial("Show me the deploy link"))
        await h.clock.waitUntil {
            await h.engine.currentState().liveDraftText == "Show me the deploy link"
        }
        await h.engine.tapOrb()
        await h.clock.settleTasks()

        let dispatchedBeforeReply = await h.transport.dispatched.count
        XCTAssertEqual(dispatchedBeforeReply, 1)

        await h.transport.emit(.completed(
            threadId: EngineHarness.chiefBot.threadId,
            runId: "run-screen-only",
            userMessageId: nil,
            answerText: "Deploy succeeded cleanly. <screen_only>https://example.invalid/build/42</screen_only>"
        ))
        await h.clock.waitUntil {
            h.recorder.snapshot().contains(where: { $0.kind == "earcon:preSpeechBeep" })
                && h.clock.pendingSleeperCount > 0
        }
        await h.clock.advance(by: 0.2)
        await h.clock.waitUntil {
            await h.tts.calls.last?.text == "Deploy succeeded cleanly."
        }

        // Verify UI state has full text (including URL without raw tags) while TTS spoke ONLY spoken text!
        let afterReply = await h.engine.currentState()
        let replyTurn = try XCTUnwrap(afterReply.currentSessionTurns.first(where: { $0.role == .assistant }))
        XCTAssertTrue(replyTurn.fullText.contains("https://example.invalid/build/42"))
        XCTAssertFalse(replyTurn.fullText.contains("<screen_only>"))
        XCTAssertEqual(replyTurn.spokenText, "Deploy succeeded cleanly.")

        let ttsCallsBeforeReplay = await h.tts.calls
        XCTAssertEqual(ttsCallsBeforeReplay.last?.text, "Deploy succeeded cleanly.")

        // Stop session to idle, make ElevenLabs TTS fail, then tap reply to replay!
        await h.engine.stopSession()
        await h.tts.setShouldFail(true)

        await h.engine.replayTurn(id: replyTurn.id)
        await h.clock.waitUntil {
            h.recorder.snapshot().filter({ $0.kind == "earcon:preSpeechBeep" }).count >= 2
                && h.clock.pendingSleeperCount > 0
        }
        await h.clock.advance(by: 0.2)
        await h.clock.waitUntil {
            h.recorder.snapshot().contains(where: { $0.kind == "narrator:Deploy succeeded cleanly." })
        }

        // Must NOT resend anything to T3!
        let dispatchedAfterReplay = await h.transport.dispatched.count
        XCTAssertEqual(dispatchedAfterReplay, 1, "Replay must never resend to T3")

        // Must fall back cleanly to neutral narrator speaking `spokenText` (without `<screen_only>`)!
        let timeline = h.recorder.snapshot()
        XCTAssertTrue(timeline.contains(where: { $0.kind == "narrator:Deploy succeeded cleanly." }))
        XCTAssertFalse(timeline.contains(where: { $0.kind.contains("https://example.invalid") }))
    }

    /// Extra invariant check: Action Button opens fixed Chief from idle, controls current bot while active,
    /// and local speech onset cancels 600 ms grace send cleanly.
    func testActionButtonAndGraceRevisionCancellation() async throws {
        let h = await EngineHarness.make(
            initialBotId: EngineHarness.patientBot.id,
            gatekeeperOutcome: .send
        )
        defer { Task { await h.engine.shutdown() } }

        // From idle (even though Reflect was selected), Action Button opens fixed Chief!
        await h.engine.pressActionButton()
        await h.clock.settleTasks()
        let activeOnChief = await h.engine.currentState()
        XCTAssertEqual(activeOnChief.activeBot?.id, EngineHarness.chiefBot.id)
        XCTAssertEqual(activeOnChief.phase, .listening(hasDraft: false))

        // Switch to Reflect mid-session; Action Button while active MUST stay on Reflect (not switch to Chief).
        await h.engine.selectBot(id: EngineHarness.patientBot.id)
        await h.clock.settleTasks()
        let reflectScribe = try XCTUnwrap(h.scribeFactory.latestSession)
        await reflectScribe.emit(.partial("Keep talking"))
        await h.clock.waitUntil {
            await h.engine.currentState().liveDraftText == "Keep talking"
        }

        // Trigger gatekeeper -> enters 600 ms grace window
        await h.engine.evaluateGatekeeperOnPause()
        await h.clock.advance(by: 0.3)
        let inGrace = await h.engine.currentState()
        XCTAssertEqual(inGrace.phase, .grace)

        // Speech onset cancels grace immediately -> must NOT send at 0.6 s!
        await h.engine.handleLocalSpeechOnset()
        await h.clock.advance(by: 1.0)
        let dispatchedAfterCancel = await h.transport.dispatched
        XCTAssertTrue(dispatchedAfterCancel.isEmpty)

        // Action Button while active on Reflect sends to Reflect (not Chief!)
        await h.engine.pressActionButton()
        await h.clock.settleTasks()
        let dispatched = await h.transport.dispatched
        XCTAssertEqual(dispatched.count, 1)
        XCTAssertEqual(dispatched[0].threadId, EngineHarness.patientBot.threadId)
    }

    // MARK: - Review Findings Integration & Regression Tests (Findings #1–#8)

    /// Finding #1 Integration: Auto-listen after reply completes using REAL `ScribeLiveSession`
    /// must NOT self-cancel `ScribeLiveSession.start()`!
    func testFinding1_IntegrationAutoListenWithRealScribeLiveSession() async throws {
        let clock = FakeVoiceClock()
        let recorder = TimelineRecorder(clock: clock)
        let audioCues = FakeAudioCueSink(recorder: recorder)
        let audioIO = FakeVoiceAudioIO(recorder: recorder)
        let transport = FakeT3Transport()
        let tts = FakeTTSClient(recorder: recorder)
        let reachability = FakeReachabilityProbe(status: .online)

        let wsFactory = IntegrationWebSocketFactory()
        let realScribeFactory = DefaultScribeSessionFactory(
            apiKey: "el-synthetic-real-scribe",
            webSocketFactory: wsFactory
        )

        let engine = VoiceSessionEngine(
            bots: [EngineHarness.chiefBot],
            initialBotId: EngineHarness.chiefBot.id,
            clock: clock,
            scribeFactory: realScribeFactory,
            transport: transport,
            ttsClient: tts,
            audioCues: audioCues,
            audioIO: audioIO,
            reachabilityProbe: reachability
        )
        defer { Task { await engine.shutdown() } }
        await engine.startObservingTransport()

        // Turn 1: Start listening -> real Scribe socket #1 connects -> send draft
        await engine.tapOrb()
        await clock.waitUntil { await wsFactory.socketCount == 1 }
        let rawSocket1 = await wsFactory.latestSocket
        let socket1 = try XCTUnwrap(rawSocket1)
        await socket1.pushIncoming(#"{"message_type":"session_started"}"#)
        await socket1.pushIncoming(#"{"message_type":"partial_transcript","text":"Hello real scribe"}"#)
        await clock.waitUntil { await engine.currentState().liveDraftText == "Hello real scribe" }

        // Tap orb -> triggers commit() on socket1 -> respond with committed_transcript -> dispatches!
        let tapTask = Task { await engine.tapOrb() }
        await clock.waitUntil { await socket1.sentTexts.contains(where: { $0.contains("\"commit\":true") }) }
        await socket1.pushIncoming(#"{"message_type":"committed_transcript","text":"Hello real scribe"}"#)
        await tapTask.value

        let dispatched = await transport.dispatched
        XCTAssertEqual(dispatched.count, 1)

        // Reply completes -> TTS speaks -> auto-listen opens REAL Scribe socket #2!
        await transport.emit(.completed(
            threadId: EngineHarness.chiefBot.threadId,
            runId: "run-real-1",
            userMessageId: dispatched[0].messageId,
            answerText: "Reply complete."
        ))
        await clock.waitUntil {
            recorder.snapshot().contains(where: { $0.kind == "earcon:preSpeechBeep" })
                && clock.pendingSleeperCount > 0
        }
        await clock.advance(by: 0.12)

        // Proves #1 is dead: real Scribe socket #2 connects cleanly without CancellationError!
        await clock.waitUntil { await wsFactory.socketCount == 2 }
        let rawSocket2 = await wsFactory.latestSocket
        let socket2 = try XCTUnwrap(rawSocket2)
        await socket2.pushIncoming(#"{"message_type":"session_started"}"#)
        await socket2.pushIncoming(#"{"message_type":"partial_transcript","text":"Follow up works"}"#)
        await clock.waitUntil { await engine.currentState().liveDraftText == "Follow up works" }

        let stateAfterAutoListen = await engine.currentState()
        XCTAssertEqual(stateAfterAutoListen.phase, .listening(hasDraft: true))
        XCTAssertNil(stateAfterAutoListen.activeError)
    }

    /// Finding #2 Integration: Grace expiry dispatches through REAL `T3WebSocketClient`
    /// without self-cancellation, AND idle cutoff speaks `"Mic off"` with cancellation-strict cues!
    func testFinding2_IntegrationGraceExpiryWithRealT3WebSocketClientAndIdleCutoff() async throws {
        let clock = FakeVoiceClock()
        let recorder = TimelineRecorder(clock: clock)
        let audioCues = FakeAudioCueSink(recorder: recorder)
        let audioIO = FakeVoiceAudioIO(recorder: recorder)
        let scribeFactory = FakeScribeFactory()
        let tts = FakeTTSClient(recorder: recorder)
        let reachability = FakeReachabilityProbe(status: .online)
        let gatekeeper = ScriptedGatekeeper(outcome: .send)

        let t3WSFactory = IntegrationWebSocketFactory()
        let t3Client = T3WebSocketClient(
            connectPlanProvider: {
                T3WebSocketConnectPlan(
                    url: URL(string: "wss://t3.example.ts.net/ws?orchestrationProtocol=2&wsTicket=tok&dpop=proof")!,
                    ticket: "tok",
                    ticketExpiresAt: nil,
                    upgradeProof: "proof",
                    environmentId: "env-synthetic"
                )
            },
            webSocketFactory: t3WSFactory
        )
        let adapter = RealT3ClientVoiceAdapter(client: t3Client)

        let engine = VoiceSessionEngine(
            bots: [EngineHarness.chiefBot],
            initialBotId: EngineHarness.chiefBot.id,
            clock: clock,
            scribeFactory: scribeFactory,
            transport: adapter,
            ttsClient: tts,
            audioCues: audioCues,
            audioIO: audioIO,
            reachabilityProbe: reachability,
            gatekeeper: gatekeeper
        )
        defer { Task { await engine.shutdown() } }
        await engine.startObservingTransport()

        // Connect and listen
        await engine.tapOrb()
        await clock.waitUntil { await t3WSFactory.socketCount == 1 }
        let rawT3Socket = await t3WSFactory.latestSocket
        let t3Socket = try XCTUnwrap(rawT3Socket)

        let scribe = try XCTUnwrap(scribeFactory.latestSession)
        await scribe.emit(.partial("Send via grace timer"))
        await clock.waitUntil { await engine.currentState().liveDraftText == "Send via grace timer" }

        // Gatekeeper schedules 600 ms grace timer.
        await engine.evaluateGatekeeperOnPause()
        let inGrace = await engine.currentState()
        XCTAssertEqual(inGrace.phase, .grace)

        // Advance 0.6 s -> graceTask fires -> must send orchestration.dispatchCommand on REAL T3 socket!
        let advanceTask = Task { await clock.advance(by: 0.6) }
        await clock.waitUntil {
            await t3Socket.sentTexts.contains(where: { $0.contains("orchestration.dispatchCommand") })
        }

        // Reply with real Effect RPC Exit(Success) frame for the dispatch Request ID!
        let sentFrames = await t3Socket.sentTexts
        let dispatchFrame = try XCTUnwrap(sentFrames.first(where: { $0.contains("orchestration.dispatchCommand") }))
        let dispatchJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(dispatchFrame.utf8)) as? [String: Any])
        let reqId = try XCTUnwrap(dispatchJSON["id"] as? String)
        await t3Socket.pushIncoming("""
        {"_tag":"Exit","requestId":"\(reqId)","exit":{"_tag":"Success","value":{"sequence":12}}}
        """)
        await advanceTask.value

        await clock.waitUntil {
            if case .working = await engine.currentState().phase { return true }
            return false
        }
        XCTAssertTrue(recorder.snapshot().contains(where: { $0.kind == "earcon:sent" }))

        // Part B: Verify idle cutoff speaks "Mic off" even when FakeAudioCueSink rejects cancelled Tasks!
        let idleHarness = await EngineHarness.make()
        defer { Task { await idleHarness.engine.shutdown() } }
        await idleHarness.engine.tapOrb()
        await idleHarness.clock.advance(by: 45.0)
        let paused = await idleHarness.engine.currentState()
        XCTAssertEqual(paused.phase, .paused(hasDraft: false, undoDiscardDeadline: nil))
        XCTAssertTrue(
            idleHarness.recorder.snapshot().contains(where: { $0.kind == "narrator:Mic off" }),
            "Idle cutoff must NOT self-cancel before speaking 'Mic off'"
        )
    }

    /// Finding #3: Scribe disconnect reconnects boundedly then pauses with error (never discarding speech),
    /// AND explicit send awaits `scribe.commit()` final text before dispatching!
    func testFinding3_ScribeDisconnectRecoveryAndFinalCommitBeforeSend() async throws {
        // Part A: Final commit awaited before dispatch so final words aren't clipped!
        let h1 = await EngineHarness.make()
        defer { Task { await h1.engine.shutdown() } }

        await h1.engine.tapOrb()
        await h1.clock.settleTasks()
        let scribe1 = try XCTUnwrap(h1.scribeFactory.latestSession)
        await scribe1.setEmitCommitAutomatically(false)
        await scribe1.emit(.partial("Check flights to"))
        await h1.clock.waitUntil { await h1.engine.currentState().liveDraftText == "Check flights to" }

        let sendTask = Task { await h1.engine.tapOrb() }
        await h1.clock.waitUntil { await scribe1.commitCount == 1 }
        // Final committed transcript arrives with the last word!
        await scribe1.emit(.committed("Check flights to Tokyo"))
        await sendTask.value

        let dispatched = await h1.transport.dispatched
        XCTAssertEqual(dispatched.count, 1)
        XCTAssertTrue(dispatched[0].text.hasSuffix("Check flights to Tokyo"))

        // Part B: Unexpected Scribe disconnect -> bounded reconnect -> pauses cleanly with error if reconnect fails!
        let h2 = await EngineHarness.make()
        defer { Task { await h2.engine.shutdown() } }

        await h2.engine.tapOrb()
        await h2.clock.settleTasks()
        let firstScribe = try XCTUnwrap(h2.scribeFactory.latestSession)
        await firstScribe.emit(.partial("Keep these words"))
        await h2.clock.waitUntil { await h2.engine.currentState().liveDraftText == "Keep these words" }

        // Next Scribe reconnect attempts fail -> must stop capture, pause keeping draft, and play error earcon!
        h2.scribeFactory.failSessions(startingAt: 1)
        await firstScribe.emit(.disconnected("socket dropped"))
        await h2.clock.waitUntil {
            await h2.engine.currentState().phase == .paused(hasDraft: true, undoDiscardDeadline: nil)
        }

        let afterDrop = await h2.engine.currentState()
        XCTAssertEqual(afterDrop.liveDraftText, "Keep these words")
        XCTAssertFalse(h2.audioIO.isCapturing, "Mic capture must stop when Scribe fails to reconnect")
        XCTAssertTrue(h2.recorder.snapshot().contains(where: { $0.kind == "earcon:error" }))
    }

    /// Finding #4: Rapid double-tap sends ONLY ONCE, and offline retry reuses the exact same (commandId, messageId)!
    func testFinding4_RapidDoubleTapDeduplicationAndStableRetryIDs() async throws {
        // Part A: Rapid double-tap while dispatch is in flight
        let h1 = await EngineHarness.make()
        defer { Task { await h1.engine.shutdown() } }

        await h1.engine.tapOrb()
        await h1.clock.settleTasks()
        let scribe = try XCTUnwrap(h1.scribeFactory.latestSession)
        await scribe.emit(.partial("Double tap message"))
        await h1.clock.waitUntil { await h1.engine.currentState().liveDraftText == "Double tap message" }

        await h1.transport.setSuspendDispatch(true)
        let tap1 = Task { await h1.engine.tapOrb() }
        await h1.clock.waitUntil { await h1.transport.isDispatchSuspended }
        // Fire second tap while first dispatch is in flight -> must be ignored!
        let tap2 = Task { await h1.engine.tapOrb() }
        await tap2.value
        await h1.transport.releaseSuspendedDispatch()
        await tap1.value

        let dispatched1 = await h1.transport.dispatched
        XCTAssertEqual(dispatched1.count, 1, "Rapid double-tap must never double-send")

        // Part B: Failed dispatch -> offline retry reuses identical commandId & messageId!
        let h2 = await EngineHarness.make()
        defer { Task { await h2.engine.shutdown() } }

        let seenIDs = LockedIDRecorder()
        await h2.transport.setPreAckHook { msg in
            seenIDs.append(commandId: msg.commandId, messageId: msg.messageId)
        }
        await h2.transport.setShouldFailDispatch(true)
        h2.reachability.setStatus(.hostAsleep)

        await h2.engine.tapOrb()
        await h2.clock.settleTasks()
        let scribe2 = try XCTUnwrap(h2.scribeFactory.latestSession)
        await scribe2.emit(.partial("Retry idempotently"))
        await h2.clock.waitUntil { await h2.engine.currentState().liveDraftText == "Retry idempotently" }

        await h2.engine.tapOrb()
        await h2.clock.settleTasks()
        let offlineState = await h2.engine.currentState()
        XCTAssertEqual(offlineState.phase, .offline(reason: .hostAsleep, hasDraft: true))
        XCTAssertEqual(offlineState.liveDraftText, "Retry idempotently")

        // Come back online and tap Retry -> must reuse the EXACT same (commandId, messageId)!
        h2.reachability.setStatus(.online)
        await h2.transport.setShouldFailDispatch(false)
        await h2.engine.tapOrb()
        await h2.clock.settleTasks()

        let attempts = seenIDs.snapshot()
        XCTAssertEqual(attempts.count, 2)
        XCTAssertEqual(attempts[0].commandId, attempts[1].commandId)
        XCTAssertEqual(attempts[0].messageId, attempts[1].messageId)
    }

    /// Finding #5: Speech onset cancels in-flight gatekeeper so stale `.stopOnly` never wipes drafts!
    func testFinding5_SpeechOnsetCancelsInFlightGatekeeper() async throws {
        let clock = FakeVoiceClock()
        let recorder = TimelineRecorder(clock: clock)
        let audioCues = FakeAudioCueSink(recorder: recorder)
        let audioIO = FakeVoiceAudioIO(recorder: recorder)
        let scribeFactory = FakeScribeFactory()
        let transport = FakeT3Transport()
        let tts = FakeTTSClient(recorder: recorder)
        let reachability = FakeReachabilityProbe(status: .online)
        let slowGatekeeper = SuspendedGatekeeper(outcome: .stopOnly)

        let engine = VoiceSessionEngine(
            bots: [EngineHarness.chiefBot, EngineHarness.patientBot],
            initialBotId: EngineHarness.chiefBot.id,
            clock: clock,
            scribeFactory: scribeFactory,
            transport: transport,
            ttsClient: tts,
            audioCues: audioCues,
            audioIO: audioIO,
            reachabilityProbe: reachability,
            gatekeeper: slowGatekeeper
        )
        defer { Task { await engine.shutdown() } }
        await engine.startObservingTransport()

        await engine.tapOrb()
        await clock.settleTasks()
        let scribe = try XCTUnwrap(scribeFactory.latestSession)
        await scribe.emit(.partial("Stop"))
        await clock.waitUntil { await engine.currentState().liveDraftText == "Stop" }

        // Kick off slow gatekeeper returning `.stopOnly`
        let evalTask = Task { await engine.evaluateGatekeeperOnPause() }
        await clock.waitUntil { await slowGatekeeper.isWaiting }

        // User starts speaking again while gatekeeper is in flight!
        await engine.handleLocalSpeechOnset()
        await scribe.emit(.partial("Stop talking about budget and check calendar"))
        await clock.waitUntil {
            await engine.currentState().liveDraftText == "Stop talking about budget and check calendar"
        }

        // Release stale gatekeeper `.stopOnly` -> MUST be ignored!
        await slowGatekeeper.resume()
        await evalTask.value

        let state = await engine.currentState()
        XCTAssertEqual(state.phase, .listening(hasDraft: true))
        XCTAssertEqual(state.liveDraftText, "Stop talking about budget and check calendar")
    }

    /// Finding #6: Single T3 observer guard + bounded T3 reconnect while `.working`!
    func testFinding6_SingleObserverAndBoundedT3Reconnect() async throws {
        let h = await EngineHarness.make()
        defer { Task { await h.engine.shutdown() } }

        // Concurrent observer starts must never install duplicate streams!
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<5 {
                group.addTask { await h.engine.startObservingTransport() }
            }
        }
        let streamCount = await h.transport.eventStreamCount
        XCTAssertEqual(streamCount, 1)

        // Dispatch a turn so engine is `.working`
        await h.engine.tapOrb()
        await h.clock.settleTasks()
        let scribe = try XCTUnwrap(h.scribeFactory.latestSession)
        await scribe.emit(.partial("Long running job"))
        await h.clock.waitUntil { await h.engine.currentState().liveDraftText == "Long running job" }
        await h.engine.tapOrb()
        await h.clock.settleTasks()

        // Socket drops while working -> bounded reconnect restores connection & keeps working!
        await h.transport.setConnected(false)
        await h.transport.emit(.disconnected(reason: "network blip"))
        await h.clock.waitUntil { await h.transport.reconnectCount == 1 }
        await h.clock.settleTasks()

        let afterReconnect = await h.engine.currentState()
        if case .working = afterReconnect.phase {
            // Expected
        } else {
            XCTFail("Expected .working after bounded reconnect, got \(afterReconnect.phase)")
        }
    }

    /// Finding #7: Multi-run queue keeps `isBusy == true` and `.queued` when Run A completes while Run B is queued,
    /// AND early `.queued` arriving before dispatch ACK announces `"<Bot> is busy, I queued it"` once!
    func testFinding7_MultiRunQueueAndEarlyQueuedAnnouncement() async throws {
        let h = await EngineHarness.make()
        defer { Task { await h.engine.shutdown() } }

        // Turn 1 -> Run A working
        await h.engine.tapOrb()
        await h.clock.settleTasks()
        let scribe1 = try XCTUnwrap(h.scribeFactory.latestSession)
        await scribe1.emit(.partial("Task A"))
        await h.clock.waitUntil { await h.engine.currentState().liveDraftText == "Task A" }
        await h.engine.tapOrb()
        await h.clock.settleTasks()
        let firstMsg = await h.transport.dispatched.first
        let msgA = try XCTUnwrap(firstMsg?.messageId)
        await h.transport.emit(.working(threadId: EngineHarness.chiefBot.threadId, runId: "run-A", userMessageId: msgA))
        await h.clock.waitUntil {
            if case .working(let id, _) = await h.engine.currentState().phase, id == "run-A" { return true }
            return false
        }

        // Tap orb to draft follow-up Task B, and emit `.queued(run-B)` BEFORE dispatch ACK finishes!
        await h.engine.tapOrb()
        await h.clock.settleTasks()
        let scribe2 = try XCTUnwrap(h.scribeFactory.latestSession)
        await scribe2.emit(.partial("Task B"))
        await h.clock.waitUntil { await h.engine.currentState().liveDraftText == "Task B" }

        await h.transport.setPreAckHook { msg in
            await h.transport.emit(.queued(
                threadId: EngineHarness.chiefBot.threadId,
                runId: "run-B",
                userMessageId: msg.messageId,
                position: 1,
                held: true
            ))
        }
        await h.engine.tapOrb()
        await h.clock.waitUntil {
            h.recorder.snapshot().contains(where: { $0.kind == "narrator:Chief is busy, I queued it" })
        }

        // Run A completes while Run B is STILL queued!
        await h.transport.emit(.completed(
            threadId: EngineHarness.chiefBot.threadId,
            runId: "run-A",
            userMessageId: msgA,
            answerText: "Task A finished."
        ))
        await h.clock.waitUntil {
            h.recorder.snapshot().contains(where: { $0.kind == "earcon:preSpeechBeep" })
                && h.clock.pendingSleeperCount > 0
        }
        await h.clock.advance(by: 0.12)
        await h.clock.waitUntil {
            if case .queued(let id, _, _) = await h.engine.currentState().phase, id == "run-B" {
                return true
            }
            return false
        }

        let afterRunA = await h.engine.currentState()
        XCTAssertTrue(afterRunA.isBusy, "Bot must stay busy while Run B is still queued")
        if case .queued(let runId, _, _) = afterRunA.phase {
            XCTAssertEqual(runId, "run-B")
        } else {
            XCTFail("Expected .queued(run-B) after Run A finished speaking, got \(afterRunA.phase)")
        }

        // Busy queue narrator must have been spoken exactly once for run-B!
        let queuedAnnouncements = h.recorder.snapshot().filter { $0.kind == "narrator:Chief is busy, I queued it" }
        XCTAssertEqual(queuedAnnouncements.count, 1)
    }

    /// Finding #8: Stopped (`.idle`) session MUST NEVER speak a late-arriving reply,
    /// AND switching bots while `.idle` preserves unread replies!
    func testFinding8_StoppedSessionNeverSpeaksLateReplyAndIdleBotSwitchPreservesUnread() async throws {
        let h = await EngineHarness.make()
        defer { Task { await h.engine.shutdown() } }

        // User stops session -> `.idle`
        let initialPhase = await h.engine.currentState().phase
        XCTAssertEqual(initialPhase, .idle)

        // Late reply arrives while `.idle` -> MUST stay completely silent and store unread reply!
        await h.transport.emit(.completed(
            threadId: EngineHarness.chiefBot.threadId,
            runId: "run-late",
            userMessageId: nil,
            answerText: "Late reply while idle."
        ))
        await h.clock.waitUntil {
            await h.engine.currentState().currentSessionTurns.contains(where: { $0.id == "reply-run-late" })
        }
        await h.clock.advance(by: 1.0)

        let idleState = await h.engine.currentState()
        XCTAssertEqual(idleState.phase, .idle)
        XCTAssertTrue(h.recorder.snapshot().isEmpty, "Late reply while .idle must produce ZERO audio")
        let chiefPill1 = try XCTUnwrap(idleState.bots.first(where: { $0.id == EngineHarness.chiefBot.id }))
        XCTAssertTrue(chiefPill1.hasUnreadReply)

        // Switch away to Reflect and back to Chief while `.idle` -> unread reply MUST NOT be dropped!
        await h.engine.selectBot(id: EngineHarness.patientBot.id)
        await h.engine.selectBot(id: EngineHarness.chiefBot.id)
        let backIdleState = await h.engine.currentState()
        XCTAssertEqual(backIdleState.phase, .idle)
        let chiefPill2 = try XCTUnwrap(backIdleState.bots.first(where: { $0.id == EngineHarness.chiefBot.id }))
        XCTAssertTrue(chiefPill2.hasUnreadReply, "Switching bots while .idle must preserve unread reply")
        XCTAssertTrue(h.recorder.snapshot().isEmpty)
    }

    /// Re-check #1: Stopped (`.idle`) session ignores late `.queued` events and reconnect recovery/exhaustion.
    func testRecheck1_StoppedSessionIgnoresLateQueuedAndReconnectEvents() async throws {
        let h = await EngineHarness.make()
        defer { Task { await h.engine.shutdown() } }

        // Start a run, then stop the session to `.idle`.
        await h.engine.tapOrb()
        await h.clock.settleTasks()
        let scribe = try XCTUnwrap(h.scribeFactory.latestSession)
        await scribe.emit(.partial("Background work"))
        await h.clock.waitUntil { await h.engine.currentState().liveDraftText == "Background work" }
        await h.engine.tapOrb()
        await h.clock.waitUntil {
            if case .working = await h.engine.currentState().phase { return true }
            return false
        }
        await h.engine.stopSession(preserveDraft: true)
        await h.clock.waitUntil { await h.engine.currentState().phase == .idle }
        let baselineCount = h.recorder.snapshot().count

        // Late `.queued` arrives while `.idle` -> must stay `.idle` and produce zero audio!
        await h.transport.emit(.queued(
            threadId: EngineHarness.chiefBot.threadId,
            runId: "run-late-queued",
            userMessageId: nil,
            position: 1,
            held: true
        ))
        await h.clock.settleTasks()
        let afterQueued = await h.engine.currentState()
        XCTAssertEqual(afterQueued.phase, .idle)
        XCTAssertEqual(h.recorder.snapshot().count, baselineCount)

        // Socket drops and reconnect succeeds while `.idle` -> must stay `.idle`!
        await h.transport.setConnected(false)
        await h.transport.emit(.disconnected(reason: "blip"))
        await h.clock.waitUntil { await h.transport.reconnectCount == 1 }
        await h.clock.settleTasks()
        let afterReconnect = await h.engine.currentState()
        XCTAssertEqual(afterReconnect.phase, .idle)

        // Socket drops and exhausts reconnect while `.idle` -> must stay `.idle`, never `.offline`!
        await h.transport.setConnected(false)
        await h.transport.setShouldFailReconnect(true)
        await h.transport.emit(.disconnected(reason: "down"))
        await h.clock.waitUntil { await h.transport.reconnectCount == 2 }
        await h.clock.advance(by: 1.0)
        await h.clock.waitUntil { await h.transport.reconnectCount == 3 }
        await h.clock.advance(by: 2.0)
        await h.clock.waitUntil { await h.transport.reconnectCount == 4 }
        await h.clock.advance(by: 4.0)
        await h.clock.settleTasks()
        let afterExhausted = await h.engine.currentState()
        XCTAssertEqual(afterExhausted.phase, .idle)
        XCTAssertEqual(h.recorder.snapshot().count, baselineCount)
    }

    /// Re-check #2: Late dispatch ACK resolving after Stop or bot switch must NOT hijack foreground phase or audio.
    func testRecheck2_LateDispatchAckDoesNotOverrideStopOrBotSwitch() async throws {
        let h = await EngineHarness.make()
        defer { Task { await h.engine.shutdown() } }

        await h.engine.tapOrb()
        await h.clock.settleTasks()
        let scribe = try XCTUnwrap(h.scribeFactory.latestSession)
        await scribe.emit(.partial("Slow ACK message"))
        await h.clock.waitUntil { await h.engine.currentState().liveDraftText == "Slow ACK message" }

        await h.transport.setSuspendDispatch(true)
        let sendTask = Task { await h.engine.tapOrb() }
        await h.clock.waitUntil { await h.transport.isDispatchSuspended }

        // User switches to Reflect while Chief's dispatch ACK is still in flight!
        await h.engine.selectBot(id: EngineHarness.patientBot.id)
        await h.clock.waitUntil { await h.engine.currentState().activeBot?.id == EngineHarness.patientBot.id }
        let baselineCount = h.recorder.snapshot().count

        // Release Chief's late ACK -> foreground MUST stay on Reflect, zero `.sent` earcon hijack!
        await h.transport.releaseSuspendedDispatch()
        await sendTask.value
        await h.clock.settleTasks()

        let state = await h.engine.currentState()
        XCTAssertEqual(state.activeBot?.id, EngineHarness.patientBot.id)
        if case .working = state.phase {
            XCTFail("Late ACK from Chief must not overwrite Reflect's foreground phase")
        }
        let addedEvents = Array(h.recorder.snapshot().dropFirst(baselineCount))
        XCTAssertFalse(addedEvents.contains(where: { $0.kind == "earcon:sent" }))
        let chiefPill = try XCTUnwrap(state.bots.first(where: { $0.id == EngineHarness.chiefBot.id }))
        XCTAssertTrue(chiefPill.isBusy, "Chief's background state should still track the dispatched run")
        XCTAssertFalse(chiefPill.hasParkedDraft, "Chief's dispatched draft should still be cleared")
    }

    /// Re-check #3: Lost dispatch ACK after `.working` already arrived reconciles draft cleanly with zero double-send.
    func testRecheck3_LostAckAfterWorkingReconcilesDraftWithoutDoubleSend() async throws {
        let h = await EngineHarness.make()
        defer { Task { await h.engine.shutdown() } }

        await h.engine.tapOrb()
        await h.clock.settleTasks()
        let scribe = try XCTUnwrap(h.scribeFactory.latestSession)
        await scribe.emit(.partial("Accepted before socket drop"))
        await h.clock.waitUntil { await h.engine.currentState().liveDraftText == "Accepted before socket drop" }

        // Server emits `.working` for this exact `userMessageId`, then dispatch RPC fails (lost ACK)!
        await h.transport.setShouldFailDispatch(true)
        await h.transport.setPreAckHook { msg in
            await h.transport.emit(.working(
                threadId: EngineHarness.chiefBot.threadId,
                runId: "run-accepted",
                userMessageId: msg.messageId
            ))
            // Yield so the engine observes `.working` before the RPC throws.
            await Task.yield()
        }

        await h.engine.tapOrb()
        await h.clock.settleTasks()

        let state = await h.engine.currentState()
        XCTAssertEqual(state.liveDraftText, "", "Draft must be cleared once T3 emits `.working` for that messageId")
        if case .offline = state.phase {
            XCTFail("Lost ACK after `.working` must not drop into `.offline`")
        }
        XCTAssertTrue(state.isBusy)
        let attemptCount = await h.transport.attemptedDispatches.count
        XCTAssertEqual(attemptCount, 1)
    }

    /// Re-check #4: `.completed` arriving before dispatch ACK must NOT recreate a phantom `.working` run.
    func testRecheck4_CompletionBeforeAckDoesNotRecreatePhantomWorkingRun() async throws {
        let h = await EngineHarness.make()
        defer { Task { await h.engine.shutdown() } }

        await h.engine.tapOrb()
        await h.clock.settleTasks()
        let scribe = try XCTUnwrap(h.scribeFactory.latestSession)
        await scribe.emit(.partial("Instant answer"))
        await h.clock.waitUntil { await h.engine.currentState().liveDraftText == "Instant answer" }

        await h.transport.setSuspendDispatch(true)
        let sendTask = Task { await h.engine.tapOrb() }
        await h.clock.waitUntil { await h.transport.isDispatchSuspended }
        let lastDispatched = await h.transport.attemptedDispatches.last
        let msg = try XCTUnwrap(lastDispatched)

        // Completion arrives BEFORE dispatch ACK resolves!
        await h.transport.emit(.completed(
            threadId: EngineHarness.chiefBot.threadId,
            runId: "run-fast",
            userMessageId: msg.messageId,
            answerText: "Done immediately."
        ))
        await h.clock.waitUntil {
            await h.engine.currentState().currentSessionTurns.contains(where: { $0.id == "reply-run-fast" })
        }

        // Now ACK resolves -> must NOT recreate phantom `.working` run!
        await h.transport.releaseSuspendedDispatch()
        await sendTask.value
        await h.clock.settleTasks()

        let state = await h.engine.currentState()
        XCTAssertFalse(state.isBusy, "Already-settled messageId must not recreate a phantom working run")
        if case .working = state.phase {
            XCTFail("Already-settled messageId must not revert phase to .working")
        }
    }

    /// Re-check #5: Repeated `.disconnected` events must NOT reset the bounded reconnect retry budget.
    func testRecheck5_RepeatedDisconnectsDoNotResetBoundedReconnectBudget() async throws {
        let h = await EngineHarness.make()
        defer { Task { await h.engine.shutdown() } }

        await h.engine.tapOrb()
        await h.clock.settleTasks()
        let scribe = try XCTUnwrap(h.scribeFactory.latestSession)
        await scribe.emit(.partial("Stay bounded"))
        await h.clock.waitUntil { await h.engine.currentState().liveDraftText == "Stay bounded" }
        await h.engine.tapOrb()
        await h.clock.waitUntil {
            if case .working = await h.engine.currentState().phase { return true }
            return false
        }

        await h.transport.setConnected(false)
        await h.transport.setShouldFailReconnect(true)

        // First disconnect starts the 3-attempt bounded loop [1s, 2s, 4s].
        await h.transport.emit(.disconnected(reason: "drop-1"))
        await h.clock.waitUntil { await h.transport.reconnectCount == 1 }

        // Spam additional disconnects mid-backoff -> must NOT reset or restart the task!
        await h.transport.emit(.disconnected(reason: "drop-2"))
        await h.transport.emit(.disconnected(reason: "drop-3"))
        await h.clock.settleTasks()
        let countAfterSpam = await h.transport.reconnectCount
        XCTAssertEqual(countAfterSpam, 1, "Repeated disconnects must not reset reconnect task")

        await h.clock.advance(by: 1.0)
        await h.clock.waitUntil { await h.transport.reconnectCount == 2 }
        await h.transport.emit(.disconnected(reason: "drop-4"))
        await h.clock.advance(by: 2.0)
        await h.clock.waitUntil { await h.transport.reconnectCount == 3 }
        await h.clock.advance(by: 4.0)
        await h.clock.waitUntil {
            if case .offline = await h.engine.currentState().phase { return true }
            return false
        }

        let finalAttempts = await h.transport.reconnectCount
        XCTAssertEqual(finalAttempts, 3, "Reconnect budget must remain strictly bounded at 3 attempts")
    }

    /// End-to-end pause-timer wiring with real `JevTurnEndGatekeeper` (rules path, zero network):
    /// 1.2 s pause on `.brisk` bot with trailing handoff -> `.grace` (600 ms) -> auto-dispatch!
    func testPauseTimerTriggersJevTurnEndGatekeeperAndGraceDispatch() async throws {
        let clock = FakeVoiceClock()
        let scribeFactory = FakeScribeFactory()
        let transport = FakeT3Transport()
        let recorder = TimelineRecorder(clock: clock)
        let tts = FakeTTSClient(recorder: recorder)
        let cues = FakeAudioCueSink(recorder: recorder)
        let audioIO = FakeVoiceAudioIO(recorder: recorder)
        let probe = FakeReachabilityProbe(status: .online)
        let jevGatekeeper = JevTurnEndGatekeeper(apiKey: "")

        let engine = VoiceSessionEngine(
            bots: [EngineHarness.chiefBot, EngineHarness.patientBot],
            initialBotId: EngineHarness.chiefBot.id,
            actionButtonDefaultBotId: EngineHarness.chiefBot.id,
            clock: clock,
            scribeFactory: scribeFactory,
            transport: transport,
            ttsClient: tts,
            audioCues: cues,
            audioIO: audioIO,
            reachabilityProbe: probe,
            gatekeeper: jevGatekeeper
        )
        defer { Task { await engine.shutdown() } }

        await engine.startObservingTransport()
        await engine.tapOrb()
        await clock.settleTasks()

        let scribe = try XCTUnwrap(scribeFactory.latestSession)
        await scribe.emit(.partial("Check my calendar, over."))
        await clock.waitUntil { await engine.currentState().liveDraftText == "Check my calendar, over." }

        // Before 1.2 s brisk silence threshold, must still be `.listening` (not `.grace` yet).
        await clock.advance(by: 0.8)
        let beforeThreshold = await engine.currentState().phase
        XCTAssertEqual(beforeThreshold, .listening(hasDraft: true))

        // Crossing 1.2 s triggers `JevTurnEndGatekeeper` -> rule match `.send` -> `.grace`!
        await clock.advance(by: 0.45)
        await clock.waitUntil { await engine.currentState().phase == .grace }

        // Crossing 0.6 s grace dispatches the turn automatically!
        await clock.advance(by: 0.65)
        await clock.waitUntil { await transport.dispatched.count == 1 }
        let firstDispatched = await transport.dispatched.first
        let dispatched = try XCTUnwrap(firstDispatched)
        XCTAssertTrue(dispatched.text.contains("Check my calendar, over."))
    }

    func testDisconnectAndReconnectResubscribesPreviouslyVisitedBotOnNewSocket() async throws {
        let h = await EngineHarness.make()
        defer { Task { await h.engine.shutdown() } }

        // 1. Visit bot A and bot B on the initial connection.
        await h.engine.tapOrb()
        await h.clock.settleTasks()
        let initialSubs1 = await h.transport.subscribedThreads
        XCTAssertEqual(initialSubs1, [EngineHarness.chiefBot.threadId])

        await h.engine.selectBot(id: EngineHarness.patientBot.id)
        await h.clock.settleTasks()
        let initialSubs2 = await h.transport.subscribedThreads
        XCTAssertEqual(
            initialSubs2,
            [EngineHarness.chiefBot.threadId, EngineHarness.patientBot.threadId]
        )

        // 2. Intentional background disconnect (no error `.disconnected` event emitted on stream).
        await h.engine.stopSession(preserveDraft: true)
        await h.engine.resetSubscriptions()
        await h.transport.disconnect()

        // 3. Warm widget re-launch into previously visited bot A must re-subscribe on the new socket!
        let startedA = await h.engine.startListeningForBot(id: EngineHarness.chiefBot.id)
        XCTAssertTrue(startedA)
        let afterReconnectA = await h.transport.subscribedThreads
        XCTAssertEqual(
            afterReconnectA,
            [
                EngineHarness.chiefBot.threadId,
                EngineHarness.patientBot.threadId,
                EngineHarness.chiefBot.threadId,
            ]
        )

        // 4. Switching back to previously visited bot B also re-subscribes on the new socket!
        await h.engine.selectBot(id: EngineHarness.patientBot.id)
        await h.clock.settleTasks()
        let afterReconnectB = await h.transport.subscribedThreads
        XCTAssertEqual(
            afterReconnectB,
            [
                EngineHarness.chiefBot.threadId,
                EngineHarness.patientBot.threadId,
                EngineHarness.chiefBot.threadId,
                EngineHarness.patientBot.threadId,
            ]
        )
    }

    // MARK: - Production-Safety Hardening Pass A Tests

    /// Astra Major #3: Scribe disconnect during `.grace` cancels grace/gatekeeper immediately ->
    /// zero messages dispatched, draft preserved; local speech onset hook cancels `.grace` too!
    func testPassA_ScribeDisconnectDuringGraceAndLocalSpeechOnsetNeverDispatchDraft() async throws {
        let h = await EngineHarness.make(gatekeeperOutcome: .send)
        defer { Task { await h.engine.shutdown() } }

        await h.engine.tapOrb()
        await h.clock.settleTasks()
        let scribe1 = try XCTUnwrap(h.scribeFactory.latestSession)
        await scribe1.emit(.partial("Unfinished thought about"))
        await h.clock.waitUntil { await h.engine.currentState().liveDraftText == "Unfinished thought about" }

        // Enter `.grace` via gatekeeper.
        await h.engine.evaluateGatekeeperOnPause()
        let phaseInGrace = await h.engine.currentState().phase
        XCTAssertEqual(phaseInGrace, .grace)

        // Scribe disconnects mid-grace -> MUST cancel grace timer and revert to `.listening`!
        await scribe1.emit(.disconnected("socket dropped"))
        await h.clock.waitUntil { await h.engine.currentState().phase == .listening(hasDraft: true) }

        // Advance well past sendGraceDuration (0.6 s) -> ZERO dispatches, draft preserved!
        await h.clock.advance(by: 1.5)
        let dispatchedAfterDrop = await h.transport.dispatched
        XCTAssertTrue(dispatchedAfterDrop.isEmpty, "Scribe disconnect during .grace must NEVER dispatch an unfinished draft")
        let draftAfterDrop = await h.engine.currentState().liveDraftText
        XCTAssertEqual(draftAfterDrop, "Unfinished thought about")

        // Also verify `VoiceAudioIO`'s `onLocalSpeechOnset` hook cancels `.grace` when user resumes speaking!
        await h.engine.evaluateGatekeeperOnPause()
        let phaseInGrace2 = await h.engine.currentState().phase
        XCTAssertEqual(phaseInGrace2, .grace)

        h.audioIO.triggerLocalSpeechOnset()
        await h.clock.waitUntil { await h.engine.currentState().phase == .listening(hasDraft: true) }
        await h.clock.advance(by: 1.5)
        let dispatchedAfterOnset = await h.transport.dispatched
        XCTAssertTrue(dispatchedAfterOnset.isEmpty, "Local acoustic speech onset during .grace must cancel auto-send")
    }

    /// Astra Major #4: Headset disconnect during preflight resets `pendingDispatch.inFlight`
    /// while preserving stable `(commandId, messageId)` so subsequent send retries cleanly!
    func testPassA_HeadsetDisconnectDuringPreflightResetsInFlightAndRetriesWithSameIDs() async throws {
        let h = await EngineHarness.make(connected: true, reachabilityStatus: .online)
        defer { Task { await h.engine.shutdown() } }

        await h.engine.tapOrb()
        await h.clock.settleTasks()
        let scribe = try XCTUnwrap(h.scribeFactory.latestSession)
        await scribe.emit(.partial("Critical retry draft"))
        await h.clock.waitUntil { await h.engine.currentState().liveDraftText == "Critical retry draft" }

        // 1. First send fails at dispatchUserMessage -> records stable (commandId, messageId) and enters `.offline`.
        await h.transport.setShouldFailDispatch(true)
        await h.engine.tapOrb()
        await h.clock.settleTasks()
        let firstAttempts = await h.transport.attemptedDispatches
        XCTAssertEqual(firstAttempts.count, 1)
        let firstCmd = firstAttempts[0].commandId
        let firstMsg = firstAttempts[0].messageId

        // 2. Retry from `.offline`, suspending inside `ensureConnectedWithPreflight` (`transport.connect()`).
        await h.transport.setConnected(false)
        await h.transport.setShouldFailDispatch(false)
        await h.transport.setSuspendConnect(true)

        let retryTask = Task { await h.engine.tapOrb() }
        await h.clock.waitUntil { await h.transport.isConnectSuspended }

        // Headset disconnects while preflight is suspended!
        await h.engine.handleAudioRouteDisconnected()
        await h.transport.setSuspendConnect(false)
        await h.transport.releaseSuspendedConnect()
        await retryTask.value
        await h.clock.settleTasks()

        let dispatchedDuringDisconnect = await h.transport.dispatched
        XCTAssertTrue(dispatchedDuringDisconnect.isEmpty)
        let draftAfterDisconnect = await h.engine.currentState().liveDraftText
        XCTAssertEqual(draftAfterDisconnect, "Critical retry draft")

        // 3. User resumes and sends -> MUST NOT be permanently blocked by `inFlight == true`,
        //    and MUST reuse the exact same `(commandId, messageId)`!
        await h.transport.setConnected(true)
        await h.engine.tapOrb() // resume from `.paused` -> `.listening`
        await h.clock.settleTasks()
        await h.engine.tapOrb() // dispatch draft!
        await h.clock.settleTasks()

        let finalDispatched = await h.transport.dispatched
        XCTAssertEqual(finalDispatched.count, 1, "Draft must not be permanently blocked after headset disconnect during preflight")
        XCTAssertEqual(finalDispatched[0].commandId, firstCmd)
        XCTAssertEqual(finalDispatched[0].messageId, firstMsg)
    }

    /// Astra Major #5: `stopSession()` during `"Mic off"` narrator playback in `pauseKeepingDraft`
    /// MUST NOT pop `pendingRepliesToSpeak` or restart TTS playback afterward!
    func testPassA_StopSessionDuringMicOffNeverStartsQueuedReplyPlayback() async throws {
        let h = await EngineHarness.make()
        defer { Task { await h.engine.shutdown() } }

        // Start listening and create a draft.
        await h.engine.tapOrb()
        await h.clock.settleTasks()
        let scribe = try XCTUnwrap(h.scribeFactory.latestSession)
        await scribe.emit(.partial("Drafting while reply arrives"))
        await h.clock.waitUntil { await h.engine.currentState().liveDraftText == "Drafting while reply arrives" }

        // A reply arrives while user is actively listening -> queued in `pendingRepliesToSpeak`.
        await h.transport.emit(.completed(
            threadId: EngineHarness.chiefBot.threadId,
            runId: "run-queued-reply",
            userMessageId: nil,
            answerText: "This reply must not play after stop."
        ))
        await h.clock.waitUntil {
            await h.engine.currentState().currentSessionTurns.contains(where: { $0.id == "reply-run-queued-reply" })
        }

        // Suspend narrator on `"Mic off"`, then trigger `longPressOrb()` -> `pauseKeepingDraft`.
        h.audioCues.suspendNextNarrator(matching: "Mic off")
        let pauseTask = Task { await h.engine.longPressOrb() }
        await h.clock.waitUntil { h.audioCues.isNarratorSuspended }

        // User stops session while `"Mic off"` is playing!
        await h.engine.stopSession(preserveDraft: true)
        h.audioCues.releaseSuspendedNarrator()
        await pauseTask.value
        await h.clock.settleTasks()

        let finalState = await h.engine.currentState()
        XCTAssertEqual(finalState.phase, .idle, "Session must stay .idle after stopSession during Mic off")
        let ttsCalls = await h.tts.calls
        XCTAssertTrue(ttsCalls.isEmpty, "Zero queued TTS playback may start after stopSession()")
        XCTAssertFalse(h.recorder.snapshot().contains(where: { $0.kind == "ttsPlay:start" }))
    }

    /// Astra Major #7: Subscription failure prevents dispatch & preserves draft;
    /// unexpected subscription stream exit clears subscriptions and triggers resubscribe!
    func testPassA_SubscriptionFailurePreventsDispatchAndUnexpectedExitTriggersResubscribe() async throws {
        // Part A: `waitUntilSynchronized` fails -> dispatch does NOT call `dispatchUserMessage`, enters offline preserving draft.
        let h1 = await EngineHarness.make(connected: true, reachabilityStatus: .online)
        defer { Task { await h1.engine.shutdown() } }

        await h1.engine.tapOrb()
        await h1.clock.settleTasks()
        let scribe1 = try XCTUnwrap(h1.scribeFactory.latestSession)
        await scribe1.emit(.partial("Do not send into dead subscription"))
        await h1.clock.waitUntil { await h1.engine.currentState().liveDraftText == "Do not send into dead subscription" }

        // Simulate subscription invalidation + failing re-sync.
        await h1.engine.resetSubscriptions()
        await h1.transport.setShouldFailSync(true)

        await h1.engine.tapOrb()
        await h1.clock.settleTasks()

        let dispatched1 = await h1.transport.dispatched
        XCTAssertTrue(dispatched1.isEmpty, "Must never dispatch when thread subscription fails to synchronize")
        let state1 = await h1.engine.currentState()
        if case .offline(_, let hasDraft) = state1.phase {
            XCTAssertTrue(hasDraft)
        } else {
            XCTFail("Expected .offline with preserved draft when subscription fails, got \(state1.phase)")
        }
        XCTAssertEqual(state1.liveDraftText, "Do not send into dead subscription")

        // Part B: Unexpected subscription stream exit while socket stays connected -> clears & re-subscribes!
        let h2 = await EngineHarness.make(connected: true, reachabilityStatus: .online)
        defer { Task { await h2.engine.shutdown() } }

        await h2.engine.tapOrb()
        await h2.clock.settleTasks()
        let scribe2 = try XCTUnwrap(h2.scribeFactory.latestSession)
        await scribe2.emit(.partial("Watch my run"))
        await h2.clock.waitUntil { await h2.engine.currentState().liveDraftText == "Watch my run" }
        await h2.engine.tapOrb()
        await h2.clock.waitUntil {
            if case .working = await h2.engine.currentState().phase { return true }
            return false
        }
        let subsBeforeExit = await h2.transport.subscribedThreads.count

        // Emit unexpected stream exit while socket remains connected (`isConnected == true`).
        await h2.transport.emit(.disconnected(reason: "subscription stream ended (thread-chief): Die"))
        await h2.clock.waitUntil {
            await h2.transport.subscribedThreads.count > subsBeforeExit
        }
        let subsAfterExit = await h2.transport.subscribedThreads.count
        XCTAssertGreaterThan(subsAfterExit, subsBeforeExit, "Engine must re-subscribe after unexpected stream exit even when socket stayed up")
    }

    /// Astra Major #9: `activateFromPublicURL()` starts/focuses listening or interrupts speaking,
    /// and NEVER submits an existing draft from `.listening`, `.holding`, `.grace`, or `.offline`.
    func testPassA_ActivateFromPublicURLStartsOrInterruptsButNeverSubmitsDraft() async throws {
        let h = await EngineHarness.make(gatekeeperOutcome: .send)
        defer { Task { await h.engine.shutdown() } }

        // From `.idle`: starts listening on default pinned bot.
        await h.engine.activateFromPublicURL()
        await h.clock.settleTasks()
        let listeningPhase = await h.engine.currentState().phase
        XCTAssertEqual(listeningPhase, .listening(hasDraft: false))

        // While `.listening(hasDraft: true)`: MUST NOT submit draft!
        let scribe = try XCTUnwrap(h.scribeFactory.latestSession)
        await scribe.emit(.partial("Sensitive draft text"))
        await h.clock.waitUntil { await h.engine.currentState().liveDraftText == "Sensitive draft text" }
        await h.engine.activateFromPublicURL()
        await h.clock.settleTasks()
        let dispatched1 = await h.transport.dispatched
        XCTAssertTrue(dispatched1.isEmpty, "Public URL must NEVER submit draft from .listening")

        // While `.grace`: cancels grace and keeps listening without submitting!
        await h.engine.evaluateGatekeeperOnPause()
        let gracePhase = await h.engine.currentState().phase
        XCTAssertEqual(gracePhase, .grace)
        await h.engine.activateFromPublicURL()
        await h.clock.advance(by: 1.5)
        let dispatched2 = await h.transport.dispatched
        XCTAssertTrue(dispatched2.isEmpty, "Public URL must NEVER submit draft from .grace")
        let draftKept = await h.engine.currentState().liveDraftText
        XCTAssertEqual(draftKept, "Sensitive draft text")
    }

    /// Astra Major #10: `commitAndStopListeningPipeline` enforces ONE end-to-end bounded deadline
    /// (`config.finalCommitTimeout`) even when `scribe.sendAudio` stalls indefinitely!
    func testPassA_CommitAndStopEnforcesSingleBoundedDeadlineOverStalledPCMForwarder() async throws {
        let h = await EngineHarness.make()
        defer { Task { await h.engine.shutdown() } }

        await h.engine.tapOrb()
        await h.clock.settleTasks()
        let scribe = try XCTUnwrap(h.scribeFactory.latestSession)
        await scribe.setStallSendAudio(true)
        await scribe.emit(.partial("Send even if audio write stalls"))
        await h.clock.waitUntil { await h.engine.currentState().liveDraftText == "Send even if audio write stalls" }

        // Push a PCM chunk into the forwarder so `scribe.sendAudio` stalls.
        h.audioIO.emitPCM(Data(repeating: 0x05, count: 3200))
        await h.clock.settleTasks()

        let sendTask = Task { await h.engine.tapOrb() }
        await h.clock.settleTasks()

        // Advance clock by `finalCommitTimeout` (0.5 s) -> forwarder must be cancelled & dispatch must complete!
        await h.clock.advance(by: 0.6)
        await sendTask.value

        let dispatched = await h.transport.dispatched
        XCTAssertEqual(dispatched.count, 1, "Dispatch must not hang forever when PCM forwarder stalls")
        XCTAssertTrue(dispatched[0].text.contains("Send even if audio write stalls"))
    }

    /// Astra Minor #12: `HTTPReachabilityProbe` probes `/healthz` on Skiros, rejects HTTP 500,
    /// and accepts `2xx` (plus `401`/`403` on auth-gated T3).
    func testPassA_HTTPReachabilityProbeUsesHealthzAndRejectsHTTP500() async throws {
        final class RecordedPaths: @unchecked Sendable {
            private let lock = NSLock()
            var urls: [URL] = []
            func append(_ url: URL) { lock.withLock { urls.append(url) } }
            func snapshot() -> [URL] { lock.withLock { urls } }
        }

        // Case 1: Both T3 and Skiros return HTTP 500 -> MUST be `.offline`, NEVER `.online` or `.hostAsleep`!
        let paths500 = RecordedPaths()
        let http500 = StubReachabilityHTTP { url in
            paths500.append(url)
            return HTTPResponse(statusCode: 500, body: Data())
        }
        let probe500 = HTTPReachabilityProbe(
            t3BaseURL: URL(string: "https://t3.example.ts.net"),
            skirosBaseURL: URL(string: "https://server.example.ts.net"),
            http: http500,
            clock: FakeVoiceClock()
        )
        let result500 = await probe500.check()
        XCTAssertEqual(result500, .offline, "HTTP 500 must NEVER be treated as healthy .online or .hostAsleep")
        XCTAssertTrue(
            paths500.snapshot().contains(where: { $0.host == "server.example.ts.net" && $0.path == "/healthz" }),
            "Skiros reachability probe must check /healthz"
        )

        // Case 2: T3 returns 401 (auth-gated) while Skiros is down -> `.online`.
        let http401 = StubReachabilityHTTP { url in
            if url.host == "t3.example.ts.net" {
                return HTTPResponse(statusCode: 401, body: Data())
            }
            throw URLError(.cannotConnectToHost)
        }
        let probe401 = HTTPReachabilityProbe(
            t3BaseURL: URL(string: "https://t3.example.ts.net"),
            skirosBaseURL: URL(string: "https://server.example.ts.net"),
            http: http401,
            clock: FakeVoiceClock()
        )
        let result401 = await probe401.check()
        XCTAssertEqual(result401, .online)
    }

    func testExportAndRestorePreservedBotStatesSurvivesEngineRebuild() async throws {
        let h1 = await EngineHarness.make()
        defer { Task { await h1.engine.shutdown() } }

        // Park a draft on the default bot.
        await h1.engine.tapOrb()
        await h1.clock.settleTasks()
        let scribe = try XCTUnwrap(h1.scribeFactory.latestSession)
        await scribe.emit(.committed("Keep this parked draft across config sync"))
        await h1.clock.waitUntil {
            await h1.engine.currentState().liveDraftText == "Keep this parked draft across config sync"
        }
        await h1.engine.stopSession(preserveDraft: true)
        await h1.clock.settleTasks()

        let exported = await h1.engine.exportPreservedBotStates()
        XCTAssertEqual(exported[EngineHarness.chiefBot.id]?.draft.fullText, "Keep this parked draft across config sync")

        // Rebuild a fresh engine and restore the exported states.
        let h2 = await EngineHarness.make()
        defer { Task { await h2.engine.shutdown() } }
        await h2.engine.restorePreservedBotStates(exported)

        let restoredState = await h2.engine.currentState()
        XCTAssertEqual(restoredState.liveDraftText, "Keep this parked draft across config sync")

        // Switch away to confirm the restored draft also shows the parked-draft badge on the pill.
        await h2.engine.selectBot(id: EngineHarness.patientBot.id)
        let switchedState = await h2.engine.currentState()
        XCTAssertEqual(
            switchedState.bots.first(where: { $0.id == EngineHarness.chiefBot.id })?.hasParkedDraft,
            true
        )

        // Restoring into an engine where the bot's threadId changed must NEVER bind the old draft
        // to the new threadId.
        let reroutedChief = BotProfile(
            id: EngineHarness.chiefBot.id,
            name: EngineHarness.chiefBot.name,
            threadId: "thr_brand_new_destination",
            environmentId: EngineHarness.chiefBot.environmentId,
            voiceId: EngineHarness.chiefBot.voiceId,
            accentHex: EngineHarness.chiefBot.accentHex,
            turnPolicy: EngineHarness.chiefBot.turnPolicy,
            pinned: EngineHarness.chiefBot.pinned
        )
        let h3 = await EngineHarness.make()
        defer { Task { await h3.engine.shutdown() } }
        await h3.engine.updateBots([reroutedChief, EngineHarness.patientBot])
        let unsubscribed = await h3.transport.unsubscribedThreads
        XCTAssertTrue(unsubscribed.contains(EngineHarness.chiefBot.threadId))
        XCTAssertTrue(unsubscribed.contains(EngineHarness.helperBot.threadId))
        await h3.engine.restorePreservedBotStates(exported)
        let reroutedState = await h3.engine.currentState()
        XCTAssertEqual(reroutedState.liveDraftText, "")
    }

    func testExportAndRestorePreservesPendingDispatchIdempotencyIDsAndUnpinUpdatesActionDefault() async throws {
        // 1. Ambiguous dispatch failure leaves pendingDispatch with stable commandId/messageId.
        let h1 = await EngineHarness.make()
        defer { Task { await h1.engine.shutdown() } }
        await h1.transport.setShouldFailDispatch(true)

        await h1.engine.tapOrb()
        await h1.clock.settleTasks()
        let scribe = try XCTUnwrap(h1.scribeFactory.latestSession)
        await scribe.emit(.committed("Idempotent retry across rebuild"))
        await h1.clock.waitUntil {
            await h1.engine.currentState().liveDraftText == "Idempotent retry across rebuild"
        }
        await h1.engine.tapOrb()
        await h1.clock.settleTasks()
        let firstAttempts = await h1.transport.attemptedDispatches
        XCTAssertEqual(firstAttempts.count, 1)

        // Export and rebuild into h2 whose transport succeeds; retry must reuse exact IDs!
        let exported = await h1.engine.exportPreservedBotStates()
        XCTAssertNotNil(exported[EngineHarness.chiefBot.id]?.pendingDispatch)

        let h2 = await EngineHarness.make()
        defer { Task { await h2.engine.shutdown() } }
        await h2.engine.restorePreservedBotStates(exported)
        await h2.engine.tapOrb() // idle with draft -> starts listening preserving draft
        await h2.clock.settleTasks()
        await h2.engine.tapOrb() // sends existing draft using restored pendingDispatch IDs
        await h2.clock.settleTasks()

        let h2Dispatched = await h2.transport.dispatched
        XCTAssertEqual(h2Dispatched.count, 1)
        XCTAssertEqual(h2Dispatched[0].commandId, firstAttempts[0].commandId)
        XCTAssertEqual(h2Dispatched[0].messageId, firstAttempts[0].messageId)

        // 2. Unpinning the current Action Button default bot retargets to the next pinned bot.
        let unpinnedChief = BotProfile(
            id: EngineHarness.chiefBot.id,
            name: EngineHarness.chiefBot.name,
            threadId: EngineHarness.chiefBot.threadId,
            environmentId: EngineHarness.chiefBot.environmentId,
            voiceId: EngineHarness.chiefBot.voiceId,
            accentHex: EngineHarness.chiefBot.accentHex,
            turnPolicy: EngineHarness.chiefBot.turnPolicy,
            pinned: false
        )
        let h3 = await EngineHarness.make()
        defer { Task { await h3.engine.shutdown() } }
        await h3.engine.updateBots([unpinnedChief, EngineHarness.patientBot, EngineHarness.helperBot])
        await h3.engine.pressActionButton()
        await h3.clock.settleTasks()
        let actionState = await h3.engine.currentState()
        XCTAssertEqual(actionState.activeBot?.id, EngineHarness.patientBot.id)
    }
}

private actor IntegrationWebSocket: WebSocketConnection {
    private var incoming: [Result<String, Error>] = []
    private var waiters: [CheckedContinuation<String, Error>] = []
    private(set) var sentTexts: [String] = []

    func pushIncoming(_ text: String) {
        if !waiters.isEmpty {
            waiters.removeFirst().resume(returning: text)
        } else {
            incoming.append(.success(text))
        }
    }

    func send(text: String) async throws {
        try Task.checkCancellation()
        sentTexts.append(text)
        // Automatically respond with a real Effect RPC `synchronized` chunk when subscribing a thread.
        if let data = text.data(using: .utf8),
           let frame = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           (frame["_tag"] as? String) == "Request",
           (frame["tag"] as? String) == "orchestration.subscribeThread",
           let reqId = frame["id"] as? String {
            pushIncoming("""
            {"_tag":"Chunk","requestId":"\(reqId)","values":[{"kind":"synchronized"}]}
            """)
        }
    }

    func receiveText() async throws -> String {
        if !incoming.isEmpty {
            return try incoming.removeFirst().get()
        }
        return try await withCheckedThrowingContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func close(code: Int, reason: String?) async {
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.resume(throwing: CancellationError())
        }
    }
}

private actor IntegrationWebSocketFactory: WebSocketFactory {
    private var sockets: [IntegrationWebSocket] = []

    var socketCount: Int { sockets.count }
    var latestSocket: IntegrationWebSocket? { sockets.last }

    nonisolated func connect(url: URL) async throws -> any WebSocketConnection {
        try await connect(url: url, headers: [:])
    }

    func connect(url: URL, headers: [String: String]) async throws -> any WebSocketConnection {
        try Task.checkCancellation()
        let ws = IntegrationWebSocket()
        sockets.append(ws)
        return ws
    }
}

private struct RealT3ClientVoiceAdapter: T3VoiceTransport {
    let client: T3WebSocketClient

    var isConnected: Bool {
        get async { await client.isConnected }
    }

    func connect() async throws { try await client.connect() }
    func disconnect() async { await client.disconnect() }
    func reconnectAndResubscribe() async throws { try await client.reconnectAndResubscribe() }
    func subscribeThread(threadId: String, afterSequence: Int?) async throws -> String {
        try await client.subscribeThread(threadId: threadId, afterSequence: afterSequence)
    }
    func waitUntilSynchronized(threadId: String) async throws {
        try await client.waitUntilSynchronized(threadId: threadId)
    }
    func dispatchUserMessage(
        threadId: String,
        text: String,
        commandId: String,
        messageId: String
    ) async throws -> T3DispatchResult {
        try await client.dispatchUserMessage(
            threadId: threadId,
            text: text,
            commandId: commandId,
            messageId: messageId
        )
    }
    func makeEventStream() async -> AsyncStream<T3RunEvent> {
        await client.makeEventStream()
    }
}

private actor SuspendedGatekeeper: TurnEndGatekeeper {
    private let outcome: GatekeeperOutcome
    private var continuation: CheckedContinuation<Void, Never>?

    init(outcome: GatekeeperOutcome) {
        self.outcome = outcome
    }

    var isWaiting: Bool { continuation != nil }

    func resume() {
        if let cont = continuation {
            continuation = nil
            cont.resume()
        }
    }

    func evaluate(
        draftTail: String,
        botLastSentence: String?,
        policy: TurnPolicy,
        afterBargeIn: Bool
    ) async -> GatekeeperOutcome {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                if Task.isCancelled {
                    cont.resume()
                    return
                }
                self.continuation = cont
            }
        } onCancel: {
            Task { await self.resume() }
        }
        return outcome
    }
}

private final class LockedIDRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [(commandId: String, messageId: String)] = []

    func append(commandId: String, messageId: String) {
        lock.withLock { items.append((commandId, messageId)) }
    }

    func snapshot() -> [(commandId: String, messageId: String)] {
        lock.withLock { items }
    }
}

private struct StubReachabilityHTTP: HTTPTransport {
    let handler: @Sendable (URL) async throws -> HTTPResponse

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        try await handler(request.url)
    }
}
