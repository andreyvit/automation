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

    func hasSleeper(dueIn seconds: TimeInterval) -> Bool {
        lock.withLock { sleepers.contains { abs($0.deadline.timeIntervalSince(currentTime) - seconds) < 0.001 } }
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
    var needsEchoProtection = true
    private let lock = NSLock()
    private let recorder: TimelineRecorder
    private var interruption: [Data] = []
    func appendInterruption(_ chunk: Data) { lock.withLock { interruption.append(chunk) } }
    func pendingInterruptionAudio() async -> [Data] { lock.withLock { interruption } }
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

    func startBargeInMonitoring(enabled: Bool, onConfirmed: @escaping @Sendable ([Data]) -> Void) async {
        if enabled { recorder.record("monitor:start") }
    }

    private var monitorStopHook: (@Sendable () async -> Void)?
    func onNextMonitorStop(_ hook: @escaping @Sendable () async -> Void) {
        lock.withLock { monitorStopHook = hook }
    }

    func stopBargeInMonitoring() async {
        let hook = lock.withLock {
            defer { monitorStopHook = nil }
            return monitorStopHook
        }
        await hook?()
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

    private var deferStart = false
    private var deferredStart: (@Sendable () async -> Void)?

    func deferNextStart() { lock.withLock { deferStart = true } }
    func takeStart() -> (@Sendable () async -> Void)? {
        lock.withLock {
            defer { deferredStart = nil }
            return deferredStart
        }
    }

    func playPCM24kStream(_ stream: AsyncThrowingStream<Data, Error>, onStart: @escaping @Sendable () async -> Void) async throws {
        let deferred = lock.withLock {
            guard deferStart else { return false }
            deferStart = false
            deferredStart = onStart
            return true
        }
        if !deferred { await onStart() }
        try await playPCM24kStream(stream)
    }

    func playPCM24kStream(_ stream: AsyncThrowingStream<Data, Error>) async throws {
        recorder.record("ttsPlay:start")
        for try await _ in stream {
            if Task.isCancelled { throw CancellationError() }
        }
        recorder.record("ttsPlay:end")
    }

    func renderedSpeechSeconds() -> Double? { 1.5 }

    func stopPlayback() async {
        // No-op beyond cancellation in fake audio IO.
    }

    func deactivateSession() async {
        lock.withLock { _deactivatedCount += 1 }
        recorder.record("audio:deactivate")
    }
}

private actor FakeScribeSession: ScribeSessionProtocol {
    // A rotated recognizer can receive a fixture event before its consumer task runs.
    private let (events, continuation) = AsyncStream<ScribeEvent>.makeStream()
    private(set) var started = false
    private(set) var stopped = false
    private(set) var commitCount = 0
    var shouldFailStart: Bool
    var autoEmitOnCommit: String? = ""
    var emitCommitAutomatically = true
    private(set) var chunks: [Data] = []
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
        events
    }

    func start() async throws {
        try Task.checkCancellation()
        if shouldFailStart {
            throw URLError(.cannotConnectToHost)
        }
        started = true
        continuation.yield(.connected)
    }

    func sendAudio(_ pcm16kMono: Data) async {
        chunks.append(pcm16kMono)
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

    private var suspendCommit = false
    private var commitGate: CheckedContinuation<Void, Never>?
    func holdCommit() { suspendCommit = true }
    var commitHeld: Bool { commitGate != nil }
    func releaseCommit() {
        commitGate?.resume()
        commitGate = nil
    }

    func commit() async {
        commitCount += 1
        if suspendCommit { await withCheckedContinuation { commitGate = $0 } }
        if emitCommitAutomatically, let text = autoEmitOnCommit {
            continuation.yield(.committed(text))
        }
    }

    func stop() async {
        stopped = true
        continuation.finish()
    }

    func emit(_ event: ScribeEvent) {
        continuation.yield(event)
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

private actor FakeT3Transport: T3VoiceTransport, RoutedVoiceTransport, BotLiveHistorySource, BotQuestionTransport {
    private(set) var answers: [String] = []
    var stale = false
    func closeQuestion() { stale = true }
    func answerQuestion(botId: String, requestId: String, text: String) async throws {
        if stale { throw BotQuestionError.stale }
        answers.append(requestId + ":" + text)
    }
    func question(_ question: BotQuestion?, rows: [VoiceTurn] = []) async {
        await observers[EngineHarness.chiefBot.id]?(.init(turns: rows, newAssistantIds: Set(rows.compactMap(\.canonicalMessageId)), question: question))
    }
    private var observers: [String: @Sendable (BotHistorySnapshot) async -> Void] = [:]
    private(set) var observed: [String] = []
    private var stalled = false
    private(set) var stalledConnections = 0
    private(set) var recoveries = 0
    private var failGET = false
    private var holdGET = false
    private var getGate: CheckedContinuation<Void, Never>?
    private var reportFailure: (@Sendable () async -> Void)?
    func stallHistory(fail: Bool = false, hold: Bool = false) {
        stalled = true
        failGET = fail
        holdGET = hold
    }
    func failLive() async { await reportFailure?() }
    func releaseGET() { getGate?.resume(); getGate = nil }
    func observeHistory(botId: String, onFailure: @escaping @Sendable () async -> Void,
                        _ receive: @escaping @Sendable (BotHistorySnapshot) async -> Void) async {
        observers[botId] = receive
        if stalled {
            stalledConnections += 1
            reportFailure = onFailure
            try? await Task.sleep(for: .seconds(60))
            return
        }
        await receive(.init(turns: (try? await history(botId: botId)) ?? [], newAssistantIds: []))
        observed.append(botId)
    }

    func snapshot(_ turns: [VoiceTurn], fresh: Set<String> = [], baseline: Bool = false, working: Bool? = nil) async {
        guard let botId = turns.first?.botId else { return }
        await observers[botId]?(.init(turns: turns, newAssistantIds: fresh, isBaseline: baseline, working: working))
    }

    var historyCount = 0
    func setHistoryCount(_ count: Int) { historyCount = count }
    func history(botId: String) async throws -> [VoiceTurn] {
        if stalled {
            recoveries += 1
            if failGET { throw URLError(.cannotConnectToHost) }
            if holdGET { await withCheckedContinuation { getGate = $0 } }
        }
        return (0..<historyCount).map { index in
            VoiceTurn(id: "\(botId)-\(index)", role: .assistant, botId: botId,
                      fullText: "Answer \(index)", spokenText: "Answer \(index)", createdAt: .distantPast)
        }
    }

    struct DispatchedMessage: Equatable, Sendable {
        let threadId: String
        let text: String
        let commandId: String
        let messageId: String
    }

    var isConnected: Bool = true
    var shouldFailConnect = false
    var shouldFailDispatch = false
    var photoFailure: (any Error)?
    func failPhotoOnce(_ error: any Error) { photoFailure = error }
    var consumedPhotoFailure: Bool { photoFailure == nil }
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
    private var receiptRun: String?
    func setReceiptRun(_ run: String) { receiptRun = run }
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

    var voiceFailure: (any Error)?
    func failVoice(_ error: (any Error)?) { voiceFailure = error }

    func dispatchVoice(_ item: VoiceOutboxItem, threadId: String) async throws -> T3DispatchResult {
        if let voiceFailure {
            attemptedDispatches.append(DispatchedMessage(threadId: threadId, text: item.wrappedText,
                                                        commandId: item.commandId, messageId: item.messageId))
            throw voiceFailure
        }
        return try await dispatchUserMessage(threadId: threadId, text: item.wrappedText,
                                             commandId: item.commandId, messageId: item.messageId)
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
        return T3DispatchResult(commandId: commandId, messageId: messageId, sequence: dispatched.count, runId: receiptRun)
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

    private var timingWords: [String] = []
    func setTimingWords(_ words: [String]) { timingWords = words }
    func synthesizeReply(text: String, voiceId: String, timing: SpeechTiming) async throws -> AsyncThrowingStream<Data, Error> {
        if !timingWords.isEmpty {
            let chars: [String] = timingWords.map { $0 + " " }
            let ends: [Double] = timingWords.indices.map { 0.25 * Double($0 + 1) }
            let record: [String: Any] = [
                "audio_base64": "AQA=",
                "alignment": [
                    "characters": chars, "character_end_times_seconds": ends
                ]
            ]
            _ = try timing.decode(JSONSerialization.data(withJSONObject: record))
        }
        return try await synthesizeStream(text: text, voiceId: voiceId)
    }

    private var delayFirstPacket = false
    private var delayedStream: AsyncThrowingStream<Data, Error>.Continuation?
    func delayFirstPCM() { delayFirstPacket = true }
    var waitingForFirstPCM: Bool { delayedStream != nil }
    func releaseFirstPCM() {
        delayedStream?.yield(Data([1, 0]))
        delayedStream?.finish()
        delayedStream = nil
        delayFirstPacket = false
    }
    private var hold = false
    func holdPlayback() { hold = true }
    func resumePlayback() { hold = false }

    func synthesizeStream(text: String, voiceId: String) async throws -> AsyncThrowingStream<Data, Error> {
        calls.append(Call(text: text, voiceId: voiceId))
        recorder.record("tts:\(voiceId):\(text)")
        if shouldFail {
            throw failError
        }
        if delayFirstPacket {
            let (stream, output) = AsyncThrowingStream<Data, Error>.makeStream()
            delayedStream = output
            return stream
        }
        if hold { return AsyncThrowingStream { $0.yield(Data([1, 0])) } }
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

private final class ScriptedGatekeeper: TurnEndGatekeeper, VoiceControlClassifier, @unchecked Sendable {
    func voiceControl(_ text: String, bots: [BotProfile]) async -> VoiceCommand? {
        switch text {
        case "Switched reflect.": return .agent("bot-reflect")
        case "Throw away this dictation.": return .discardDictation
        default: return nil
        }
    }
    private let lock = NSLock()
    private var outcome: GatekeeperOutcome
    private var excerpt: String?
    var lastExcerpt: String? { lock.withLock { excerpt } }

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
        lock.withLock { excerpt = botLastSentence; return outcome }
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
        pinned: true, routeId: "RouteA"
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
        draftStore: VoiceDraftStore? = nil,
        outbox: PhotoOutbox? = nil,
        connected: Bool = true,
        historyCount: Int = 0,
        profiles: [BotProfile]? = nil,
        reachabilityStatus: ReachabilityStatus = .online,
        gatekeeperOutcome: GatekeeperOutcome = .wait,
        playbackClassifier: (any PlaybackIntentClassifier)? = nil
    ) async -> EngineHarness {
        let clock = FakeVoiceClock()
        let recorder = TimelineRecorder(clock: clock)
        let audioCues = FakeAudioCueSink(recorder: recorder)
        let audioIO = FakeVoiceAudioIO(recorder: recorder)
        let scribeFactory = FakeScribeFactory()
        let transport = FakeT3Transport()
        await transport.setHistoryCount(historyCount)
        await transport.setConnected(connected)
        let tts = FakeTTSClient(recorder: recorder)
        let reachability = FakeReachabilityProbe(status: reachabilityStatus)
        let gatekeeper = ScriptedGatekeeper(outcome: gatekeeperOutcome)

        let engine = VoiceSessionEngine(
            bots: profiles ?? [chiefBot, patientBot, helperBot],
            initialBotId: initialBotId,
            draftStore: draftStore,
            photoOutbox: outbox ?? .shared, photoScope: outbox == nil ? nil : "test",
            actionButtonDefaultBotId: chiefBot.id,
            clock: clock,
            scribeFactory: scribeFactory,
            transport: transport,
            ttsClient: tts,
            audioCues: audioCues,
            audioIO: audioIO,
            reachabilityProbe: reachability,
            gatekeeper: gatekeeper,
            playbackClassifier: playbackClassifier,
            openLink: { url in recorder.record("open:" + url.absoluteString) }
        )
        await engine.startObservingTransport()
        await clock.waitUntil { await !transport.observed.isEmpty }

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
    private func historyRow(_ id: String, _ text: String, run: String? = "run") -> VoiceTurn {
        VoiceTurn(id: "history-" + id, role: .assistant, botId: EngineHarness.chiefBot.id,
                  fullText: text, spokenText: text, createdAt: .distantPast, runId: run, canonicalMessageId: id)
    }

    private func sendQuestion(_ h: EngineHarness, play: Bool) async throws -> String {
        await h.engine.tapOrb()
        let input = try XCTUnwrap(h.scribeFactory.latestSession)
        await input.emit(.committed("Check flights"))
        await h.clock.waitUntil { await h.engine.currentState().liveDraftText == "Check flights" }
        if play { await h.engine.sendAndStop() } else { await h.engine.tapOrb() }
        let sent = await h.transport.dispatched
        let id = try XCTUnwrap(sent.first?.messageId)
        await h.transport.emit(.working(threadId: EngineHarness.chiefBot.threadId, runId: "run", userMessageId: id))
        await h.clock.waitUntil {
            if case .working("run", _) = await h.engine.currentState().phase { return true }
            return false
        }
        return id
    }

    func testSpeedFollowsAgentAndInheritsLegacyValue() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(13, forKey: "mobile.speakingSpeedTenths")
        AgentSpeed.save(18, for: "chief", defaults: defaults)
        XCTAssertEqual(AgentSpeed.read(for: "other", defaults: defaults), 13)
        AgentSpeed.save(12, for: "other", defaults: defaults)
        XCTAssertEqual(AgentSpeed.read(for: "chief", defaults: defaults), 18)
        XCTAssertEqual(AgentSpeed.read(for: "other", defaults: defaults), 12)
    }

    func testMuteChecksFinalHandoffAndKeepsOrdinaryDrafts() async throws {
        for (partial, final, sends) in [
            ("Please check. Go ahead.", "", true),
            ("Please check", "Please check. Go ahead.", true),
            ("Please check. Go ahead.", "Please check. Go ahead and wait.", false),
            ("I said ‘go ahead’.", "", false),
            ("Should I go ahead?", "", false),
            ("Keep this", "", false)
        ] {
            let h = await EngineHarness.make()
            defer { Task { await h.engine.shutdown() } }
            await h.engine.tapOrb()
            let scribe = try XCTUnwrap(h.scribeFactory.latestSession)
            await scribe.setAutoEmitOnCommit(final)
            await scribe.emit(.partial(partial))
            await h.clock.waitUntil { await h.engine.currentState().liveDraftText == partial }
            await h.engine.turnMicOff()
            await h.clock.waitUntil { h.recorder.snapshot().contains { $0.kind == "earcon:micOff" } }
            await h.clock.advance(by: 2)
            let sent = await h.transport.dispatched
            XCTAssertEqual(sent.count, sends ? 1 : 0, partial)
            XCTAssertEqual(h.recorder.snapshot().filter { $0.kind == "earcon:micOff" }.count, 1)
            let state = await h.engine.currentState()
            XCTAssertTrue(state.isPlayMode)
            XCTAssertFalse(state.isCapturing)
            if !sends { XCTAssertEqual(state.liveDraftText, final.isEmpty ? partial : final) }
        }
    }

    func testTapSendsUnconfirmedSpeechEvenIfClassifierFailed() async throws {
        for words in ["uh yeah", "Failure", "radio"] {
            let h = await EngineHarness.make(playbackClassifier: IntentRecorder())
            defer { Task { await h.engine.shutdown() } }
            await h.engine.tapOrb()
            await h.scribeFactory.latestSession?.emit(.partial(words))
            await h.clock.waitUntil { await h.engine.currentState().hasUnconfirmedSpeech }
            await h.engine.tapOrb()
            let sent = await h.transport.dispatched
            XCTAssertEqual(sent.count, 1)
            XCTAssertTrue(sent.first?.text.hasSuffix(words) == true)
        }
    }

    func testHeadsetPreservesDraftWithoutSending() async throws {
        let h = await EngineHarness.make()
        defer { Task { await h.engine.shutdown() } }
        await h.engine.tapOrb()
        await h.scribeFactory.latestSession?.emit(.partial("Keep this"))
        await h.clock.waitUntil { await h.engine.currentState().liveDraftText == "Keep this" }
        await h.engine.toggleHeadsetMic()
        let muted = await h.engine.currentState()
        XCTAssertTrue(muted.isPlayMode)
        XCTAssertFalse(muted.isCapturing)
        await h.engine.toggleHeadsetMic()
        let resumed = await h.engine.currentState()
        XCTAssertTrue(resumed.isCapturing)
        XCTAssertEqual(resumed.liveDraftText, "Keep this")
        let sent = await h.transport.dispatched
        XCTAssertTrue(sent.isEmpty)
        await h.engine.stopSession()
        await h.engine.toggleHeadsetMic()
        let stopped = await h.engine.currentState()
        XCTAssertFalse(stopped.isCapturing)
    }

    func testStopParksQueueAndSkipAllLeavesFutureSpeechEnabled() async throws {
        for play in [true, false] {
            let h = await EngineHarness.make()
            defer { Task { await h.engine.shutdown() } }
            if play { await h.engine.startPlayMode() } else { await h.engine.tapOrb() }
            let rows = [historyRow("a","First"), historyRow("b","Second"), historyRow("c","Third")]
            await h.transport.snapshot(rows, fresh: ["a","b","c"])
            await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 0.12) }
            await h.clock.advance(by: 0.12)
            await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 0.12) }
            await h.engine.stopSession()
            await h.clock.advance(by: 1)
            if play { await h.engine.startPlayMode() } else { await h.engine.tapOrb() }
            await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 0.12) }
            await h.clock.advance(by: 0.12)
            await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 0.12) }
            await h.engine.skipAllReplies(botID: EngineHarness.chiefBot.id)
            await h.transport.snapshot(rows + [historyRow("d","Later")], fresh: ["d"])
            await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 0.12) }
            await h.clock.advance(by: 0.12)
            await h.clock.waitUntil { h.recorder.snapshot().filter { $0.kind == "ttsPlay:start" }.count == 3 }
            let state = await h.engine.currentState()
            XCTAssertEqual(state.lastSpokenTurnID, "history-d")
            XCTAssertEqual(state.isPlayMode, play)
        }
    }

    func testWorkingTicksAfterProgressAndDelegatedWork() async throws {
        for play in [true, false] {
            let h = await EngineHarness.make()
            defer { Task { await h.engine.shutdown() } }
            let owner = try await sendQuestion(h, play: play)
            let thread = EngineHarness.chiefBot.threadId
            let rows = [historyRow("a", "Checking")]
            await h.transport.snapshot(rows, working: true)
            await h.transport.emit(.commentary(threadId: thread, runId: "run", userMessageId: owner, messageId: "a", text: "Checking"))
            await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 0.12) }
            await h.clock.advance(by: 0.12)
            await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 5) }
            await h.clock.advance(by: 5)
            await h.clock.waitUntil { h.recorder.snapshot().contains { $0.kind == "softTick" } }
            await h.transport.emit(.completed(threadId: thread, runId: "run", userMessageId: owner, answerText: "Delegated", messageId: "b"))
            await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 0.12) }
            await h.clock.advance(by: 0.12)
            await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 5) }
            await h.clock.advance(by: 5)
            await h.clock.waitUntil { h.recorder.snapshot().filter { $0.kind == "softTick" }.count == 2 }
            await h.transport.snapshot(rows, working: false)
            await h.clock.advance(by: 10)
            XCTAssertEqual(h.recorder.snapshot().filter { $0.kind == "softTick" }.count, 2)
        }
    }

    func testAcceptedUpdateSurvivesSteerWithoutReplayingOldEventsOrFinals() async throws {
        for order in ["draft", "preparing", "historyFirst", "lostAck"] {
            let h = await EngineHarness.make()
            defer { Task { await h.engine.shutdown() } }
            let old = try await sendQuestion(h, play: false)
            let thread = EngineHarness.chiefBot.threadId
            let scribe = try XCTUnwrap(h.scribeFactory.latestSession)
            let row = historyRow("abc", "Important progress")
            let progress = T3RunEvent.commentary(threadId: thread, runId: "run", userMessageId: old,
                                                messageId: "abc", text: row.fullText)
            if order == "preparing" {
                await h.transport.emit(progress)
                await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 0.12) }
            }
            await scribe.emit(.partial("One more thing"))
            await h.clock.waitUntil { await h.engine.currentState().liveDraftText == "One more thing" }
            if order == "historyFirst" { await h.transport.snapshot([row], fresh: ["abc"]) }
            if order != "preparing" { await h.transport.emit(progress) }
            // The next callback is a barrier even if history already showed the first row.
            await h.transport.emit(.commentary(threadId: thread, runId: "run", userMessageId: old,
                                               messageId: "marked", text: "▶ Disposable"))
            await h.clock.waitUntil { await h.engine.currentState().currentSessionTurns.last?.canonicalMessageId == "marked" }

            // Phone trace: an update arrived during dictation, 11.800 s before
            // acceptance of a steer. Its final followed 3.877 s after acceptance.
            await h.clock.advance(by: 11.800)
            XCTAssertFalse(h.recorder.snapshot().contains { $0.kind == "ttsPlay:start" })
            await h.transport.setReceiptRun("run")
            if order == "lostAck" {
                await h.transport.setShouldFailDispatch(true)
                await h.transport.setPreAckHook { msg in
                    await h.transport.emit(.working(threadId: thread, runId: "run", userMessageId: msg.messageId))
                    await h.clock.waitUntil { await h.engine.currentState().lastAcceptedMessageID == msg.messageId }
                }
            }
            await h.engine.tapOrb()
            let sent = await h.transport.attemptedDispatches
            let new = try XCTUnwrap(sent.last?.messageId)
            XCTAssertEqual(sent.count, 2)
            XCTAssertTrue(sent.last?.text.contains("has not heard") == true)
            await h.transport.emit(.working(threadId: thread, runId: "run", userMessageId: new))
            await h.transport.emit(.commentary(threadId: thread, runId: "run", userMessageId: new,
                                               messageId: "abc", text: row.fullText))
            await h.transport.emit(.commentary(threadId: thread, runId: "run", userMessageId: old,
                                               messageId: "stale", text: "Old callback"))
            await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 0.12) }
            await h.clock.advance(by: 0.12)
            await h.clock.waitUntil { h.recorder.snapshot().contains { $0.kind == "ttsPlay:end" } }
            let played = await h.engine.currentState()
            XCTAssertEqual(played.lastSpokenTurnID, played.currentSessionTurns.first { $0.canonicalMessageId == "abc" }?.id, order)
            XCTAssertFalse(played.currentSessionTurns.contains { $0.canonicalMessageId == "stale" })
            await h.clock.advance(by: 3.757)
            let final = T3RunEvent.completed(threadId: thread, runId: "run", userMessageId: new,
                                             answerText: "Final", messageId: "fin")
            await h.transport.emit(final)
            await h.transport.emit(final)
            await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 0.12) }
            await h.clock.advance(by: 0.12)
            await h.clock.waitUntil { h.recorder.snapshot().filter { $0.kind == "ttsPlay:end" }.count == 2 }
            let calls = await h.tts.calls
            XCTAssertEqual(calls.suffix(2).map(\.text), [row.fullText, "Final"], order)
            XCTAssertEqual(h.recorder.snapshot().filter { $0.kind == "ttsPlay:start" }.count, 2)
        }
    }

    func testUnstartedUpdateResumesAfterRouteLossOrStopInSameChat() async throws {
        for action in ["route", "stop", "switch", "tap"] {
            let h = await EngineHarness.make()
            defer { Task { await h.engine.shutdown() } }
            let owner = try await sendQuestion(h, play: false)
            await h.tts.holdPlayback()
            h.audioIO.deferNextStart()
            await h.transport.emit(.commentary(threadId: EngineHarness.chiefBot.threadId, runId: "run",
                                               userMessageId: owner, messageId: "p", text: "Important progress"))
            await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 0.12) }
            await h.clock.advance(by: 0.12)
            await h.clock.waitUntil { h.recorder.snapshot().contains { $0.kind == "ttsPlay:start" } }
            let staleStart = try XCTUnwrap(h.audioIO.takeStart())
            await h.tts.resumePlayback()
            switch action {
            case "route":
                await h.engine.handleAudioRouteDisconnected()
                await h.engine.tapOrb()
            case "stop":
                await h.engine.stopSession()
                await h.engine.tapOrb()
            case "switch":
                await h.engine.selectBot(id: EngineHarness.patientBot.id)
                await h.engine.selectBot(id: EngineHarness.chiefBot.id)
            default:
                await h.engine.tapOrb()
            }
            await staleStart()
            let state = await h.engine.currentState()
            XCTAssertNil(state.playingTurnID)
            XCTAssertNil(state.lastSpokenTurnID)
            if action == "route" || action == "stop" {
                await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 0.12) }
                await h.clock.advance(by: 0.12)
                await h.clock.waitUntil { await h.engine.currentState().lastSpokenTurnID != nil }
            } else {
                await h.clock.advance(by: 1)
            }
            let calls = await h.tts.calls
            XCTAssertEqual(calls.filter { $0.text == "Important progress" }.count, action == "route" || action == "stop" ? 2 : 1, action)
        }
    }

    func testMarkedProgressDuringDictationStaysSilentAcrossHistoryAndReplaysCleanly() async throws {
        let h = await EngineHarness.make()
        defer { Task { await h.engine.shutdown() } }
        let owner = try await sendQuestion(h, play: false)
        let draft = "▶ My words"
        await h.scribeFactory.latestSession?.emit(.partial(draft))
        await h.clock.waitUntil { await h.engine.currentState().liveDraftText == draft }
        let row = historyRow("p", "▶️ Checking")
        let start = h.recorder.snapshot().count
        await h.transport.snapshot([row], fresh: ["p"])
        await h.engine.discardCurrentDictation()
        await h.transport.emit(.commentary(threadId: EngineHarness.chiefBot.threadId, runId: "run",
                                           userMessageId: owner, messageId: "p", text: row.fullText))
        await h.transport.emit(.commentary(threadId: EngineHarness.chiefBot.threadId, runId: "run",
                                           userMessageId: owner, messageId: "screen", text: "▶ https://example.org"))
        await h.clock.waitUntil { await h.engine.currentState().currentSessionTurns.contains { $0.canonicalMessageId == "screen" } }
        await h.transport.snapshot([row], fresh: ["p"])
        await h.clock.advance(by: 1)
        let state = await h.engine.currentState()
        XCTAssertEqual(state.currentSessionTurns.filter { $0.fullText == row.fullText }.count, 1)
        XCTAssertFalse(h.recorder.snapshot().dropFirst(start).contains { $0.kind == "earcon:preSpeechBeep" })
        await h.engine.replayTurn(id: row.id)
        await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 0.12) }
        let calls = await h.tts.calls
        XCTAssertEqual(calls.map(\.text), ["Checking"])
    }

    func testMarkedProgressNeverStacksBehindDraftOrOnset() async throws {
        for draft in [false, true] {
            let h = await EngineHarness.make()
            defer { Task { await h.engine.shutdown() } }
            let owner = try await sendQuestion(h, play: false)
            if draft {
                await h.scribeFactory.latestSession?.emit(.partial("▶ My words"))
                await h.clock.waitUntil { await h.engine.currentState().liveDraftText == "▶ My words" }
            } else {
                await h.engine.handleLocalSpeechOnset()
                await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 0.9) }
            }
            for (i, text) in ["▶ One", "▶︎\tTwo", "Essential"].enumerated() {
                await h.transport.emit(.commentary(threadId: EngineHarness.chiefBot.threadId, runId: "run",
                                                   userMessageId: owner, messageId: "p\(i)", text: text))
            }
            await h.clock.waitUntil { await h.engine.currentState().currentSessionTurns.last?.fullText == "Essential" }
            let state = await h.engine.currentState()
            XCTAssertEqual(state.liveDraftText, draft ? "▶ My words" : "")
            XCTAssertFalse(h.recorder.snapshot().contains { $0.kind == "earcon:preSpeechBeep" })
            if draft { await h.engine.discardCurrentDictation() } else { await h.clock.advance(by: 1) }
            await h.clock.waitUntil { await !h.tts.calls.isEmpty }
            let calls = await h.tts.calls
            XCTAssertEqual(calls.map(\.text), ["Essential"])
        }
    }

    func testMarkedAudioAlreadyPlayingIsNotInterruptedByResult() async throws {
        let h = await EngineHarness.make()
        defer { Task { await h.engine.shutdown() } }
        let owner = try await sendQuestion(h, play: true)
        await h.tts.holdPlayback()
        let thread = EngineHarness.chiefBot.threadId
        await h.transport.emit(.commentary(threadId: thread, runId: "run", userMessageId: owner,
                                           messageId: "a", text: "▶ Speaking"))
        await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 0.12) }
        await h.clock.advance(by: 0.12)
        await h.clock.waitUntil { h.recorder.snapshot().contains { $0.kind == "ttsPlay:start" } }
        let before = await h.engine.currentState()
        await h.transport.emit(.completed(threadId: thread, runId: "run", userMessageId: owner,
                                           answerText: "Final", messageId: "result"))
        await h.clock.waitUntil { await !h.engine.currentState().isBusy }
        await h.clock.advance(by: 1)
        let after = await h.engine.currentState()
        XCTAssertEqual(before.phase, after.phase)
        let calls = await h.tts.calls
        XCTAssertEqual(calls.map(\.text), ["Speaking"])
    }

    func testMarkedProgressSupersededDuringPreparationBeforeFinal() async throws {
        for play in [true, false] {
            let h = await EngineHarness.make()
            defer { Task { await h.engine.shutdown() } }
            let owner = try await sendQuestion(h, play: play)
            let thread = EngineHarness.chiefBot.threadId
            for (index, text) in ["▶ First", "▶️ Second"].enumerated() {
                await h.transport.emit(.commentary(threadId: thread, runId: "run", userMessageId: owner,
                                                   messageId: "m\(index)", text: text))
                await h.clock.waitUntil { await h.tts.calls.count == index + 1 }
            }
            await h.transport.emit(.completed(threadId: thread, runId: "run", userMessageId: owner,
                                               answerText: "Final", messageId: "final"))
            await h.clock.waitUntil { await h.tts.calls.count == 3 }
            await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 0.12) }
            await h.clock.advance(by: 0.2)
            await h.clock.waitUntil { h.recorder.snapshot().contains { $0.kind == "ttsPlay:start" } }
            let calls = await h.tts.calls
            XCTAssertEqual(calls.map(\.text), ["First", "Second", "Final"])
            XCTAssertEqual(h.recorder.snapshot().filter { $0.kind == "ttsPlay:start" }.count, 1)
        }
    }

    func testMarkedHistorySupersedesOnlyKnownSameRunAndPreservesLiteralTriangles() async throws {
        let h = await EngineHarness.make()
        defer { Task { await h.engine.shutdown() } }
        await h.engine.startPlayMode()
        let rows = [historyRow("a", "▶ Old"), historyRow("b", "▶︎ Other", run: "other"),
                    historyRow("c", "▶"), historyRow("d", "▶literal"), historyRow("e", "Press ▶ now"),
                    historyRow("f", "▶ Unattributed", run: nil), historyRow("g", "Another", run: nil)]
        await h.transport.snapshot(rows, fresh: ["a", "b", "c", "d", "e", "f", "g"])
        await h.transport.snapshot(rows, fresh: ["a", "b", "c", "d", "e", "f", "g"])
        for _ in 0..<6 {
            await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 0.12) }
            await h.clock.advance(by: 0.12)
        }
        await h.clock.waitUntil { await h.engine.currentState().phase == .idle }
        let calls = await h.tts.calls
        XCTAssertEqual(calls.map(\.text), ["Other", "▶", "▶literal", "Press ▶ now", "Unattributed", "Another"])
        XCTAssertEqual(h.recorder.snapshot().filter { $0.kind == "earcon:preSpeechBeep" }.count, 6)
    }

    func testQueuedSpeechKeepsOneAudioSessionAndArrivalOrderThroughFinal() async throws {
        for play in [false, true] {
            let h = await EngineHarness.make()
            defer { Task { await h.engine.shutdown() } }
            let owner = try await sendQuestion(h, play: play)
            let thread = EngineHarness.chiefBot.threadId
            let initialSessions = h.scribeFactory.sessionCount
            let start = h.recorder.snapshot().count
            let states = await h.engine.makeStateStream()
            for (index, text) in ["First", "<screen_only>Table</screen_only>", "https://example.org", "Second"].enumerated() {
                await h.transport.emit(.commentary(threadId: thread, runId: "run", userMessageId: owner,
                                                   messageId: "p\(index)", text: text))
            }
            await h.transport.emit(.completed(threadId: thread, runId: "run", userMessageId: owner,
                                               answerText: "Final", messageId: "final"))
            await h.clock.waitUntil { await !h.engine.currentState().isBusy }
            for index in 0..<3 {
                await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 0.12) }
                let during = await h.engine.currentState()
                guard case .speaking = during.phase else { return XCTFail("Ended before message \(index)") }
                XCTAssertEqual(during.isPlayMode, play)
                XCTAssertEqual(h.scribeFactory.sessionCount, initialSessions)
                let events = h.recorder.snapshot().dropFirst(start).map(\.kind)
                XCTAssertFalse(events.contains("mic:start"))
                XCTAssertFalse(events.contains("earcon:ready"))
                XCTAssertFalse(events.contains("audio:deactivate"))
                XCTAssertEqual(events.filter { $0 == "earcon:preSpeechBeep" }.count, index + 1)
                await h.clock.advance(by: 0.12)
            }
            await h.clock.waitUntil {
                let events = h.recorder.snapshot().dropFirst(start).map(\.kind)
                return events.contains(play ? "audio:deactivate" : "earcon:ready")
            }
            let events = h.recorder.snapshot().dropFirst(start).map(\.kind)
            XCTAssertEqual(events.filter { $0 == "ttsPlay:start" }.count, 3)
            XCTAssertEqual(events.filter { $0 == "earcon:preSpeechBeep" }.count, 3)
            XCTAssertEqual(events.filter { $0 == "earcon:ready" }.count, play ? 0 : 1)
            XCTAssertEqual(events.filter { $0 == "mic:start" }.count, play ? 0 : 1)
            XCTAssertEqual(events.filter { $0 == "monitor:start" }.count, play ? 0 : 1)
            XCTAssertEqual(h.scribeFactory.sessionCount, initialSessions + (play ? 0 : 1))
            let calls = await h.tts.calls
            XCTAssertEqual(calls.map(\.text), ["First", "Second", "Final"])
            var speakingIDs: [String] = []
            for await state in states {
                if case .speaking(let id) = state.phase {
                    if speakingIDs.last != id { speakingIDs.append(id) }
                } else if !speakingIDs.isEmpty { break }
            }
            XCTAssertEqual(speakingIDs.count, 3, "No transient idle, listening or working phase")
        }
    }

    func testInterruptBetweenQueuedMessagesRestartsCaptureOnlyOnRequest() async throws {
        for action in ["voice", "tap", "stop", "background", "disconnect"] {
            let h = await EngineHarness.make()
            defer { Task { await h.engine.shutdown() } }
            if action == "background" { await h.engine.startPlayMode() } else { await h.engine.tapOrb() }
            let rows = [historyRow("one", "First"), historyRow("two", "Second"), historyRow("three", "Third")]
            await h.transport.snapshot(rows, fresh: ["one", "two", "three"])
            await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 0.12) }
            await h.clock.advance(by: 0.12)
            await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 0.12) }
            switch action {
            case "tap": await h.engine.tapOrb()
            case "voice": await h.engine.handleBargeInSpeechConfirmed(bufferedPCM: [Data([1, 0])])
            case "stop": await h.engine.stopSession()
            case "background": await h.engine.setForeground(false)
            default: await h.engine.handleAudioRouteDisconnected()
            }
            await h.clock.advance(by: 1)
            let state = await h.engine.currentState()
            XCTAssertEqual(state.isCapturing, action == "voice" || action == "tap", action)
            XCTAssertEqual(h.recorder.snapshot().filter { $0.kind == "ttsPlay:start" }.count, 1, action)
        }
    }

    func testScreenOnlyFinalKeepsChatWithoutPlaybackOrReadyChirp() async throws {
        for play in [true, false] {
            let h = await EngineHarness.make()
            defer { Task { await h.engine.shutdown() } }
            let owner = try await sendQuestion(h, play: play)
            let start = h.recorder.snapshot().count
            await h.transport.emit(.completed(threadId: EngineHarness.chiefBot.threadId, runId: "run",
                                               userMessageId: owner, answerText: "<screen_only>Table</screen_only>"))
            await h.clock.waitUntil { await !h.engine.currentState().isBusy }
            await h.clock.advance(by: 1)
            let state = await h.engine.currentState()
            XCTAssertEqual(state.currentSessionTurns.last?.fullText, "Table")
            XCTAssertNil(state.replayID)
            XCTAssertEqual(state.phase, play ? .idle : .listening(hasDraft: false))
            XCTAssertFalse(h.recorder.snapshot().dropFirst(start).contains {
                ["earcon:ready", "earcon:preSpeechBeep", "mic:start", "ttsPlay:start"].contains($0.kind)
            })
        }
    }

    func testReplyArrivingDuringAudioCleanupJoinsBatch() async throws {
        let h = await EngineHarness.make()
        defer { Task { await h.engine.shutdown() } }
        await h.engine.tapOrb()
        let first = historyRow("one", "First")
        let next = historyRow("two", "Second")
        await h.transport.snapshot([first], fresh: ["one"])
        await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 0.12) }
        h.audioIO.onNextMonitorStop {
            await h.transport.snapshot([first, next], fresh: ["two"])
        }
        await h.clock.advance(by: 0.12)
        await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 0.12) }
        XCTAssertEqual(h.scribeFactory.sessionCount, 1)
        await h.clock.advance(by: 0.12)
        await h.clock.waitUntil { await h.engine.currentState().isCapturing }
        XCTAssertEqual(h.scribeFactory.sessionCount, 2)
        let calls = await h.tts.calls
        XCTAssertEqual(calls.map(\.text), ["First", "Second"])
    }

    func testFollowUpPreservesUnmarkedUpdateButSupersedesHeldFinal() async throws {
        let h = await EngineHarness.make()
        defer { Task { await h.engine.shutdown() } }
        let owner = try await sendQuestion(h, play: false)
        let thread = EngineHarness.chiefBot.threadId
        await h.scribeFactory.latestSession?.emit(.partial("Also hotels"))
        await h.clock.waitUntil { await h.engine.currentState().liveDraftText == "Also hotels" }
        await h.transport.emit(.commentary(threadId: thread, runId: "run", userMessageId: owner,
                                           messageId: "p", text: "Checking"))
        await h.transport.emit(.completed(threadId: thread, runId: "run", userMessageId: owner,
                                           answerText: "Old answer", messageId: "f"))
        await h.clock.waitUntil { await !h.engine.currentState().isBusy }
        await h.engine.tapOrb()
        await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 0.12) }
        await h.clock.advance(by: 1)
        let calls = await h.tts.calls
        XCTAssertEqual(calls.map(\.text), ["Checking"])
        let state = await h.engine.currentState()
        XCTAssertEqual(state.currentSessionTurns.map(\.fullText), ["Check flights", "Checking", "Old answer", "Also hotels"])
    }

    func testQuestionWaitsForPlaybackAndQuietThenHoldsLaterSpeechUntilFreeformAnswer() async throws {
        let h = await EngineHarness.make(playbackClassifier: IntentRecorder())
        defer { Task { await h.engine.shutdown() } }
        let question = BotQuestion(requestId: "one", text: "Where?")
        await h.engine.startPlayMode()
        let first = historyRow("first", "First")
        await h.transport.question(question, rows: [first])
        await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 0.12) }
        await h.clock.advance(by: 0.12)
        await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 1) }
        await h.clock.advance(by: 0.9)
        let before = await h.engine.currentState()
        XCTAssertNil(before.question)
        await h.clock.advance(by: 0.1001)
        await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 0.12) }
        let later = historyRow("next", "Next")
        await h.transport.question(question, rows: [first, later])
        await h.clock.advance(by: 0.2)
        await h.clock.waitUntil { await h.engine.currentState().phase == .idle }
        let state = await h.engine.currentState()
        XCTAssertEqual(state.question, question)
        XCTAssertEqual(state.currentSessionTurns.map(\.fullText), ["First", "Next"])
        let priorCalls = await h.tts.calls
        XCTAssertEqual(priorCalls.map(\.text), ["First", "Where?"])
        await h.engine.turnMicOn()
        let scribe = try XCTUnwrap(h.scribeFactory.latestSession)
        await scribe.emit(.committed("uh yeah"))
        await h.clock.waitUntil { await h.engine.currentState().liveDraftText == "uh yeah" }
        await h.engine.tapOrb()
        await h.clock.waitUntil { await h.tts.calls.count == 3 }
        let answers = await h.transport.answers
        let sends = await h.transport.dispatched
        XCTAssertEqual(answers, ["one:uh yeah"])
        XCTAssertTrue(sends.isEmpty)
        let after = await h.engine.currentState()
        XCTAssertNil(after.question)
        XCTAssertEqual(after.liveDraftText, "")
        let calls = await h.tts.calls
        XCTAssertEqual(calls.map(\.text), ["First", "Where?", "Next"])
    }

    func testQuestionWaitsForDraftAndReadsOnceDuringBackgroundListening() async throws {
        let h = await EngineHarness.make()
        defer { Task { await h.engine.shutdown() } }
        await h.engine.tapOrb()
        let scribe = try XCTUnwrap(h.scribeFactory.latestSession)
        await scribe.emit(.committed("Earlier draft"))
        await h.clock.waitUntil { await h.engine.currentState().liveDraftText == "Earlier draft" }
        await h.engine.setForeground(false)
        let question = BotQuestion(requestId: "one", text: "What now? [details](https://example.org)")
        await h.transport.question(question)
        await h.clock.advance(by: 1.5)
        let before = await h.engine.currentState()
        XCTAssertNil(before.question)
        await h.engine.discardCurrentDictation()
        await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 1) }
        await h.clock.advance(by: 1)
        await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 0.12) }
        await h.clock.advance(by: 0.2)
        await h.clock.waitUntil { await h.engine.currentState().isCapturing }
        await h.transport.question(question)
        await h.clock.advance(by: 2)
        let after = await h.engine.currentState()
        XCTAssertEqual(after.question, question)
        XCTAssertNil(after.lastSpokenTurnID)
        let calls = await h.tts.calls
        XCTAssertEqual(calls.map(\.text), ["What now?"])
    }

    func testRestoredAnswerNeverSteersOrAnswersReplacement() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = VoiceDraftStore(directory: folder, server: "test", installation: "one")
        try store.save("Tomorrow", for: EngineHarness.chiefBot, requestId: "old")
        let h = await EngineHarness.make(draftStore: store)
        defer { Task { await h.engine.shutdown() } }
        await h.engine.tapOrb()
        await h.transport.question(.init(requestId: "new", text: "Where?"))
        await h.transport.closeQuestion()
        await h.engine.tapOrb()
        let state = await h.engine.currentState()
        XCTAssertNil(state.question)
        XCTAssertEqual(state.liveDraftText, "Tomorrow")
        XCTAssertTrue(state.activeError?.contains("Question closed") == true)
        XCTAssertEqual(try store.loadDraft(EngineHarness.chiefBot).requestId, "old")
        let sends = await h.transport.dispatched
        XCTAssertTrue(sends.isEmpty)
    }

    func testPlayHistoryStopBackgroundAndReplay() async throws {
        let h = await EngineHarness.make()
        defer { Task { await h.engine.shutdown() } }
        let old = historyRow("old", "Baseline")
        let progress = historyRow("progress", "Independent progress")
        let later = historyRow("later", "Later")
        await h.transport.snapshot([old])
        await h.engine.startPlayMode()
        await h.transport.snapshot([old, progress], fresh: ["progress"])
        await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 0.12) }
        await h.engine.longPressOrb()
        await h.clock.advance(by: 0.2)
        await h.clock.waitUntil { await h.engine.currentState().phase == .idle }
        await h.engine.replayTurn(id: progress.id)
        await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 0.12) }
        await h.clock.advance(by: 0.2)
        await h.clock.waitUntil { await h.engine.currentState().phase == .idle }
        await h.engine.setForeground(false)
        await h.transport.snapshot([later], fresh: ["later"])
        await h.engine.setForeground(true)
        await h.clock.waitUntil { await h.transport.observed.count == 2 }
        await h.transport.snapshot([old, progress, later])
        let fresh = historyRow("new", "New")
        await h.transport.snapshot([old, progress, later, fresh], fresh: ["new"])
        await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 0.12) }
        let playing = await h.engine.currentState()
        XCTAssertTrue(playing.isPlayMode)
        XCTAssertFalse(playing.isCapturing)
        await h.engine.stopSession()
        await h.transport.snapshot([historyRow("stopped", "Stopped")], fresh: ["stopped"])
        await h.clock.advance(by: 6)
        let stopped = await h.engine.currentState()
        XCTAssertFalse(stopped.isPlayMode)
        XCTAssertEqual(stopped.currentSessionTurns.map(\.fullText), ["Stopped"])
        let calls = await h.tts.calls
        XCTAssertEqual(calls.map(\.text), ["Independent progress", "Independent progress", "New"])
    }

    func testCombinedOwnedFinalAndLaterIndependentMessageInEitherOrder() async throws {
        for historyFirst in [true, false] {
            let h = await EngineHarness.make()
            defer { Task { await h.engine.shutdown() } }
            let owner = try await sendQuestion(h, play: true)
            let rows = [historyRow("p", "Progress"), historyRow("a", "One"),
                        historyRow("b", "Two"), historyRow("c", "Later")]
            let thread = EngineHarness.chiefBot.threadId
            if historyFirst { await h.transport.snapshot(rows, fresh: ["p", "a", "b", "c"]) }
            let event = T3RunEvent.commentary(threadId: thread, runId: "run", userMessageId: owner,
                                              messageId: "p", text: "Progress")
            await h.transport.emit(event)
            await h.transport.emit(event)
            await h.transport.emit(.completed(threadId: thread, runId: "run", userMessageId: owner,
                                               answerText: "One Two", messageId: "b"))
            await h.clock.waitUntil { await !h.engine.currentState().isBusy }
            if !historyFirst { await h.transport.snapshot(rows, fresh: ["p", "a", "b", "c"]) }
            for _ in 0..<3 {
                await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 0.12) }
                await h.clock.advance(by: 0.12)
            }
            let calls = await h.tts.calls
            XCTAssertEqual(calls.map(\.text), ["Progress", "One Two", "Later"])
            let state = await h.engine.currentState()
            XCTAssertEqual(state.currentSessionTurns.filter { $0.role == .assistant }.map(\.fullText), rows.map(\.fullText))
            XCTAssertTrue(state.isPlayMode)
        }
    }

    func testSwitchDuringDispatchMarksProgressSilentlyAndSignalsFinalOnce() async throws {
        let h = await EngineHarness.make()
        defer { Task { await h.engine.shutdown() } }
        await h.engine.tapOrb()
        await h.scribeFactory.latestSession?.emit(.partial("Hello"))
        await h.clock.waitUntil { await h.engine.currentState().liveDraftText == "Hello" }
        await h.transport.setSuspendDispatch(true)
        let send = Task { await h.engine.sendAndStop() }
        await h.clock.waitUntil { await h.transport.isDispatchSuspended }
        let attempted = await h.transport.attemptedDispatches
        let msg = try XCTUnwrap(attempted.first)
        await h.engine.selectBot(id: EngineHarness.patientBot.id)
        await h.transport.emit(.working(threadId: msg.threadId, runId: "r", userMessageId: msg.messageId))
        await h.transport.emit(.commentary(threadId: msg.threadId, runId: "r", userMessageId: msg.messageId,
                                           messageId: "p", text: "Checking"))
        await h.clock.waitUntil { await h.engine.currentState().bots.first?.hasUnreadReply == true }
        XCTAssertFalse(h.recorder.snapshot().contains { $0.kind == "earcon:otherChatReply" })
        await h.transport.releaseSuspendedDispatch()
        await send.value
        for _ in 0..<2 {
            await h.transport.emit(.completed(threadId: msg.threadId, runId: "r", userMessageId: msg.messageId,
                                                answerText: "Done", messageId: "f"))
        }
        await h.clock.waitUntil { h.recorder.snapshot().contains { $0.kind == "earcon:otherChatReply" } }
        let state = await h.engine.currentState()
        XCTAssertTrue(state.isPlayMode)
        XCTAssertFalse(state.isCapturing)
        await h.engine.stopSession()
        await h.engine.selectBot(id: EngineHarness.chiefBot.id)
        let selected = await h.engine.currentState()
        XCTAssertFalse(selected.bots.first!.hasUnreadReply)
        XCTAssertEqual(h.recorder.snapshot().filter { $0.kind == "earcon:otherChatReply" }.count, 1)
    }

    func testTransientNoiseDoesNotDropCommentary() async throws {
        for noise in ["uh yeah", "radio", "Failure", "retract"] {
            let intent = IntentRecorder()
            let h = await EngineHarness.make(playbackClassifier: noise == "retract" ? nil : intent)
            defer { Task { await h.engine.shutdown() } }
            let owner = try await sendQuestion(h, play: false)
            let scribe = try XCTUnwrap(h.scribeFactory.latestSession)
            await h.engine.handleLocalSpeechOnset()
            await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 0.9) }
            await h.clock.advance(by: 0.478)
            await h.transport.emit(.commentary(threadId: EngineHarness.chiefBot.threadId, runId: "run",
                                              userMessageId: owner, messageId: "p", text: "Checking"))
            await h.clock.waitUntil { await h.engine.currentState().currentSessionTurns.count == 2 }
            await h.clock.advance(by: 0.005)
            await h.engine.handleLocalSpeechOnset()
            await h.clock.advance(by: 0.123)
            await scribe.emit(.partial(noise))
            if noise == "retract" {
                await h.clock.waitUntil { await h.engine.currentState().liveDraftText == noise }
                await scribe.emit(.partial(""))
            } else {
                await h.clock.waitUntil { await intent.starts.last == noise }
                await h.clock.advance(by: 0.5)
                if noise != "radio" {
                    XCTAssertFalse(h.recorder.snapshot().contains { $0.kind == "tts:voice-chief:Checking" })
                    await h.clock.advance(by: 1.5)
                }
            }
            await h.clock.waitUntil { h.recorder.snapshot().contains { $0.kind == "tts:voice-chief:Checking" } }
        }
    }

    func testEmptyTapsKeepListeningAndHoldPauses() async throws {
        let h = await EngineHarness.make()
        defer { Task { await h.engine.shutdown() } }
        await h.engine.tapOrb()
        await h.engine.tapOrb()
        let listening = await h.engine.currentState()
        XCTAssertTrue(listening.isCapturing)
        XCTAssertTrue(listening.currentSessionTurns.isEmpty)
        await h.engine.longPressOrb()
        let paused = await h.engine.currentState()
        XCTAssertEqual(paused.phase, .paused(hasDraft: false, undoDiscardDeadline: nil))
        XCTAssertFalse(paused.isCapturing)
    }

    func testSwitchPublishesBeforeAnnouncementCompletes() async throws {
        let h = await EngineHarness.make()
        defer { Task { await h.engine.shutdown() } }
        await h.engine.tapOrb()
        await h.scribeFactory.latestSession?.emit(.partial("Park this"))
        await h.clock.waitUntil { await h.engine.currentState().liveDraftText == "Park this" }
        await h.tts.delayFirstPCM()
        let stream = await h.engine.makeStateStream()
        let switcher = Task { await h.engine.selectBot(id: EngineHarness.patientBot.id) }
        await h.clock.waitUntil { await h.tts.waitingForFirstPCM }
        let selected = await stream.first { $0.activeBot?.id == EngineHarness.patientBot.id }
        XCTAssertEqual(selected?.liveDraftText, "")
        XCTAssertEqual(selected?.isCapturing, false)
        XCTAssertEqual(selected?.phase, .listening(hasDraft: false))
        await h.tts.releaseFirstPCM()
        await switcher.value
    }

    func testDelayedFreshMarkerAndSilentReconnect() async throws {
        let h = await EngineHarness.make()
        defer { Task { await h.engine.shutdown() } }
        await h.engine.startPlayMode()
        let a = historyRow("a", "Baseline")
        let b = historyRow("b", "Progress")
        let c = historyRow("c", "Catchup")
        await h.transport.snapshot([a], baseline: true)
        await h.transport.snapshot([a, b])
        await h.transport.snapshot([a, b], fresh: ["a", "b"])
        await h.transport.snapshot([a, b], fresh: ["b"])
        await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 0.12) }
        await h.clock.advance(by: 0.2)
        await h.transport.snapshot([a, b, c], baseline: true)
        await h.transport.snapshot([a, b, c], fresh: ["c"])
        await h.clock.advance(by: 1)
        let calls = await h.tts.calls
        XCTAssertEqual(calls.map(\.text), ["Progress"])
    }

    func testNewPhoneRunDoesNotWaitForBaselineAndFailureKeepsPlay() async throws {
        let h = await EngineHarness.make()
        defer { Task { await h.engine.shutdown() } }
        await h.engine.setForeground(false)
        await h.transport.stallHistory()
        await h.engine.setForeground(true)
        let owner = try await sendQuestion(h, play: true)
        let thread = EngineHarness.chiefBot.threadId
        await h.transport.emit(.commentary(threadId: thread, runId: "run", userMessageId: owner,
                                          messageId: "p", text: "Checking"))
        await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 0.12) }
        await h.clock.advance(by: 0.2)
        await h.transport.emit(.failed(threadId: thread, runId: "run", userMessageId: owner, reason: "Failed"))
        await h.clock.waitUntil { await !h.engine.currentState().isBusy }
        let state = await h.engine.currentState()
        XCTAssertTrue(state.isPlayMode)
        XCTAssertFalse(state.isCapturing)
        let calls = await h.tts.calls
        XCTAssertEqual(calls.map(\.text), ["Checking"])
    }

    func testHiddenPartialBeforeProgressOnEitherSideOfHoldDeadline() async throws {
        for delay in [1.506, 2.01] {
            let intent = IntentRecorder()
            let h = await EngineHarness.make(playbackClassifier: intent)
            defer { Task { await h.engine.shutdown() } }
            let owner = try await sendQuestion(h, play: false)
            let scribe = try XCTUnwrap(h.scribeFactory.latestSession)
            await h.engine.handleLocalSpeechOnset()
            await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 0.9) }
            await h.clock.advance(by: 0.514)
            await scribe.emit(.partial("uh yeah"))
            await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 2) }
            await h.clock.advance(by: delay)
            await h.transport.emit(.commentary(threadId: EngineHarness.chiefBot.threadId, runId: "run",
                                               userMessageId: owner, messageId: "p", text: "Checking"))
            await h.clock.waitUntil { await h.engine.currentState().currentSessionTurns.count == 2 }
            if delay < 2 { await h.clock.advance(by: 2 - delay) }
            await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 0.12) }
            await h.clock.advance(by: 0.2)
            await h.clock.waitUntil { await h.engine.currentState().isCapturing && h.scribeFactory.latestSession !== scribe }
            await h.scribeFactory.latestSession?.emit(.partial("check flights"))
            await h.clock.waitUntil { await h.engine.currentState().liveDraftText == "uh yeah check flights" }
            let calls = await h.tts.calls
            XCTAssertEqual(calls.map(\.text), ["Checking"])
        }
    }

    func testPlayBackgroundCancelsTicksAndSilentlyCatchesUpOwnedProgress() async throws {
        let h = await EngineHarness.make()
        defer { Task { await h.engine.shutdown() } }
        let owner = try await sendQuestion(h, play: true)
        let thread = EngineHarness.chiefBot.threadId
        await h.engine.setForeground(false)
        await h.clock.advance(by: 12)
        XCTAssertFalse(h.recorder.snapshot().contains { $0.kind == "softTick" })
        await h.engine.setForeground(true)
        await h.clock.waitUntil { await h.transport.observed.count == 2 }
        await h.transport.snapshot([historyRow("old", "Old")], baseline: true)
        for id in ["old", "old", "new"] {
            await h.transport.emit(.commentary(threadId: thread, runId: "run", userMessageId: owner,
                                               messageId: id, text: id))
        }
        await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 0.12) }
        await h.engine.setForeground(false)
        await h.transport.emit(.completed(threadId: thread, runId: "run", userMessageId: owner,
                                           answerText: "Locked", messageId: "final"))
        await h.clock.waitUntil { await !h.engine.currentState().isBusy }
        await h.engine.setForeground(true)
        await h.clock.waitUntil { await h.transport.observed.count == 3 }
        await h.clock.advance(by: 12)
        let state = await h.engine.currentState()
        XCTAssertTrue(state.isPlayMode)
        XCTAssertFalse(state.isCapturing)
        let calls = await h.tts.calls
        XCTAssertEqual(calls.map(\.text), ["new"])
        XCTAssertFalse(h.recorder.snapshot().contains { $0.kind == "ttsPlay:start" })
    }

    func testBackgroundAndStoppedOtherChatRepliesSetDotSilently() async throws {
        for stop in [true, false] {
            let h = await EngineHarness.make()
            defer { Task { await h.engine.shutdown() } }
            let owner = try await sendQuestion(h, play: true)
            await h.engine.selectBot(id: EngineHarness.patientBot.id)
            if stop { await h.engine.stopSession(signalStop: true) }
            else { await h.engine.setForeground(false) }
            await h.transport.emit(.completed(threadId: EngineHarness.chiefBot.threadId, runId: "run",
                                               userMessageId: owner, answerText: "Done", messageId: "f"))
            await h.clock.waitUntil { await h.engine.currentState().bots.first?.hasUnreadReply == true }
            await h.engine.setForeground(true)
            await h.clock.advance(by: 2)
            XCTAssertFalse(h.recorder.snapshot().contains { $0.kind == "earcon:otherChatReply" })
            let state = await h.engine.currentState()
            XCTAssertEqual(state.isPlayMode, !stop)
            XCTAssertTrue(state.bots.first!.hasUnreadReply)
        }
    }

    func testPendingRowSurvivesSnapshotsAndMicOffDuringAck() async throws {
        let h = await EngineHarness.make()
        defer { Task { await h.engine.shutdown() } }
        await h.engine.tapOrb()
        await h.scribeFactory.latestSession?.emit(.partial("Hello"))
        await h.clock.waitUntil { await h.engine.currentState().liveDraftText == "Hello" }
        await h.transport.setSuspendDispatch(true)
        let send = Task { await h.engine.tapOrb() }
        await h.clock.waitUntil { await h.transport.isDispatchSuspended }
        let attempted = await h.transport.attemptedDispatches
        let msg = try XCTUnwrap(attempted.first)
        let old = historyRow("prior", "Earlier", run: "old")
        await h.transport.snapshot([old])
        let pending = await h.engine.currentState()
        XCTAssertEqual(pending.currentSessionTurns.map(\.id), [old.id, msg.messageId])
        await h.engine.sendAndStop(awaitingOnly: true)
        let user = VoiceTurn(id: "history-user", role: .user, botId: EngineHarness.chiefBot.id,
                             fullText: "Hello", spokenText: "Hello", createdAt: .distantPast, canonicalMessageId: "user")
        await h.transport.snapshot([old, user])
        await h.transport.releaseSuspendedDispatch()
        await send.value
        let state = await h.engine.currentState()
        XCTAssertEqual(state.currentSessionTurns.map(\.id), [old.id, msg.messageId])
        XCTAssertTrue(state.isPlayMode)
        XCTAssertFalse(state.isCapturing)
        XCTAssertEqual(state.currentSessionTurns.last?.canonicalMessageId, "user")
    }

    func testStoppedReplayCannotStartMicOnToggleConfirmationOrSwitch() async throws {
        let h = await EngineHarness.make(historyCount: 1)
        defer { Task { await h.engine.shutdown() } }
        await h.tts.holdPlayback()
        await h.engine.replayTurn(id: "bot-chief-0")
        await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 0.12) }
        await h.clock.advance(by: 0.2)
        await h.clock.waitUntil { h.recorder.snapshot().contains { $0.kind == "ttsPlay:start" } }
        await h.engine.setBargeInEnabled(false)
        await h.engine.setBargeInEnabled(true)
        await h.engine.handleBargeInSpeechConfirmed(bufferedPCM: [Data([1, 0])])
        let replay = await h.engine.currentState()
        XCTAssertEqual(replay.phase, .speaking(replyId: "bot-chief-0"))
        XCTAssertFalse(h.recorder.snapshot().contains { $0.kind == "monitor:start" })
        await h.engine.selectBot(id: EngineHarness.patientBot.id)
        let state = await h.engine.currentState()
        XCTAssertEqual(state.phase, .idle)
        XCTAssertFalse(state.isPlayMode)
        XCTAssertFalse(state.isCapturing)
        XCTAssertFalse(h.recorder.snapshot().contains { $0.kind == "mic:start" })
    }

    func testBufferedIndependentHistoryReleasesOnReceiptWorkingOrFailure() async throws {
        for mode in ["receipt", "working", "failure"] {
            let h = await EngineHarness.make()
            defer { Task { await h.engine.shutdown() } }
            await h.engine.tapOrb()
            await h.scribeFactory.latestSession?.emit(.partial("Hello"))
            await h.clock.waitUntil { await h.engine.currentState().liveDraftText == "Hello" }
            await h.transport.setSuspendDispatch(true)
            if mode == "receipt" { await h.transport.setReceiptRun("owned") }
            let send = Task { await h.engine.sendAndStop() }
            await h.clock.waitUntil { await h.transport.isDispatchSuspended }
            let attempted = await h.transport.attemptedDispatches
            let msg = try XCTUnwrap(attempted.first)
            await h.transport.snapshot([historyRow("other", "Independent", run: "outside"),
                                        historyRow("mine", "Owned", run: "owned")], fresh: ["other", "mine"])
            XCTAssertFalse(h.recorder.snapshot().contains { $0.kind == "earcon:preSpeechBeep" })
            switch mode {
            case "working":
                await h.transport.emit(.working(threadId: msg.threadId, runId: "owned", userMessageId: msg.messageId))
            case "failure":
                await h.transport.emit(.failed(threadId: msg.threadId, runId: "owned", userMessageId: msg.messageId, reason: "Failed"))
            default:
                await h.transport.releaseSuspendedDispatch()
            }
            await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 0.12) }
            if mode != "receipt" { await h.transport.releaseSuspendedDispatch() }
            await send.value
            await h.clock.advance(by: 1)
            let calls = await h.tts.calls
            XCTAssertEqual(calls.map(\.text), ["Independent"], mode)
        }
    }

    func testRecoverUnsentSpeechWithoutShutdownAndClear() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = VoiceDraftStore(directory: folder, server: "test", installation: "one")
        let bot = EngineHarness.chiefBot
        let h = await EngineHarness.make(draftStore: store)
        await h.engine.tapOrb()
        await h.clock.settleTasks()
        let scribe = try XCTUnwrap(h.scribeFactory.latestSession)
        let body = String(repeating: "Длинное сообщение. ", count: 500) + "Next"
        await scribe.emit(.committed(body))
        await scribe.emit(.partial("unfinished"))
        await h.clock.waitUntil { await h.engine.currentState().liveDraftText.hasSuffix("unfinished") }
        XCTAssertEqual(try store.load(bot), body + " unfinished")
        XCTAssertEqual(try store.load(EngineHarness.patientBot), "")
        XCTAssertEqual(try VoiceDraftStore(directory: folder, server: "test", installation: "two").load(bot), "")
        let restarted = await EngineHarness.make(draftStore: store)
        let state = await restarted.engine.currentState()
        XCTAssertEqual(state.liveDraftText, body + " unfinished")
        XCTAssertFalse(state.isCapturing)
        let sent = await restarted.transport.dispatched
        XCTAssertTrue(sent.isEmpty)
        await restarted.engine.clearVisibleDraft(botID: bot.id)
        XCTAssertEqual(try store.load(bot), "")
        await restarted.engine.shutdown()
        await h.engine.shutdown()
    }

    private func voiceStore() -> VoiceDraftStore {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return VoiceDraftStore(directory: folder, server: "test", installation: "one")
    }

    private func dictate(_ text: String, _ h: EngineHarness) async throws {
        let input = try XCTUnwrap(h.scribeFactory.latestSession)
        await input.emit(.partial(text))
        await h.clock.waitUntil { await h.engine.currentState().liveDraftText == text }
    }

    private func voiceHTTP(_ status: Int, _ clock: FakeVoiceClock, rejected: Bool = false,
                           after: Int? = nil) -> MessageHTTPFailure {
        let response = HTTPURLResponse(url: URL(string: "https://example.test")!, statusCode: status,
            httpVersion: nil, headerFields: after.map { ["Retry-After": String($0)] })!
        return MessageHTTPFailure(response, data: rejected ? Data(#"{"error":{"code":"dispatch_rejected"}}"#.utf8) : Data(),
                                  now: clock.now)
    }

    func testVoiceOutboxStopBackgroundAndRelaunchKeepExactSubmission() async throws {
        let bot = EngineHarness.chiefBot
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = VoiceDraftStore(directory: folder, server: "test", installation: "one")
        let h = await EngineHarness.make(draftStore: store)
        await h.engine.tapOrb()
        let text = Array(repeating: "café", count: 5297).joined(separator: " ")
        try await dictate(text, h)
        let stale = await h.engine.exportPreservedBotStates()
        await h.transport.setSuspendDispatch(true)
        await h.transport.setShouldFailDispatch(true)
        await h.engine.tapOrb()
        await h.clock.waitUntil { await h.transport.isDispatchSuspended }
        let item = try XCTUnwrap(store.loadOutbox(bot).first)
        XCTAssertEqual(item.text, text)
        XCTAssertEqual(try store.load(bot), "")
        try await dictate("New thought", h)
        await h.engine.stopSession()
        let quiet = h.recorder.snapshot()
        await h.engine.setForeground(false)
        await h.transport.releaseSuspendedDispatch()
        await h.clock.waitUntil { await !h.engine.currentState().sendingVoice }
        await h.transport.failVoice(URLError(.networkConnectionLost))
        await h.engine.setForeground(true)
        await h.clock.waitUntil { await h.transport.attemptedDispatches.count == 2 }
        XCTAssertEqual(h.recorder.snapshot(), quiet)
        await h.engine.shutdown()
        let restartedStore = VoiceDraftStore(directory: folder, server: "test", installation: "one")
        let reopened = await EngineHarness.make(draftStore: restartedStore)
        await reopened.engine.restorePreservedBotStates(stale)
        await reopened.clock.waitUntil { await reopened.engine.currentState().acceptedVoiceIDs.contains(item.messageId) }
        let sent = await reopened.transport.dispatched
        let attempts = await h.transport.attemptedDispatches
        XCTAssertEqual(attempts, sent + sent)
        XCTAssertTrue(sent.first?.text.utf8.elementsEqual(item.wrappedText.utf8) == true)
        XCTAssertEqual(sent.first?.commandId, item.commandId)
        XCTAssertEqual(sent.first?.messageId, item.messageId)
        XCTAssertEqual(try store.load(bot), "New thought")
        XCTAssertTrue(try store.loadOutbox(bot).isEmpty)
        let state = await reopened.engine.currentState()
        XCTAssertEqual(state.liveDraftText, "New thought")
        XCTAssertEqual(state.phase, .idle)
        XCTAssertTrue(reopened.recorder.snapshot().isEmpty)
        await reopened.engine.shutdown()
    }

    func testVoiceOutboxInterruptionsDuringFinalCommit() async throws {
        for action in ["stop", "pause", "disconnect", "switch", "replay", "offline", "urgent", "discard"] {
            let store = voiceStore()
            let h = await EngineHarness.make(draftStore: store, historyCount: 1)
            await h.engine.tapOrb()
            await h.transport.failVoice(voiceHTTP(503, h.clock))
            let input = try XCTUnwrap(h.scribeFactory.latestSession)
            await input.setEmitCommitAutomatically(false)
            if action == "offline" {
                // Exhaust the reconnect budget just inside the final commit window.
                await h.transport.setConnected(false)
                await h.transport.setShouldFailReconnect(true)
                await h.transport.emit(.disconnected(reason: "drop"))
                for delay in [1.0, 2.0, 4.0] {
                    await h.clock.waitUntil { h.clock.hasSleeper(dueIn: delay) }
                    await h.clock.advance(by: delay == 4 ? 3.75 : delay)
                }
            }
            try await dictate("Final words", h)
            let send = Task { await h.engine.tapOrb() }
            await h.clock.waitUntil { await input.commitCount == 1 }
            switch action {
            case "stop": await h.engine.stopSession()
            case "pause": await h.engine.longPressOrb()
            case "disconnect": await h.engine.handleAudioRouteDisconnected()
            case "replay": await h.engine.replayTurn(id: "bot-chief-0")
            case "urgent": await h.engine.startListeningForBot(id: EngineHarness.helperBot.id)
            case "offline":
                await h.clock.advance(by: 0.25)
                await h.clock.waitUntil {
                    if case .offline = await h.engine.currentState().phase { return true }
                    return false
                }
            case "discard": await h.engine.stopSession(preserveDraft: false)
            default: await h.engine.selectBot(id: EngineHarness.helperBot.id)
            }
            await send.value
            if action == "discard" {
                let attempts = await h.transport.attemptedDispatches
                XCTAssertTrue(attempts.isEmpty)
                XCTAssertTrue(try store.loadOutbox(EngineHarness.chiefBot).isEmpty)
                await h.engine.shutdown()
                continue
            }
            await h.clock.waitUntil { await h.transport.attemptedDispatches.count == 1 }
            XCTAssertEqual(try store.loadOutbox(EngineHarness.chiefBot).map(\.text), ["Final words"], action)
            XCTAssertEqual(try store.load(EngineHarness.chiefBot), "")
            await h.engine.shutdown()
        }
    }

    func testVoiceOutboxUrgentSwitchFreezesSendBeforeOtherChatCanDiscardOrSend() async throws {
        let first = EngineHarness.chiefBot
        let second = BotProfile(id: "second", name: "Second", threadId: "second", environmentId: first.environmentId,
                                voiceId: first.voiceId, accentHex: first.accentHex, turnPolicy: .brisk, pinned: true, routeId: "B")
        for discard in [true, false] {
            let store = voiceStore()
            let h = await EngineHarness.make(draftStore: store, profiles: [first, second])
            await h.transport.failVoice(voiceHTTP(503, h.clock))
            await h.engine.tapOrb()
            let input = try XCTUnwrap(h.scribeFactory.latestSession)
            await input.holdCommit()
            try await dictate("First message", h)
            let send = Task { await h.engine.tapOrb() }
            await h.clock.waitUntil { await input.commitHeld }
            let switched = await h.engine.startListeningForBot(id: second.id)
            XCTAssertTrue(switched)
            let queued = try store.loadOutbox(first)
            XCTAssertEqual(queued.map(\.text), ["First message"])
            try await dictate("Second message", h)
            if discard { await h.engine.stopSession(preserveDraft: false) }
            else { await h.engine.tapOrb() }
            await input.releaseCommit()
            await send.value
            XCTAssertEqual(try store.loadOutbox(first), queued)
            XCTAssertEqual(try store.loadOutbox(second).map(\.text), discard ? [] : ["Second message"])
            let attempts = await h.transport.attemptedDispatches
            XCTAssertEqual(attempts.filter { $0.threadId == first.threadId }.map(\.messageId), queued.map(\.messageId))
            await h.engine.shutdown()
        }
    }

    func testVoiceOutboxTwoIdenticalSendsAndLateEventPreserveNextDraft() async throws {
        let store = voiceStore(), bot = EngineHarness.chiefBot
        let h = await EngineHarness.make(draftStore: store)
        await h.engine.tapOrb()
        await h.transport.setSuspendDispatch(true)
        try await dictate("yes", h)
        await h.engine.tapOrb()
        await h.clock.waitUntil { await h.transport.isDispatchSuspended }
        try await dictate("yes", h)
        await h.engine.tapOrb()
        try await dictate("next", h)
        let queue = try store.loadOutbox(bot)
        XCTAssertEqual(queue.map(\.text), ["yes", "yes"])
        XCTAssertEqual(Set(queue.map(\.commandId)).count, 2)
        let first = try XCTUnwrap(queue.first)
        await h.transport.emit(.working(threadId: bot.threadId, runId: "real", userMessageId: first.messageId))
        await h.clock.waitUntil { await h.engine.currentState().pendingVoiceIDs.count == 1 }
        XCTAssertEqual(try store.loadOutbox(bot), Array(queue.dropFirst()))
        await h.transport.setShouldFailDispatch(true)
        await h.transport.setSuspendDispatch(false)
        await h.transport.releaseSuspendedDispatch()
        await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 2) }
        await h.transport.setShouldFailDispatch(false)
        await h.transport.emit(.reconnected)
        await h.clock.waitUntil { await h.engine.currentState().pendingVoiceIDs.isEmpty }
        let attempts = await h.transport.attemptedDispatches
        XCTAssertEqual(attempts.map(\.messageId), queue.map(\.messageId) + [try XCTUnwrap(queue.last).messageId])
        XCTAssertEqual(try store.load(bot), "next")
        let ui = await h.engine.currentState()
        XCTAssertEqual(ui.currentSessionTurns.map(\.id), queue.map(\.messageId))
        await h.engine.shutdown()
    }

    func testVoiceOutboxRejectionRetryKeepsIdentityAndDeadline() async throws {
        let store = voiceStore(), bot = EngineHarness.chiefBot
        let h = await EngineHarness.make(draftStore: store)
        await h.engine.tapOrb()
        await h.transport.failVoice(voiceHTTP(503, h.clock, rejected: true))
        try await dictate("test", h)
        await h.engine.tapOrb()
        await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 2) }
        await h.transport.failVoice(voiceHTTP(503, h.clock))
        await h.clock.advance(by: 2)
        await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 4) }
        XCTAssertEqual(try store.loadOutbox(bot).first?.rejectionCount, 0)
        await h.transport.failVoice(voiceHTTP(503, h.clock, rejected: true))
        for delay in [4.0, 8.0] {
            await h.clock.advance(by: delay)
            await h.clock.waitUntil { h.clock.hasSleeper(dueIn: delay * 2) }
        }
        await h.transport.failVoice(voiceHTTP(503, h.clock, rejected: true, after: 60))
        await h.clock.advance(by: 16)
        await h.clock.waitUntil { await h.engine.currentState().retryableVoiceIDs.count == 1 }
        let item = try XCTUnwrap(store.loadOutbox(bot).first)
        await h.transport.failVoice(nil)
        await h.engine.retryVoiceMessage(id: item.messageId)
        await h.transport.emit(.reconnected)
        await h.clock.advance(by: 43)
        let before = await h.transport.attemptedDispatches
        XCTAssertEqual(before.count, 5)
        XCTAssertNil(try store.loadOutbox(bot).first?.rejectionCount)
        await h.clock.advance(by: 1)
        await h.clock.waitUntil { await h.engine.currentState().pendingVoiceIDs.isEmpty }
        let sent = await h.transport.dispatched
        XCTAssertEqual(sent, Array(before.prefix(1)))
        await h.engine.shutdown()
    }

    func testVoiceOutboxRefreshAndRouteMismatchPreserveQueue() async throws {
        let store = voiceStore(), bot = EngineHarness.chiefBot
        let h = await EngineHarness.make(draftStore: store, profiles: [EngineHarness.helperBot])
        await h.engine.updateBots([bot])
        await h.engine.tapOrb()
        await h.transport.failVoice(voiceHTTP(503, h.clock))
        try await dictate("saved", h)
        await h.engine.tapOrb()
        await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 2) }
        await h.engine.updateBots([EngineHarness.helperBot])
        let changed = BotProfile(id: bot.id, name: bot.name, threadId: bot.threadId, environmentId: bot.environmentId,
                                 voiceId: bot.voiceId, accentHex: bot.accentHex, turnPolicy: .brisk, pinned: true, routeId: "B")
        await h.engine.updateBots([changed])
        await h.clock.waitUntil { await h.engine.currentState().failedVoiceMessages.count == 1 }
        let item = try XCTUnwrap(store.loadOutbox(bot).first)
        await h.engine.retryVoiceMessage(id: item.messageId)
        await h.transport.emit(.reconnected)
        await h.clock.advance(by: 60)
        let attempts = await h.transport.attemptedDispatches
        XCTAssertEqual(attempts.count, 1)
        XCTAssertEqual(try store.loadOutbox(bot).first?.text, "saved")
        await h.engine.shutdown()
    }

    func testVoiceOutboxMissingRouteSendRecoversOnRefresh() async throws {
        let bot = EngineHarness.chiefBot, store = voiceStore()
        let missing = BotProfile(id: bot.id, name: bot.name, threadId: bot.threadId, environmentId: bot.environmentId,
                                 voiceId: bot.voiceId, accentHex: bot.accentHex, turnPolicy: .brisk, pinned: true)
        let h = await EngineHarness.make(draftStore: store, profiles: [missing])
        await h.engine.tapOrb()
        try await dictate("Keep every word", h)
        await h.engine.tapOrb()
        let blocked = await h.engine.currentState()
        XCTAssertNotNil(blocked.activeError)
        XCTAssertEqual(blocked.liveDraftText, "Keep every word")
        await h.engine.updateBots([bot])
        let refreshed = await h.engine.currentState()
        XCTAssertEqual(refreshed.liveDraftText, "Keep every word")
        XCTAssertTrue(refreshed.recoveryDrafts.isEmpty)
        let attempts = await h.transport.attemptedDispatches
        XCTAssertTrue(attempts.isEmpty)
        await h.engine.shutdown()
        let reopened = await EngineHarness.make(draftStore: store)
        let state = await reopened.engine.currentState()
        XCTAssertEqual(state.liveDraftText, "Keep every word")
        XCTAssertFalse(state.isCapturing)
        await reopened.engine.shutdown()
    }

    func testVoiceOutboxRecoveryKeepsIdenticalDraftsSeparateAndLocal() async throws {
        let bot = EngineHarness.chiefBot, store = voiceStore()
        let missing = BotProfile(id: bot.id, name: bot.name, threadId: bot.threadId, environmentId: bot.environmentId,
                                 voiceId: bot.voiceId, accentHex: bot.accentHex, turnPolicy: .brisk, pinned: true)
        for request in ["first", "second"] {
            try store.save("Same words", for: missing, requestId: request)
            _ = try store.loadSnapshot(bot)
        }
        let h = await EngineHarness.make(draftStore: store)
        let state = await h.engine.currentState()
        XCTAssertEqual(state.recoveryDrafts, ["Same words", "Same words"])
        XCTAssertTrue(state.liveDraftText.isEmpty)
        XCTAssertTrue(state.pendingVoiceIDs.isEmpty)
        await h.engine.selectBot(id: EngineHarness.helperBot.id)
        let other = await h.engine.currentState()
        XCTAssertTrue(other.recoveryDrafts.isEmpty)
        await h.engine.shutdown()
    }

    func testVoiceOutboxRouteChangeParksDraftAcrossRefreshAndRebuild() async throws {
        let original = EngineHarness.chiefBot, store = voiceStore()
        let changed = BotProfile(id: original.id, name: original.name, threadId: original.threadId,
            environmentId: original.environmentId, voiceId: original.voiceId, accentHex: original.accentHex,
            turnPolicy: .brisk, pinned: true, routeId: "B")
        let h = await EngineHarness.make(draftStore: store, profiles: [original])
        await h.engine.tapOrb()
        try await dictate("Only for A", h)
        let preserved = await h.engine.exportPreservedBotStates()
        await h.engine.updateBots([changed])
        let blank = await h.engine.currentState()
        XCTAssertEqual(blank.liveDraftText, "")
        XCTAssertEqual(blank.recoveryDrafts, ["Only for A"])
        XCTAssertFalse(blank.isCapturing)
        await h.engine.tapOrb()
        try await dictate("Only for B", h)
        await h.engine.shutdown()
        let rebuilt = await EngineHarness.make(draftStore: store, profiles: [changed])
        await rebuilt.engine.restorePreservedBotStates(preserved)
        let restored = await rebuilt.engine.currentState()
        XCTAssertEqual(restored.liveDraftText, "Only for B")
        await rebuilt.engine.updateBots([original])
        let returned = await rebuilt.engine.currentState()
        XCTAssertEqual(returned.liveDraftText, "Only for A")
        XCTAssertEqual(returned.recoveryDrafts, ["Only for B"])
        XCTAssertEqual(try store.load(changed), "Only for B")
        await rebuilt.engine.shutdown()
    }

    func testVoiceOutboxRunlessSteerDoesNotSilenceOriginalStream() async throws {
        for historyFirst in [true, false] {
            let h = await EngineHarness.make(draftStore: voiceStore())
            let thread = EngineHarness.chiefBot.threadId
            await h.engine.tapOrb()
            await h.transport.emit(.working(threadId: thread, runId: "shared", userMessageId: "old"))
            await h.clock.waitUntil { await h.engine.currentState().isBusy }
            try await dictate("One more thing", h)
            await h.engine.sendAndStop()
            await h.clock.waitUntil { await h.engine.currentState().acceptedVoiceIDs.contains { $0 != "old" } }
            let reply = historyRow("final", "Combined", run: "shared")
            if historyFirst { await h.transport.snapshot([reply], fresh: ["final"]) }
            await h.transport.emit(.completed(threadId: thread, runId: "shared", userMessageId: "old",
                                              answerText: "Combined", messageId: "final"))
            await h.clock.waitUntil { await !h.engine.currentState().isBusy }
            if !historyFirst { await h.transport.snapshot([reply], fresh: ["final"]) }
            await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 0.12) }
            await h.clock.advance(by: 1)
            let calls = await h.tts.calls
            XCTAssertEqual(calls.map(\.text), ["Combined"])
            await h.engine.shutdown()
        }
    }

    func testVoiceOutboxRecoveredRunSpeaksFinalOnceInEitherOrder() async throws {
        for historyFirst in [true, false] {
            let h = await EngineHarness.make(draftStore: voiceStore())
            await h.engine.tapOrb()
            await h.transport.failVoice(URLError(.networkConnectionLost))
            try await dictate("Hello", h)
            await h.engine.sendAndStop()
            await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 2) }
            let reply = historyRow("answer", "Only once", run: "real")
            if historyFirst {
                await h.transport.snapshot([reply], fresh: ["answer"])
                await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 0.12) }
                await h.clock.advance(by: 1)
            }
            await h.transport.failVoice(nil)
            await h.transport.setReceiptRun("real")
            await h.transport.emit(.reconnected)
            await h.clock.waitUntil { await h.engine.currentState().isBusy }
            let accepted = await h.transport.dispatched
            let sent = try XCTUnwrap(accepted.first)
            await h.transport.emit(.completed(threadId: sent.threadId, runId: "real", userMessageId: sent.messageId,
                                              answerText: "Only once", messageId: "answer"))
            await h.clock.waitUntil { await !h.engine.currentState().isBusy }
            if !historyFirst {
                await h.transport.snapshot([reply], fresh: ["answer"])
                await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 0.12) }
            }
            await h.clock.advance(by: 2)
            let calls = await h.tts.calls
            XCTAssertEqual(calls.map(\.text), ["Only once"])
            await h.engine.shutdown()
        }
    }

    func testVoiceOutboxWriteFailureKeepsDraftAndDoesNotSend() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = VoiceDraftStore(directory: folder, server: "test", installation: "one")
        let h = await EngineHarness.make(draftStore: store)
        await h.engine.tapOrb()
        try await dictate("keep this", h)
        // Simulate losing write ownership between dictation and Send.
        let replacement = VoiceDraftStore(directory: folder, server: "test", installation: "one")
        _ = try replacement.loadSnapshot(EngineHarness.chiefBot)
        await h.engine.tapOrb()
        await h.clock.waitUntil { h.recorder.snapshot().contains { $0.kind == "earcon:error" } }
        let state = await h.engine.currentState()
        XCTAssertNotNil(state.activeError)
        XCTAssertEqual(state.liveDraftText, "keep this")
        XCTAssertTrue(state.pendingVoiceIDs.isEmpty)
        XCTAssertEqual(try replacement.load(EngineHarness.chiefBot), "keep this")
        let attempts = await h.transport.attemptedDispatches
        XCTAssertTrue(attempts.isEmpty)
        XCTAssertFalse(h.recorder.snapshot().contains { $0.kind == "earcon:sent" })
        await h.engine.shutdown()
    }

    func testVoiceOutboxAcceptedWithoutRunReleasesLiveSpeech() async throws {
        for buffered in [true, false] {
            let h = await EngineHarness.make(draftStore: voiceStore())
            await h.engine.tapOrb()
            await h.transport.setSuspendDispatch(true)
            try await dictate("Hello", h)
            await h.engine.sendAndStop()
            await h.clock.waitUntil { await h.transport.isDispatchSuspended }
            let reply = historyRow("reply", "Answer", run: "unknown")
            if buffered { await h.transport.snapshot([reply], fresh: ["reply"]) }
            await h.transport.releaseSuspendedDispatch()
            await h.clock.waitUntil { await h.engine.currentState().acceptedVoiceIDs.count == 1 }
            if !buffered { await h.transport.snapshot([reply], fresh: ["reply"]) }
            await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 0.12) }
            await h.clock.advance(by: 1)
            let calls = await h.tts.calls
            XCTAssertEqual(calls.map(\.text), ["Answer"])
            let state = await h.engine.currentState()
            XCTAssertFalse(state.isBusy)
            await h.engine.shutdown()
        }
    }

    func testAcceptedDispatchRemovesSavedDraft() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = VoiceDraftStore(directory: folder, server: "test", installation: "one")
        let h = await EngineHarness.make(draftStore: store)
        await h.engine.tapOrb()
        await h.clock.settleTasks()
        let scribe = try XCTUnwrap(h.scribeFactory.latestSession)
        await scribe.emit(.partial("send this"))
        await h.clock.waitUntil { await h.engine.currentState().liveDraftText == "send this" }
        XCTAssertEqual(try store.load(EngineHarness.chiefBot), "send this")
        await h.engine.tapOrb()
        await h.clock.settleTasks()
        XCTAssertEqual(try store.load(EngineHarness.chiefBot), "")
        await h.engine.shutdown()
    }

    /// Scenario 1: Happy turn — ready earcon -> draft builds across Scribe auto-commit ->
    /// tap sends with voice header -> sent earcon -> reply arrives ->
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

        // Tap orb sends wrapped voice turn
        await h.engine.tapOrb()
        await h.clock.settleTasks()

        let dispatched = await h.transport.dispatched
        XCTAssertEqual(dispatched.count, 1)
        XCTAssertEqual(dispatched[0].threadId, EngineHarness.chiefBot.threadId)
        XCTAssertTrue(dispatched[0].text.hasPrefix("$mobile-voice-message "))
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
                && h.clock.hasSleeper(dueIn: 0.12)
        }

        // Synthesis can overlap the cue, but playback must wait.
        let timelineBeforeLead = h.recorder.snapshot()
        XCTAssertTrue(timelineBeforeLead.contains(where: { $0.kind == "earcon:preSpeechBeep" }))
        XCTAssertTrue(timelineBeforeLead.contains(where: { $0.kind.hasPrefix("tts:") }))
        XCTAssertFalse(timelineBeforeLead.contains(where: { $0.kind == "ttsPlay:start" }))

        // Advance 0.12 s -> TTS starts, completes, and engine auto-listens!
        await h.clock.advance(by: 0.12)
        await h.clock.waitUntil {
            await h.engine.currentState().phase == .listening(hasDraft: false)
        }

        await h.clock.waitUntil {
            h.recorder.snapshot().filter { $0.kind == "earcon:ready" }.count >= 2
        }
        let timeline = h.recorder.snapshot()
        let beepEntry = try XCTUnwrap(timeline.first(where: { $0.kind == "earcon:preSpeechBeep" }))
        let ttsEntry = try XCTUnwrap(timeline.first(where: { $0.kind == "ttsPlay:start" }))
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
        XCTAssertLessThan(sentIdx, ttsIdx)
        XCTAssertLessThan(ttsIdx, autoListenIdx)

        let finalState = await h.engine.currentState()
        XCTAssertEqual(finalState.phase, .listening(hasDraft: false))
        XCTAssertEqual(finalState.currentSessionTurns.count, 2)
    }

    /// Both policies use quiet ticks while the mic is live.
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

        // Advance through 5s, 10s, 15s
        for delay in [5.0, 5.0, 5.0] {
            await brisk.clock.waitUntil { brisk.clock.hasSleeper(dueIn: delay) }
            await brisk.clock.advance(by: delay)
        }
        await brisk.clock.waitUntil { brisk.recorder.snapshot().filter { $0.kind == "softTick" }.count == 3 }

        let briskTimeline = brisk.recorder.snapshot()
        XCTAssertTrue(briskTimeline.contains(TimelineEntry(time: 5.0, kind: "softTick")))
        XCTAssertTrue(briskTimeline.contains(TimelineEntry(time: 10.0, kind: "softTick")))
        XCTAssertFalse(briskTimeline.contains { $0.kind.hasPrefix("narrator:") })
        XCTAssertTrue(briskTimeline.contains(TimelineEntry(time: 15.0, kind: "softTick")))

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

        for delay in [5.0, 5.0, 5.0] {
            await patient.clock.waitUntil { patient.clock.hasSleeper(dueIn: delay) }
            await patient.clock.advance(by: delay)
        }
        await patient.clock.waitUntil { patient.recorder.snapshot().filter { $0.kind == "softTick" }.count == 3 }

        let patientTimeline = patient.recorder.snapshot()
        XCTAssertFalse(
            patientTimeline.contains(where: { $0.kind == "narrator:Still on it" }),
            "Patient bot must NEVER speak 'Still on it'"
        )
        XCTAssertTrue(patientTimeline.contains(TimelineEntry(time: sendTime + 5.0, kind: "softTick")))
        XCTAssertTrue(patientTimeline.contains(TimelineEntry(time: sendTime + 10.0, kind: "softTick")))
        XCTAssertTrue(patientTimeline.contains(TimelineEntry(time: sendTime + 15.0, kind: "softTick")))
    }

    /// Queue and approval status stay visual while the mic is open.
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
        }

        let queuedState = await h.engine.currentState()
        XCTAssertEqual(queuedState.orbLabel, "Queued")
        XCTAssertTrue(queuedState.isCapturing)

        // Transitions to working, then hits waitingForApproval at +4 s (before 5 s tick!)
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
        await h.clock.advance(by: 4.0)

        await h.transport.emit(.waitingForApproval(
            threadId: EngineHarness.chiefBot.threadId,
            runId: "run-busy",
            userMessageId: msgId
        ))
        await h.clock.waitUntil {
            await h.engine.currentState().phase == .waitingForApproval(runId: "run-busy")
        }

        let approvalState = await h.engine.currentState()
        XCTAssertEqual(approvalState.phase, .waitingForApproval(runId: "run-busy"))
        XCTAssertEqual(approvalState.orbLabel, "Needs you in T3")
        XCTAssertTrue(approvalState.isCapturing)
        XCTAssertFalse(h.recorder.snapshot().contains { $0.kind.hasPrefix("narrator:") })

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

    func testConfiguredOrderAndVoiceSelectionKeepHistorySilent() async throws {
        let profiles = ["chief", "therapy", "bh", "empire", "automation-mobile", "news"].map { id in
            BotProfile(id: id, name: id.capitalized, threadId: id,
                       environmentId: "fixture", voiceId: "voice", accentHex: "#0D9488",
                       turnPolicy: .brisk, pinned: true)
        }
        let h = await EngineHarness.make(initialBotId: "chief", historyCount: 20, profiles: profiles)
        defer { Task { await h.engine.shutdown() } }
        let initial = await h.engine.currentState()
        XCTAssertEqual(initial.bots.map(\.id), profiles.map(\.id))
        await h.engine.selectBot(id: try XCTUnwrap(initial.bots.last).id)
        await h.clock.waitUntil { await h.engine.currentState().currentSessionTurns.last?.id == "news-19" }
        let picker = await h.engine.currentState()
        XCTAssertEqual(picker.activeBot?.id, "news")
        XCTAssertEqual(picker.phase, .idle)
        await h.engine.selectBot(id: "chief")
        await h.engine.tapOrb()
        for name in ["Empire", "News"] {
            let session = try XCTUnwrap(h.scribeFactory.latestSession)
            await session.emit(.committed("Switch to \(name)."))
            await h.clock.waitUntil { await h.engine.currentState().liveDraftText.contains(name) }
            await h.engine.evaluateGatekeeperOnPause()
            let voice = await h.engine.currentState()
            XCTAssertEqual(voice.activeBot?.id, name.lowercased())
            XCTAssertTrue(voice.isCapturing)
        }
        let sent = await h.transport.dispatched
        XCTAssertTrue(sent.isEmpty)
        XCTAssertFalse(h.recorder.snapshot().contains { $0.kind.contains("Answer ") })
    }

    func testStalledHistoryRecoversOnceAndFirstLiveFrameStaysSilent() async {
        let h = await EngineHarness.make()
        defer { Task { await h.engine.shutdown() } }
        await h.engine.startPlayMode()
        await h.engine.setForeground(false)
        await h.transport.stallHistory()
        await h.transport.setHistoryCount(2)
        await h.engine.setForeground(true)
        await h.clock.waitUntil { await h.transport.stalledConnections == 1 && h.clock.hasSleeper(dueIn: 8) }
        await h.clock.advance(by: 7.9)
        let pending = await h.engine.currentState()
        XCTAssertEqual(pending.historyState, .loading)
        let early = await h.transport.recoveries
        XCTAssertEqual(early, 0)
        await h.clock.advance(by: 0.2)
        await h.clock.waitUntil { await h.engine.currentState().historyState == .loaded }
        let loaded = await h.engine.currentState()
        XCTAssertEqual(loaded.currentSessionTurns.count, 2)
        await h.transport.failLive()
        let old = historyRow("old", "Catch up")
        await h.transport.snapshot([old], fresh: ["old"])
        await h.clock.advance(by: 23)
        let calls = await h.tts.calls
        XCTAssertTrue(calls.isEmpty)
        let count = await h.transport.recoveries
        XCTAssertEqual(count, 1)
        await h.transport.snapshot([old, historyRow("fresh", "New")], fresh: ["fresh"])
        await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 0.12) }
        await h.clock.advance(by: 0.2)
        let spoken = await h.tts.calls
        XCTAssertEqual(spoken.map(\.text), ["New"])
    }

    func testFailedHistoryRetriesAndEmptySnapshotIsSuccess() async {
        let h = await EngineHarness.make()
        defer { Task { await h.engine.shutdown() } }
        await h.transport.stallHistory(fail: true)
        await h.engine.selectBot(id: EngineHarness.patientBot.id)
        await h.clock.waitUntil { await h.transport.stalledConnections == 1 }
        await h.transport.failLive()
        await h.clock.waitUntil { await h.engine.currentState().historyState == .failed }
        await h.transport.stallHistory()
        await h.engine.retryHistory()
        await h.clock.waitUntil { await h.transport.stalledConnections == 2 }
        let retry = await h.engine.currentState()
        XCTAssertEqual(retry.historyState, .loading)
        await h.transport.failLive()
        await h.clock.waitUntil { await h.engine.currentState().historyState == .loaded }
        let state = await h.engine.currentState()
        XCTAssertTrue(state.currentSessionTurns.isEmpty)
        let count = await h.transport.recoveries
        XCTAssertEqual(count, 2)
    }

    func testHistoryDeadlineAndLiveWinAgainstLateGET() async {
        for timeout in [true, false] {
            let h = await EngineHarness.make(historyCount: 1)
            defer { Task { await h.engine.shutdown() } }
            await h.engine.setForeground(false)
            await h.transport.stallHistory(hold: true)
            await h.engine.setForeground(true)
            await h.clock.waitUntil { await h.transport.stalledConnections == 1 }
            await h.transport.failLive()
            await h.clock.waitUntil { await h.transport.recoveries == 1 && h.clock.hasSleeper(dueIn: 14) }
            if timeout {
                await h.clock.advance(by: 14)
                await h.clock.waitUntil { await h.engine.currentState().historyState == .failed }
            }
            let cached = await h.engine.currentState()
            XCTAssertEqual(cached.currentSessionTurns.map(\.fullText), ["Answer 0"])
            await h.transport.snapshot([historyRow("live", "Live")])
            await h.transport.releaseGET()
            await h.clock.advance(by: 24)
            let state = await h.engine.currentState()
            XCTAssertEqual(state.historyState, .loaded)
            XCTAssertEqual(state.currentSessionTurns.map(\.fullText), ["Live"])
        }
    }

    func testFastHistorySwitchRetainsCacheAndRejectsStaleCallbacks() async {
        let h = await EngineHarness.make(historyCount: 1)
        defer { Task { await h.engine.shutdown() } }
        await h.transport.stallHistory(hold: true)
        await h.engine.selectBot(id: EngineHarness.patientBot.id)
        await h.clock.waitUntil { await h.transport.stalledConnections == 1 }
        await h.transport.failLive()
        await h.clock.waitUntil { await h.transport.recoveries == 1 }
        await h.engine.selectBot(id: EngineHarness.chiefBot.id)
        await h.clock.waitUntil { await h.transport.stalledConnections == 2 }
        await h.transport.releaseGET()
        let late = VoiceTurn(id: "late", role: .assistant, botId: EngineHarness.patientBot.id,
                             fullText: "Late", spokenText: "Late", createdAt: .distantPast)
        await h.transport.snapshot([late])
        await h.clock.settleTasks()
        let cached = await h.engine.currentState()
        XCTAssertEqual(cached.historyState, .loading)
        XCTAssertEqual(cached.currentSessionTurns.map(\.id), ["bot-chief-0"])
        await h.transport.snapshot([historyRow("latest", "Latest")])
        await h.clock.advance(by: 24)
        let state = await h.engine.currentState()
        XCTAssertEqual(state.historyState, .loaded)
        XCTAssertEqual(state.currentSessionTurns.map(\.fullText), ["Latest"])
        let count = await h.transport.recoveries
        XCTAssertEqual(count, 1)
    }

    func testSilentHistoryOnLaunchAndSelection() async throws {
        let h = await EngineHarness.make(historyCount: 25)
        defer { Task { await h.engine.shutdown() } }
        for bot in [EngineHarness.chiefBot, EngineHarness.patientBot, EngineHarness.chiefBot] {
            await h.engine.selectBot(id: bot.id)
            await h.clock.waitUntil { await h.engine.currentState().currentSessionTurns.count == 20 }
            let state = await h.engine.currentState()
            XCTAssertEqual(state.currentSessionTurns.map(\.id), (5..<25).map { "\(bot.id)-\($0)" })
            XCTAssertEqual(state.phase, .idle)
        }
        await verifySilentUntilReplay(h, id: "bot-chief-24", text: "Answer 24")
    }

    func testSwipeStopKeepsLateAnswerForExplicitReplay() async throws {
        let h = await EngineHarness.make()
        defer { Task { await h.engine.shutdown() } }
        await h.engine.tapOrb()
        let input = try XCTUnwrap(h.scribeFactory.latestSession)
        await input.emit(.partial("Question"))
        await h.clock.waitUntil { await h.engine.currentState().liveDraftText == "Question" }
        await h.engine.tapOrb()
        let messages = await h.transport.dispatched
        let sent = try XCTUnwrap(messages.first)
        await h.engine.stopSession(signalStop: true)
        let reply = T3RunEvent.completed(threadId: sent.threadId, runId: "late",
            userMessageId: sent.messageId, answerText: "Late answer", openURL: nil, navigation: nil)
        await h.transport.emit(reply)
        await h.transport.emit(reply)
        await h.clock.waitUntil { await h.engine.currentState().currentSessionTurns.count == 2 }
        let state = await h.engine.currentState()
        XCTAssertEqual(state.phase, .idle)
        XCTAssertEqual(state.currentSessionTurns.map(\.id), [sent.messageId, "reply-late"])
        await verifySilentUntilReplay(h, id: "reply-late", text: "Late answer")
    }

    private func verifySilentUntilReplay(_ h: EngineHarness, id: String, text: String) async {
        await h.engine.tapOrb()
        await h.clock.settleTasks()
        XCTAssertFalse(h.recorder.snapshot().contains { $0.kind == "earcon:preSpeechBeep" })
        await h.engine.stopSession()
        await h.engine.replayTurn(id: id)
        await h.clock.waitUntil {
            h.recorder.snapshot().contains { $0.kind == "earcon:preSpeechBeep" } && h.clock.pendingSleeperCount > 0
        }
        await h.clock.advance(by: 0.2)
        await h.clock.waitUntil { await h.tts.calls.last?.text == text }
        let calls = await h.tts.calls
        XCTAssertEqual(calls.map(\.text), [text])
    }

    func testHoldStopSignalsOnceAndKeepsDraft() async throws {
        let h = await EngineHarness.make()
        defer { Task { await h.engine.shutdown() } }
        await h.engine.tapOrb()
        let input = try XCTUnwrap(h.scribeFactory.latestSession)
        await input.emit(.partial("Unsaved thought"))
        await h.clock.waitUntil { await h.engine.currentState().liveDraftText == "Unsaved thought" }
        await h.engine.stopSession(signalStop: true)
        let stopped = await h.engine.currentState()
        XCTAssertEqual(stopped.phase, .idle)
        XCTAssertFalse(stopped.isCapturing)
        XCTAssertEqual(stopped.liveDraftText, "Unsaved thought")
        XCTAssertEqual(h.recorder.snapshot().filter { $0.kind == "earcon:sessionStopped" }.count, 1)
    }

    func testMobileLinkOpensOnceAcrossDuplicateCompletionAndReplay() async throws {
        try await checkOpenOnce(navigation: nil, expected: "https://example.org/")
    }

    func testNavigatorWinsAndDoesNotReopenOnReplay() async throws {
        try await checkOpenOnce(navigation: NavigatorDestination(latitude: 41.7, longitude: 44.8),
                                expected: "yandexnavi://build_route_on_map?lat_to=41.7&lon_to=44.8")
    }

    private func checkOpenOnce(navigation: NavigatorDestination?, expected: String) async throws {
        let h = await EngineHarness.make()
        defer { Task { await h.engine.shutdown() } }
        await h.engine.tapOrb()
        let input = try XCTUnwrap(h.scribeFactory.latestSession)
        await input.emit(.partial("Open example.org"))
        await h.clock.waitUntil { await h.engine.currentState().liveDraftText == "Open example.org" }
        await h.engine.tapOrb()
        let sent = await h.transport.dispatched
        let message = try XCTUnwrap(sent.first)
        let event = T3RunEvent.completed(threadId: message.threadId, runId: "link",
            userMessageId: message.messageId, answerText: "Here. <screen_only>[Example](https://example.org/)</screen_only>",
            openURL: "https://example.org/", navigation: navigation)
        await h.transport.emit(event)
        await h.clock.waitUntil { h.recorder.snapshot().contains { $0.kind == "open:" + expected } }
        await h.transport.emit(event)
        await h.clock.settleTasks()
        await h.engine.replayTurn(id: "reply-link")
        await h.clock.settleTasks()
        let state = await h.engine.currentState()
        XCTAssertTrue(state.currentSessionTurns.last?.fullText.contains("[Example]") == true)
        XCTAssertEqual(state.currentSessionTurns.last?.spokenText, "Here.")
        XCTAssertEqual(h.recorder.snapshot().filter { $0.kind.hasPrefix("open:") }.count, 1)
    }

    func testSemanticControlsRecheckCommitAndParkPriorText() async throws {
        let h = await EngineHarness.make()
        defer { Task { await h.engine.shutdown() } }
        await h.engine.tapOrb()
        let input = try XCTUnwrap(h.scribeFactory.latestSession)
        await input.emit(.committed("My notes."))
        await input.emit(.partial("Throw away this dictation."))
        await h.clock.waitUntil { await h.engine.currentState().liveDraftText.contains("Throw") }
        await h.engine.evaluateGatekeeperOnPause()
        let provisional = await h.engine.currentState()
        XCTAssertTrue(provisional.liveDraftText.contains("My notes."))
        await input.emit(.committed("Keep this. Switched reflect."))
        await h.clock.waitUntil { await h.engine.currentState().liveDraftText.contains("reflect") }
        await h.engine.evaluateGatekeeperOnPause()
        let selected = await h.engine.currentState()
        XCTAssertEqual(selected.activeBot?.id, "bot-reflect")
        await h.engine.selectBot(id: EngineHarness.chiefBot.id)
        let restored = await h.engine.currentState()
        XCTAssertEqual(restored.liveDraftText, "My notes. Keep this.")
        let next = try XCTUnwrap(h.scribeFactory.latestSession)
        await next.emit(.committed("Throw away this dictation."))
        await h.clock.waitUntil { await h.engine.currentState().liveDraftText.contains("Throw") }
        await h.engine.evaluateGatekeeperOnPause()
        let cleared = await h.engine.currentState()
        XCTAssertTrue(cleared.isCapturing && cleared.liveDraftText.isEmpty)
        let sent = await h.transport.dispatched
        XCTAssertTrue(sent.isEmpty)
    }

    func testSwitchByVoiceParksDraftWithoutCommandOrSend() async throws {
        let h = await EngineHarness.make()
        defer { Task { await h.engine.shutdown() } }
        await h.engine.tapOrb()
        let input = try XCTUnwrap(h.scribeFactory.latestSession)
        await input.emit(.committed("My notes. Switch to Reflect."))
        await h.clock.waitUntil { await h.engine.currentState().liveDraftText.contains("Reflect") }
        await h.engine.evaluateGatekeeperOnPause()
        let destination = await h.engine.currentState()
        XCTAssertEqual(destination.activeBot?.id, EngineHarness.patientBot.id)
        XCTAssertTrue(destination.liveDraftText.isEmpty)
        await h.engine.selectBot(id: EngineHarness.chiefBot.id)
        let source = await h.engine.currentState()
        XCTAssertEqual(source.liveDraftText, "My notes.")
        let sent = await h.transport.dispatched
        XCTAssertTrue(sent.isEmpty)
    }

    func testDiscardNeedsCommittedSegmentAndKeepsHistoryAndCapture() async throws {
        let h = await EngineHarness.make()
        defer { Task { await h.engine.shutdown() } }
        await h.engine.tapOrb()
        let input = try XCTUnwrap(h.scribeFactory.latestSession)
        await input.emit(.committed("Earlier question"))
        await h.clock.waitUntil { await h.engine.currentState().liveDraftText == "Earlier question" }
        await h.engine.tapOrb()
        let next = try XCTUnwrap(h.scribeFactory.latestSession)
        await next.emit(.committed("Some notes"))
        await next.emit(.partial("Discard dictation"))
        await h.clock.waitUntil { await h.engine.currentState().liveDraftText.contains("Discard") }
        await h.engine.evaluateGatekeeperOnPause()
        let partial = await h.engine.currentState()
        XCTAssertTrue(partial.liveDraftText.contains("Some notes"))
        await next.emit(.committed("Отмени диктовку!"))
        await h.clock.waitUntil { await h.engine.currentState().liveDraftText.contains("Отмени") }
        await h.engine.evaluateGatekeeperOnPause()
        let cleared = await h.engine.currentState()
        XCTAssertEqual(cleared.liveDraftText, "")
        XCTAssertTrue(cleared.isCapturing)
        XCTAssertEqual(cleared.currentSessionTurns.map(\.fullText), ["Earlier question"])
    }

    func testMicOnReversesOneShotWithoutResending() async throws {
        let h = await EngineHarness.make()
        defer { Task { await h.engine.shutdown() } }
        await h.engine.tapOrb()
        let scribe = try XCTUnwrap(h.scribeFactory.latestSession)
        await scribe.emit(.committed("Question"))
        await h.clock.waitUntil { await h.engine.currentState().liveDraftText == "Question" }
        await h.engine.sendAndStop()
        let muted = await h.engine.currentState()
        XCTAssertTrue(muted.canTurnMicOn)
        await h.engine.turnMicOn()
        let live = await h.engine.currentState()
        XCTAssertTrue(live.isCapturing && live.isBusy)
        XCTAssertFalse(live.canTurnMicOn)
        let sent = await h.transport.dispatched
        XCTAssertEqual(sent.count, 1)
    }

    func testRoadNoiseCannotStarveUnchangedDraft() async throws {
        let h = await EngineHarness.make(gatekeeperOutcome: .send)
        defer { Task { await h.engine.shutdown() } }
        await h.engine.tapOrb()
        let scribe = try XCTUnwrap(h.scribeFactory.latestSession)
        await scribe.emit(.committed("Check my calendar. Over."))
        await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 1.2) }
        await h.engine.handleLocalSpeechOnset()
        await h.clock.settleTasks()
        for _ in 0..<5 {
            await h.clock.advance(by: 0.2)
            await h.engine.handleLocalSpeechOnset()
        }
        await h.clock.advance(by: 0.21)
        await h.clock.waitUntil { await h.engine.currentState().phase == .grace }
        await h.engine.handleLocalSpeechOnset()
        await h.clock.advance(by: 0.61)
        await h.clock.waitUntil { await h.transport.dispatched.count == 1 }
    }

    func testSendAndMicOffRemainInPlay() async throws {
        for mode in ["voice send", "touch send", "voice arm", "touch arm"] {
            let h = await EngineHarness.make()
            defer { Task { await h.engine.shutdown() } }
            await h.engine.tapOrb()
            let input = try XCTUnwrap(h.scribeFactory.latestSession)
            await input.emit(.committed("Question"))
            await h.clock.waitUntil { await h.engine.currentState().liveDraftText == "Question" }
            if mode.hasSuffix("arm") {
                await h.engine.tapOrb()
                if mode == "voice arm" {
                    let next = try XCTUnwrap(h.scribeFactory.latestSession)
                    await next.emit(.committed("Stop after reply"))
                    await h.clock.waitUntil { await h.engine.currentState().liveDraftText == "Stop after reply" }
                    await h.engine.evaluateGatekeeperOnPause()
                } else {
                    await h.engine.sendAndStop()
                }
            } else if mode == "touch send" {
                // A menu opened while waiting cannot send intervening dictation.
                await h.engine.sendAndStop(awaitingOnly: true)
                let untouched = await h.engine.currentState()
                XCTAssertTrue(untouched.isCapturing)
                XCTAssertEqual(untouched.liveDraftText, "Question")
                XCTAssertTrue(untouched.currentSessionTurns.isEmpty)
                await h.engine.sendAndStop()
            } else {
                await input.emit(.committed("Отправь и перестань слушать."))
                await h.clock.waitUntil { await h.engine.currentState().liveDraftText.contains("Отправь") }
                await h.engine.evaluateGatekeeperOnPause()
            }
            let waiting = await h.engine.currentState()
            XCTAssertFalse(waiting.isCapturing)
            XCTAssertEqual(waiting.currentSessionTurns.map(\.fullText), ["Question"])
            let id = try XCTUnwrap(waiting.currentSessionTurns.first?.id)
            for _ in 0..<2 {
                await h.transport.emit(.completed(threadId: EngineHarness.chiefBot.threadId,
                    runId: "run", userMessageId: id, answerText: "Answer"))
            }
            await h.clock.waitUntil { h.recorder.snapshot().contains { $0.kind == "earcon:preSpeechBeep" } }
            await h.clock.advance(by: 1)
            await h.clock.waitUntil { await h.engine.currentState().phase == .idle }
            let done = await h.engine.currentState()
            XCTAssertTrue(done.isPlayMode)
            XCTAssertFalse(done.isCapturing)
            XCTAssertEqual(h.recorder.snapshot().filter { $0.kind == "ttsPlay:start" }.count, 1)
        }
    }

    func testReplayHeldReplyByVoiceKeepsEarlierDraft() async throws {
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

        let input = try XCTUnwrap(h.scribeFactory.latestSession)
        await input.emit(.committed("Also check flights"))
        await h.clock.waitUntil { await h.engine.currentState().liveDraftText == "Also check flights" }
        await h.transport.emit(.completed(threadId: EngineHarness.chiefBot.threadId, runId: "run-first",
            userMessageId: nil, answerText: "Unheard"))
        await h.clock.waitUntil { h.recorder.snapshot().contains { $0.kind == "earcon:replyWaiting" } }
        await input.emit(.partial("повтори"))
        await h.clock.waitUntil { await h.engine.currentState().liveDraftText.contains("повтори") }
        await h.engine.evaluateGatekeeperOnPause()
        await h.clock.waitUntil { h.recorder.snapshot().contains { $0.kind == "earcon:preSpeechBeep" } }
        let state = await h.engine.currentState()
        XCTAssertEqual(state.liveDraftText, "Also check flights")
        XCTAssertEqual(state.replayID, "reply-run-first")
        XCTAssertNil(state.previousID)
    }

    func testProvisionalBackchannelsAllowAutoplayAndPrevious() async throws {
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

        let input = try XCTUnwrap(h.scribeFactory.latestSession)
        for word in ["yes", "okay"] {
            await input.emit(.partial(word))
            await h.clock.settleTasks()
        }
        await h.transport.emit(.completed(threadId: EngineHarness.chiefBot.threadId, runId: "run-first",
            userMessageId: nil, answerText: "First"))
        await h.clock.waitUntil { h.recorder.snapshot().contains { $0.kind == "earcon:preSpeechBeep" } }
        let state = await h.engine.currentState()
        XCTAssertEqual(state.liveDraftText, "")
        let assistant = try XCTUnwrap(state.currentSessionTurns.last)
        let user = try XCTUnwrap(state.currentSessionTurns.first)
        XCTAssertEqual(user.role, .user)
        await h.transport.emit(.completed(threadId: EngineHarness.chiefBot.threadId, runId: "second",
            userMessageId: nil, answerText: "Second"))
        await h.clock.waitUntil { await h.engine.currentState().replayID == "reply-second" }
        let updated = await h.engine.currentState()
        let second = try XCTUnwrap(updated.currentSessionTurns.last)
        XCTAssertEqual(updated.previousID, assistant.id)
        XCTAssertEqual([assistant, user, second].replyID(previous: true), assistant.id)
        XCTAssertEqual(PlaybackIntentProbe.resolve(.uncertain, words: "предыдущий ответ", played: nil), .previousReply)
        XCTAssertEqual(VoiceCommand.parse("previous"), .previous)
        XCTAssertEqual(VoiceCommand.parse("повтори"), .replay)
    }

    /// Scenario 4: Reply arriving while user is actively speaking/drafting is held until user sends or pauses.
    func testScenario4_ReplyWhileUserSpeakingStaysSilentOnPause() async throws {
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
        XCTAssertEqual(stillListening.replayID, "reply-run-first")
        XCTAssertTrue(h.recorder.snapshot().contains { $0.kind == "earcon:replyWaiting" })
        XCTAssertFalse(h.recorder.snapshot().contains(where: { $0.kind == "earcon:preSpeechBeep" }))

        await h.engine.longPressOrb()
        await h.clock.settleTasks()
        XCTAssertFalse(h.recorder.snapshot().contains { $0.kind == "earcon:preSpeechBeep" })
        let pausedAfter = await h.engine.currentState()
        XCTAssertEqual(pausedAfter.phase, .paused(hasDraft: true, undoDiscardDeadline: nil))
        XCTAssertEqual(pausedAfter.liveDraftText, "Also check flights")
    }

    private actor IntentRecorder: PlaybackIntentClassifier, DictationClassifier {
        private(set) var recent: String?
        private(set) var starts: [String] = []
        private(set) var playback: [String] = []
        private var held: CheckedContinuation<DictationIntent, Never>?

        func dictationIntent(_ transcript: String, recentReply: String?) async throws -> DictationIntent {
            recent = recentReply
            starts.append(transcript)
            switch transcript {
            case "Hold this": return await withCheckedContinuation { held = $0 }
            case "Failure": throw URLError(.timedOut)
            case "uh yeah", "Oh, yes. Absolutely.", "Oh, yes. Absolutely. Over.": return .uncertain
            case "radio": return .background
            default: return .directed
            }
        }

        func release() {
            held?.resume(returning: .directed)
            held = nil
        }

        func playbackIntent(transcript: String, played: String?) async -> PlaybackIntent {
            playback.append(transcript)
            return playback.count == 1 ? .uncertain : .interrupt
        }
    }

    func testChiefRadioAnswerEscapesUncertainStartOnlyAfterQuestion() async throws {
        let intent = IntentRecorder()
        let h = await EngineHarness.make(playbackClassifier: intent)
        defer { Task { await h.engine.shutdown() } }
        await h.engine.tapOrb()
        let input = try XCTUnwrap(h.scribeFactory.latestSession)
        let answer = "Oh, yes. Absolutely. Over."
        await input.emit(.partial(answer))
        await h.clock.waitUntil { await intent.starts == [answer] }
        await h.clock.advance(by: 1)
        let hidden = await h.engine.currentState()
        XCTAssertTrue(hidden.liveDraftText.isEmpty)
        await input.emit(.partial(""))
        let question = "Is that enough of a breakthrough to cover?"
        await h.transport.emit(.completed(threadId: EngineHarness.chiefBot.threadId, runId: "q",
                                          userMessageId: nil, answerText: question))
        await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 0.12) }
        await h.clock.advance(by: 0.13)
        await h.clock.waitUntil { await h.engine.currentState().phase == .listening(hasDraft: false) }
        let live = try XCTUnwrap(h.scribeFactory.latestSession)
        await live.emit(.partial("Oh, yes. Absolutely."))
        await h.clock.waitUntil { await intent.recent == question }
        await live.emit(.partial(answer))
        await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 0.6) }
        await h.clock.advance(by: 0.61)
        await h.clock.waitUntil { await h.transport.dispatched.count == 1 }
        let sent = await h.transport.dispatched
        XCTAssertTrue(sent.first?.text.hasSuffix(answer) == true)
    }

    func testHiddenSpeechRevealsWholePrefixThenStopsChecking() async throws {
        let intent = IntentRecorder()
        let h = await EngineHarness.make(playbackClassifier: intent)
        defer { Task { await h.engine.shutdown() } }
        await h.engine.tapOrb()
        let scribe = try XCTUnwrap(h.scribeFactory.latestSession)
        await scribe.emit(.committed("uh yeah"))
        await h.clock.waitUntil { await intent.starts == ["uh yeah"] }
        await h.clock.advance(by: 2)
        let hidden = await h.engine.currentState()
        XCTAssertEqual(hidden.liveDraftText, "")
        XCTAssertEqual(hidden.liveDraftPreview, "")
        XCTAssertEqual(hidden.phase, .listening(hasDraft: false))
        await scribe.emit(.partial("check flights"))
        await h.clock.waitUntil { await h.engine.currentState().liveDraftText == "uh yeah check flights" }
        await scribe.emit(.committed("check flights tomorrow"))
        await scribe.emit(.partial("from Paris"))
        await h.clock.waitUntil { await h.engine.currentState().liveDraftPreview == "uh yeah check flights tomorrow from Paris" }
        let calls = await intent.starts
        XCTAssertEqual(calls, ["uh yeah", "uh yeah check flights"])
    }

    func testLateDictationDecisionCannotApproveRewriteOrSurviveStop() async throws {
        for stop in [false, true] {
            let intent = IntentRecorder()
            let h = await EngineHarness.make(playbackClassifier: intent)
            defer { Task { await h.engine.shutdown() } }
            await h.engine.tapOrb()
            let scribe = try XCTUnwrap(h.scribeFactory.latestSession)
            await scribe.emit(.partial("Hold this"))
            await h.clock.waitUntil { await intent.starts == ["Hold this"] }
            if stop {
                await h.engine.stopSession()
                await h.engine.tapOrb()
            } else {
                await scribe.emit(.partial("radio"))
                await h.clock.settleTasks()
            }
            await intent.release()
            if !stop { await h.clock.waitUntil { await intent.starts == ["Hold this", "radio"] } }
            await h.clock.settleTasks()
            let state = await h.engine.currentState()
            XCTAssertEqual(state.liveDraftText, "")
            XCTAssertEqual(state.phase, .listening(hasDraft: false))
        }
    }

    func testChangedCandidateClearsFailedReview() async throws {
        let intent = IntentRecorder()
        let h = await EngineHarness.make(playbackClassifier: intent)
        defer { Task { await h.engine.shutdown() } }
        await h.engine.tapOrb()
        let scribe = try XCTUnwrap(h.scribeFactory.latestSession)
        await scribe.emit(.partial("Failure"))
        await h.clock.waitUntil { await h.engine.currentState().activeError != nil }
        await scribe.emit(.partial("radio"))
        await h.clock.waitUntil { await intent.starts.count == 2 }
        let state = await h.engine.currentState()
        XCTAssertNil(state.activeError)
        XCTAssertEqual(state.liveDraftText, "")
        await h.engine.tapOrb()
        let stopped = await h.engine.currentState()
        XCTAssertEqual(stopped.liveDraftText, "")
    }

    func testUnsurePlaybackProbeAccumulatesTextWithoutResendingPCM() async throws {
        let intent = IntentRecorder()
        let h = await EngineHarness.make()
        defer { Task { await h.engine.shutdown() } }
        h.audioIO.appendInterruption(Data([2, 0]))
        let decision = Task {
            await PlaybackIntentProbe.decide(pcm: [Data([1, 0])], audio: h.audioIO,
                factory: h.scribeFactory, classifier: intent, played: "Monday")
        }
        await h.clock.waitUntil { h.scribeFactory.sessionCount == 1 }
        let probe = try XCTUnwrap(h.scribeFactory.latestSession)
        await probe.setAutoEmitOnCommit("Well")
        await h.clock.waitUntil { await intent.playback == ["Well"] }
        h.audioIO.appendInterruption(Data([3, 0]))
        await probe.setAutoEmitOnCommit("I meant Tuesday")
        let result = await decision.value
        let calls = await intent.playback
        let chunks = await probe.chunks
        XCTAssertEqual(result, .interrupt)
        XCTAssertEqual(calls, ["Well", "Well I meant Tuesday"])
        XCTAssertEqual(chunks, [Data([1, 0, 2, 0]), Data([3, 0])])
    }

    func testCommentaryResumesCaptureBetweenUpdatesAndDoesNotSettleRun() async throws {
        let h = await EngineHarness.make()
        defer { Task { await h.engine.shutdown() } }
        await h.engine.tapOrb()
        let scribe = try XCTUnwrap(h.scribeFactory.latestSession)
        await scribe.emit(.committed("Check flights"))
        await h.clock.waitUntil { await h.engine.currentState().liveDraftText == "Check flights" }
        await h.engine.tapOrb()
        let sent = await h.transport.dispatched
        let id = try XCTUnwrap(sent.first?.messageId)
        let thread = EngineHarness.chiefBot.threadId
        await h.transport.emit(.working(threadId: thread, runId: "real", userMessageId: id))
        for (i, text) in ["Checking flights.", "Found two options.", "Tuesday."].enumerated() {
            let event: T3RunEvent = i == 2
                ? .completed(threadId: thread, runId: "real", userMessageId: id, answerText: text)
                : .commentary(threadId: thread, runId: "real", userMessageId: id, messageId: String(i), text: text)
            if i == 0 { await h.tts.delayFirstPCM() }
            await h.transport.emit(event)
            await h.transport.emit(event)
            if i == 0 {
                await h.clock.waitUntil { await h.tts.waitingForFirstPCM }
                await h.clock.advance(by: 6)
                XCTAssertFalse(h.recorder.snapshot().contains { $0.kind == "softTick" })
                await h.tts.releaseFirstPCM()
            } else {
                await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 0.12) }
            }
            await h.clock.advance(by: 1)
            await h.clock.waitUntil {
                let state = await h.engine.currentState()
                return state.isCapturing && h.recorder.snapshot().filter { $0.kind == "ttsPlay:end" }.count == i + 1
            }
            let state = await h.engine.currentState()
            XCTAssertEqual(state.isBusy, i < 2)
            if i == 0 {
                await h.clock.waitUntil {
                    if case .working = await h.engine.currentState().phase { return true }
                    return false
                }
                await h.clock.advance(by: 5)
                await h.clock.waitUntil { h.recorder.snapshot().contains { $0.kind == "softTick" } }
            }
            XCTAssertEqual(state.currentSessionTurns.filter { $0.fullText == text }.count, 1)
        }
        XCTAssertEqual(h.recorder.snapshot().filter { $0.kind == "ttsPlay:start" }.count, 3)
    }

    func testInterimSpeechRespectsDraftStopAndPlay() async throws {
        for mode in ["draft", "stop", "once"] {
            let h = await EngineHarness.make()
            defer { Task { await h.engine.shutdown() } }
            await h.engine.tapOrb()
            let scribe = try XCTUnwrap(h.scribeFactory.latestSession)
            await scribe.emit(.committed("Check flights"))
            await h.clock.waitUntil { await h.engine.currentState().liveDraftText == "Check flights" }
            await h.engine.tapOrb()
            let sent = await h.transport.dispatched
            let id = try XCTUnwrap(sent.first?.messageId)
            let thread = EngineHarness.chiefBot.threadId
            await h.transport.emit(.working(threadId: thread, runId: "run", userMessageId: id))
            await h.clock.waitUntil {
                if case .working("run", _) = await h.engine.currentState().phase { return true }
                return false
            }
            if mode == "once" {
                await h.engine.sendAndStop(awaitingOnly: true)
            } else if mode == "stop" {
                await h.engine.stopSession(signalStop: true)
            } else {
                let live = try XCTUnwrap(h.scribeFactory.latestSession)
                await live.emit(.partial("And hotels"))
                await h.clock.waitUntil { await h.engine.currentState().liveDraftText == "And hotels" }
            }
            await h.transport.emit(.commentary(threadId: thread, runId: "run", userMessageId: id,
                                              messageId: "a", text: "Checking."))
            await h.transport.emit(.completed(threadId: thread, runId: "run", userMessageId: id, answerText: "Tuesday."))
            await h.clock.waitUntil { !(await h.engine.currentState().isBusy) }
            if mode == "once" {
                await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 0.12) }
                await h.clock.advance(by: 0.12)
                await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 0.12) }
                await h.clock.advance(by: 0.2)
                await h.clock.waitUntil { await h.engine.currentState().phase == .idle }
                XCTAssertTrue(h.recorder.snapshot().contains { $0.kind == "tts:voice-chief:Tuesday." })
            } else {
                XCTAssertFalse(h.recorder.snapshot().contains { $0.kind == "earcon:preSpeechBeep" })
            }
            let state = await h.engine.currentState()
            XCTAssertEqual(state.liveDraftText, mode == "draft" ? "And hotels" : "")
            XCTAssertEqual(h.recorder.snapshot().contains { $0.kind == "tts:voice-chief:Checking." }, mode == "once")
        }
    }

    private struct IntentFixture: PlaybackIntentClassifier {
        func playbackIntent(transcript: String, played: String?) async -> PlaybackIntent {
            switch transcript {
            case "I got it": return .keepSpeaking
            case "Repeat that please": return .repeatReply
            default: return .interrupt
            }
        }
    }

    func testProbeKeepsAcknowledgmentThenInterruptsForCorrectionOrRepeatsLocally() async throws {
        for repeatIt in [false, true] {
            let h = await EngineHarness.make(playbackClassifier: IntentFixture())
            defer { Task { await h.engine.shutdown() } }
            await h.engine.tapOrb()
            await h.tts.holdPlayback()
            await h.transport.emit(.completed(threadId: EngineHarness.chiefBot.threadId, runId: "held",
                userMessageId: nil, answerText: "Your meeting is on Monday."))
            await h.clock.waitUntil {
                h.recorder.snapshot().contains { $0.kind == "earcon:preSpeechBeep" } && h.clock.pendingSleeperCount > 0
            }
            await h.clock.advance(by: 0.2)
            await h.clock.waitUntil { h.recorder.snapshot().contains { $0.kind == "ttsPlay:start" } }
            func speak(_ text: String) async throws {
                let old = h.scribeFactory.sessionCount
                let task = Task { await h.engine.handleBargeInSpeechConfirmed(bufferedPCM: [Data([1, 0])]) }
                await h.clock.waitUntil { h.scribeFactory.sessionCount > old }
                let probe = try XCTUnwrap(h.scribeFactory.latestSession)
                await probe.setAutoEmitOnCommit(text)
                await task.value
            }
            try await speak("I got it")
            let stillPlaying = await h.engine.currentState()
            XCTAssertEqual(stillPlaying.phase, .speaking(replyId: "reply-held"))
            XCTAssertTrue(stillPlaying.liveDraftText.isEmpty)
            try await speak(repeatIt ? "Repeat that please" : "Wait I meant Tuesday")
            let result = await h.engine.currentState()
            if repeatIt {
                await h.clock.waitUntil { h.recorder.snapshot().filter { $0.kind == "earcon:preSpeechBeep" }.count == 2 }
                XCTAssertEqual(result.phase, .speaking(replyId: "reply-held"))
            } else {
                XCTAssertTrue(result.isCapturing)
                XCTAssertEqual(result.phase, .listening(hasDraft: false))
            }
            let sent = await h.transport.dispatched
            XCTAssertTrue(sent.isEmpty)
        }
    }

    func testRepeatAfterPlaybackReplaysLocally() async throws {
        let h = await EngineHarness.make()
        defer { Task { await h.engine.shutdown() } }
        try await playReply(h, text: "Here is your agenda")
        let scribe = try XCTUnwrap(h.scribeFactory.latestSession)
        await scribe.emit(.partial("Repeat"))
        await h.clock.waitUntil { await h.engine.currentState().liveDraftText == "Repeat" }
        await h.engine.evaluateGatekeeperOnPause()
        let state = await h.engine.currentState()
        XCTAssertEqual(state.phase, .speaking(replyId: "reply-reply"))
        XCTAssertTrue(state.liveDraftText.isEmpty)
        let sent = await h.transport.dispatched
        XCTAssertTrue(sent.isEmpty)
    }

    func testStablePreviewRemainsSeparateFromRawSend() async throws {
        let h = await EngineHarness.make()
        defer { Task { await h.engine.shutdown() } }
        await h.engine.tapOrb()
        let scribe = try XCTUnwrap(h.scribeFactory.latestSession)
        await scribe.emit(.partial("take the train"))
        await scribe.emit(.partial("book a flight"))
        await scribe.emit(.committed(""))
        await h.clock.waitUntil { await h.engine.currentState().liveDraftText == "book a flight" }
        let first = await h.engine.currentState()
        XCTAssertEqual(first.liveDraftPreview, "take the train")
        await scribe.emit(.partial("book a flight"))
        await h.clock.waitUntil { await h.engine.currentState().liveDraftPreview == "book a flight" }
        await scribe.emit(.partial("drive home"))
        await h.clock.waitUntil { await h.engine.currentState().liveDraftText == "drive home" }
        let last = await h.engine.currentState()
        XCTAssertEqual(last.liveDraftPreview, "book a flight")
        await h.engine.tapOrb()
        let sent = await h.transport.dispatched.last?.text
        XCTAssertTrue(sent?.contains("drive home") == true)
        XCTAssertFalse(sent?.contains("book a flight") == true)
    }

    func testHeadphoneRepetitionIsNotCheckedForEcho() async throws {
        let h = await EngineHarness.make(gatekeeperOutcome: .wait)
        defer { Task { await h.engine.shutdown() } }
        h.audioIO.needsEchoProtection = false
        try await playReply(h, text: "Yes Andrey", interrupt: true)
        let scribe = try XCTUnwrap(h.scribeFactory.latestSession)
        await scribe.emit(.partial("Yes Andrey"))
        await h.clock.waitUntil { await h.engine.currentState().liveDraftText == "Yes Andrey" }
        await h.engine.evaluateGatekeeperOnPause()
        XCTAssertNil(h.gatekeeper.lastExcerpt)
    }

    private func playReply(_ h: EngineHarness, text: String, interrupt: Bool = false) async throws {
        await h.engine.tapOrb()
        await h.tts.setTimingWords(text.split(separator: " ").map(String.init))
        if interrupt { await h.tts.holdPlayback() }
        await h.transport.emit(.completed(threadId: EngineHarness.chiefBot.threadId, runId: "reply",
            userMessageId: nil, answerText: text))
        await h.clock.waitUntil {
            h.recorder.snapshot().contains { $0.kind == "earcon:preSpeechBeep" } && h.clock.pendingSleeperCount > 0
        }
        await h.clock.advance(by: 0.2)
        await h.clock.waitUntil { h.recorder.snapshot().contains { $0.kind == "ttsPlay:start" } }
        if interrupt { await h.engine.handleBargeInSpeechConfirmed(bufferedPCM: [Data([1, 0])]) }
        await h.clock.waitUntil {
            let state = await h.engine.currentState()
            return state.phase == .listening(hasDraft: false) && state.isCapturing
        }
    }

    func testEchoDuringInterruptionAndNormalTailResetsOnlyRecognition() async throws {
        for interrupt in [false, true] {
            let h = await EngineHarness.make(gatekeeperOutcome: .echoOnly)
            defer { Task { await h.engine.shutdown() } }
            try await playReply(h, text: "Loud and clear, Andrey", interrupt: interrupt)
            let echo = try XCTUnwrap(h.scribeFactory.latestSession)
            await echo.emit(.partial("Loud and clear, Andrey"))
            await h.clock.waitUntil { await h.engine.currentState().liveDraftText == "Loud and clear, Andrey" }
            await h.engine.evaluateGatekeeperOnPause()
            XCTAssertEqual(h.gatekeeper.lastExcerpt, "Loud and clear, Andrey")
            let clean = await h.engine.currentState()
            XCTAssertTrue(clean.isCapturing)
            XCTAssertEqual(clean.liveDraftPreview, "")
            XCTAssertEqual(clean.liveDraftText, "")
            XCTAssertTrue(h.audioIO.isCapturing)
            let next = try XCTUnwrap(h.scribeFactory.latestSession)
            XCTAssertFalse(next === echo)
            await h.clock.waitUntil { await next.started }
            await echo.emit(.committed("Loud and clear, Andrey"))
            await next.emit(.partial("Actual request"))
            await h.clock.waitUntil { await h.engine.currentState().liveDraftText == "Actual request" }
            await h.engine.tapOrb()
            let messages = await h.transport.dispatched
            XCTAssertEqual(messages.count, 1)
            XCTAssertTrue(messages.first?.text.hasSuffix("Actual request") == true)
        }
    }

    func testAndreSpellingVariantRequiresStrongEvidenceAndNoAdditionalWords() async throws {
        let answer = "Yes, Andrey. I got your whole phrase about fighting crosstalk, including the hesitation."
        for (transcript, outcome, expected) in [
            ("Yes, Andre, I-", GatekeeperOutcome.echoOnly, ""),
            ("Yes, Andre, I-", .send, "Yes, Andre, I-"),
            ("Yes, Andre, I disagree", .echoOnly, "Yes, Andre, I disagree"),
            ("Yes, Andre, I disagree", .mixedSend, "Yes, Andre, I disagree"),
            ("Yes, Andre", .echoOnly, "Yes, Andre"),
        ] {
            let h = await EngineHarness.make(gatekeeperOutcome: outcome)
            defer { Task { await h.engine.shutdown() } }
            try await playReply(h, text: answer, interrupt: true)
            let scribe = try XCTUnwrap(h.scribeFactory.latestSession)
            await scribe.emit(.partial(transcript))
            await h.clock.waitUntil { await h.engine.currentState().liveDraftText == transcript }
            await h.engine.evaluateGatekeeperOnPause()
            XCTAssertEqual(h.gatekeeper.lastExcerpt, "Yes, Andrey. I got your whole")
            let state = await h.engine.currentState()
            XCTAssertEqual(state.liveDraftText, expected)
            XCTAssertTrue(state.isCapturing)
            if outcome == .mixedSend {
                XCTAssertEqual(state.phase, .grace)
                await h.clock.waitUntil { h.clock.pendingSleeperCount > 0 }
                await h.clock.advance(by: 0.8)
                await h.clock.waitUntil { await h.transport.dispatched.count == 1 }
                let messages = await h.transport.dispatched
                XCTAssertEqual(messages.count, 1)
                XCTAssertTrue(messages.first?.text.hasSuffix(transcript) == true)
                XCTAssertTrue(messages.first?.text.contains("Ignore echoed fragments") == true)
            } else {
                XCTAssertEqual(state.phase, .listening(hasDraft: !expected.isEmpty))
                await h.clock.advance(by: 0.8)
                let messages = await h.transport.dispatched
                XCTAssertTrue(messages.isEmpty)
            }
        }
    }

    func testStopOnlyCannotCloseCaptureOrDeleteUnknownSpeech() async throws {
        let h = await EngineHarness.make(gatekeeperOutcome: .stopOnly)
        defer { Task { await h.engine.shutdown() } }
        try await playReply(h, text: "Hello", interrupt: true)
        let scribe = try XCTUnwrap(h.scribeFactory.latestSession)
        await scribe.emit(.partial("My next thought"))
        await h.clock.waitUntil { await h.engine.currentState().liveDraftText == "My next thought" }
        await h.engine.evaluateGatekeeperOnPause()
        let kept = await h.engine.currentState()
        XCTAssertEqual(kept.liveDraftText, "My next thought")
        XCTAssertTrue(kept.isCapturing)
        await scribe.emit(.partial("stop talking"))
        await h.clock.waitUntil { await h.engine.currentState().liveDraftText == "stop talking" }
        await h.engine.evaluateGatekeeperOnPause()
        let listening = await h.engine.currentState()
        XCTAssertEqual(listening.phase, .listening(hasDraft: false))
        XCTAssertTrue(listening.isCapturing)
        let next = try XCTUnwrap(h.scribeFactory.latestSession)
        await h.clock.waitUntil { await next.started }
        await next.emit(.partial("stop listening"))
        await h.clock.waitUntil { await h.engine.currentState().liveDraftText == "stop listening" }
        await h.engine.evaluateGatekeeperOnPause()
        let partialState = await h.engine.currentState()
        XCTAssertTrue(partialState.isCapturing)
        await next.emit(.committed("Stop listening."))
        await h.clock.waitUntil { await h.engine.currentState().liveDraftText == "Stop listening." }
        await h.engine.evaluateGatekeeperOnPause()
        let ended = await h.engine.currentState()
        XCTAssertEqual(ended.phase, .idle)
        XCTAssertFalse(ended.isCapturing)
        XCTAssertEqual(h.recorder.snapshot().filter { $0.kind == "earcon:sessionStopped" }.count, 1)
    }

    func testSpeechDuringSlowFirstPacketRetainsAnswerThroughPauseAndDiscard() async throws {
        let h = await EngineHarness.make()
        defer { Task { await h.engine.shutdown() } }
        await h.engine.tapOrb()
        await h.tts.delayFirstPCM()
        await h.transport.emit(.completed(threadId: EngineHarness.chiefBot.threadId, runId: "slow",
            userMessageId: nil, answerText: "Slow answer"))
        await h.clock.waitUntil { await h.tts.waitingForFirstPCM }
        await h.clock.advance(by: 0.2)
        let scribe = try XCTUnwrap(h.scribeFactory.latestSession)
        XCTAssertTrue(h.audioIO.isCapturing)
        await scribe.emit(.partial("Another thought"))
        await h.clock.waitUntil { await h.engine.currentState().liveDraftText == "Another thought" }
        await h.tts.releaseFirstPCM()
        await h.engine.longPressOrb()
        await h.engine.longPressOrb()
        await h.clock.advance(by: 6)
        XCTAssertFalse(h.recorder.snapshot().contains { $0.kind == "ttsPlay:start" })
        XCTAssertEqual(h.recorder.snapshot().filter { $0.kind == "earcon:preSpeechBeep" }.count, 1)
        await h.engine.tapOrb()
        await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 0.12) }
        XCTAssertEqual(h.recorder.snapshot().filter { $0.kind == "earcon:preSpeechBeep" }.count, 2)
        await h.clock.advance(by: 0.2)
        await h.clock.waitUntil { h.recorder.snapshot().contains { $0.kind == "ttsPlay:end" } }
        XCTAssertEqual(h.recorder.snapshot().filter { $0.kind == "ttsPlay:start" }.count, 1)
    }

    func testRetractionRestoresWorkAndRecognitionRetryKeepsAnswer() async throws {
        let h = await EngineHarness.make()
        defer { Task { await h.engine.shutdown() } }
        await h.engine.tapOrb()
        let first = try XCTUnwrap(h.scribeFactory.latestSession)
        await first.emit(.partial("Question"))
        await h.clock.waitUntil { await h.engine.currentState().liveDraftText == "Question" }
        await h.engine.tapOrb()
        let next = try XCTUnwrap(h.scribeFactory.latestSession)
        await h.clock.waitUntil { await next.started }
        await next.emit(.partial("Uh"))
        await h.clock.waitUntil { await h.engine.currentState().liveDraftText == "Uh" }
        await next.emit(.partial(""))
        await h.clock.waitUntil {
            if case .working = await h.engine.currentState().phase { return true }
            return false
        }
        let before = h.scribeFactory.sessionCount
        h.scribeFactory.failSessions(startingAt: before)
        await next.emit(.disconnected("lost"))
        await h.clock.waitUntil { h.scribeFactory.sessionCount >= before + 2 }
        await h.clock.settleTasks()
        guard case .working = await h.engine.currentState().phase else {
            return XCTFail("Recognition retry must keep the active run alive")
        }
        h.scribeFactory.failSessions(startingAt: nil)
        // The delayed replacement was already created during the outage.
        await h.scribeFactory.latestSession?.setShouldFailStart(false)
        await h.clock.advance(by: 1.1)
        await h.clock.waitUntil { await h.scribeFactory.latestSession?.started == true }
        await h.transport.emit(.completed(threadId: EngineHarness.chiefBot.threadId, runId: "held",
            userMessageId: await h.transport.dispatched.first?.messageId, answerText: "Answer"))
        await h.clock.waitUntil {
            h.recorder.snapshot().contains { $0.kind == "earcon:preSpeechBeep" } && h.clock.pendingSleeperCount > 0
        }
        await h.clock.advance(by: 0.2)
        await h.clock.waitUntil { h.recorder.snapshot().contains { $0.kind == "ttsPlay:end" } }
    }

    func testFalseOnsetDuringBeepReleasesHeldReplyOnce() async throws {
        let h = await EngineHarness.make()
        defer { Task { await h.engine.shutdown() } }
        await h.engine.tapOrb()
        let reply = T3RunEvent.completed(threadId: EngineHarness.chiefBot.threadId,
            runId: "one", userMessageId: nil, answerText: "Answer")
        await h.transport.emit(reply)
        await h.clock.waitUntil { h.recorder.snapshot().contains { $0.kind == "earcon:preSpeechBeep" } }
        XCTAssertTrue(h.audioIO.isCapturing)
        await h.engine.handleLocalSpeechOnset()
        await h.transport.emit(reply)
        await h.clock.advance(by: 0.5)
        XCTAssertTrue(h.audioIO.isCapturing)
        XCTAssertFalse(h.recorder.snapshot().contains { $0.kind == "ttsPlay:start" })
        await h.clock.advance(by: 0.5)
        XCTAssertEqual(h.recorder.snapshot().filter { $0.kind == "earcon:preSpeechBeep" }.count, 1)
        await h.clock.advance(by: 0.2)
        await h.clock.waitUntil { h.recorder.snapshot().contains { $0.kind == "ttsPlay:end" } }
        let state = await h.engine.currentState()
        XCTAssertEqual(state.currentSessionTurns.count, 1)
        XCTAssertEqual(h.recorder.snapshot().filter { $0.kind == "ttsPlay:start" }.count, 1)
    }

    func testInterruptedAudioReportedOnNextSend() async throws {
        let h = await EngineHarness.make()
        defer { Task { await h.engine.shutdown() } }
        await h.tts.holdPlayback()
        await h.engine.tapOrb()
        let first = try XCTUnwrap(h.scribeFactory.latestSession)
        await first.emit(.partial("First"))
        await h.clock.waitUntil { await h.engine.currentState().liveDraftText == "First" }
        await h.engine.tapOrb()
        let id = await h.transport.dispatched.first?.messageId
        await h.transport.emit(.completed(threadId: EngineHarness.chiefBot.threadId,
            runId: "first", userMessageId: id, answerText: "Long answer"))
        await h.clock.waitUntil {
            h.recorder.snapshot().contains { $0.kind == "earcon:preSpeechBeep" } && h.clock.pendingSleeperCount > 0
        }
        await h.clock.advance(by: 0.2)
        await h.clock.waitUntil { h.recorder.snapshot().contains { $0.kind == "ttsPlay:start" } }
        await h.engine.tapOrb()
        let interrupted = await h.engine.currentState()
        XCTAssertEqual(interrupted.lastSpokenTurnID, "reply-first")
        let second = try XCTUnwrap(h.scribeFactory.latestSession)
        await second.emit(.partial("Next"))
        await h.clock.waitUntil { await h.engine.currentState().liveDraftText == "Next" }
        await h.engine.tapOrb()
        let body = await h.transport.dispatched.last?.text
        XCTAssertTrue(body?.contains("heard only part") == true)
    }

    func testStopDuringAckKeepsFollowUpAndDoesNotRestartCapture() async throws {
        let h = await EngineHarness.make()
        defer { Task { await h.engine.shutdown() } }
        await h.engine.tapOrb()
        let scribe = try XCTUnwrap(h.scribeFactory.latestSession)
        await scribe.emit(.partial("Repeat"))
        await h.clock.waitUntil { await h.engine.currentState().liveDraftText == "Repeat" }
        await h.transport.setSuspendDispatch(true)
        let send = Task { await h.engine.tapOrb() }
        await h.clock.waitUntil { await h.transport.isDispatchSuspended }
        let second = try XCTUnwrap(h.scribeFactory.latestSession)
        await second.emit(.partial("Repeat"))
        await h.clock.waitUntil { await h.engine.currentState().liveDraftText == "Repeat" }
        await h.engine.stopSession()
        await h.transport.releaseSuspendedDispatch()
        await send.value
        let state = await h.engine.currentState()
        XCTAssertEqual(state.phase, .idle)
        XCTAssertEqual(state.liveDraftText, "Repeat")
        XCTAssertFalse(h.audioIO.isCapturing)
    }

    func testRetractionDuringFinalCommitSignalsFailureWithoutSending() async throws {
        let h = await EngineHarness.make()
        defer { Task { await h.engine.shutdown() } }
        await h.engine.tapOrb()
        let scribe = try XCTUnwrap(h.scribeFactory.latestSession)
        await scribe.setEmitCommitAutomatically(false)
        await scribe.emit(.partial("Never mind"))
        await h.clock.waitUntil { await h.engine.currentState().liveDraftText == "Never mind" }
        let send = Task { await h.engine.tapOrb() }
        await h.clock.waitUntil { await scribe.commitCount == 1 }
        await scribe.emit(.partial(""))
        await scribe.emit(.committed(""))
        await send.value
        await h.clock.advance(by: 6)
        let attempts = await h.transport.attemptedDispatches
        XCTAssertTrue(attempts.isEmpty)
        let state = await h.engine.currentState()
        XCTAssertNil(state.lastAcceptedMessageID)
        XCTAssertEqual(state.phase, .listening(hasDraft: false))
        XCTAssertTrue(h.recorder.snapshot().contains { $0.kind == "earcon:error" })
        XCTAssertFalse(h.recorder.snapshot().contains { $0.kind == "softTick" })
    }

    func testRetractedFollowUpResumesTicksDuringSlowAck() async throws {
        let h = await EngineHarness.make()
        defer { Task { await h.engine.shutdown() } }
        await h.engine.tapOrb()
        await h.scribeFactory.latestSession?.emit(.partial("Question"))
        await h.clock.waitUntil { await h.engine.currentState().liveDraftText == "Question" }
        await h.transport.setSuspendDispatch(true)
        let send = Task { await h.engine.tapOrb() }
        await h.clock.waitUntil { await h.transport.isDispatchSuspended }
        let next = try XCTUnwrap(h.scribeFactory.latestSession)
        await next.emit(.partial("Uh"))
        await h.clock.waitUntil { await h.engine.currentState().liveDraftText == "Uh" }
        await next.emit(.partial(""))
        await h.clock.waitUntil { await h.engine.currentState().liveDraftText.isEmpty }
        await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 5) }
        XCTAssertFalse(h.clock.hasSleeper(dueIn: 1200))
        await h.clock.advance(by: 5)
        await h.clock.waitUntil { h.recorder.snapshot().contains { $0.kind == "softTick" } }
        await h.transport.releaseSuspendedDispatch()
        await send.value
    }

    func testOlderRunCannotSilenceOrStopPendingOneShot() async throws {
        for failed in [true, false] {
            let h = await EngineHarness.make()
            defer { Task { await h.engine.shutdown() } }
            let thread = EngineHarness.chiefBot.threadId
            await h.engine.tapOrb()
            await h.scribeFactory.latestSession?.emit(.partial("First"))
            await h.clock.waitUntil { await h.engine.currentState().liveDraftText == "First" }
            await h.engine.tapOrb()
            let first = await h.transport.dispatched.first?.messageId
            await h.transport.emit(.working(threadId: thread, runId: "old", userMessageId: first))
            await h.clock.waitUntil {
                if case .working("old", _) = await h.engine.currentState().phase { return true }
                return false
            }
            await h.scribeFactory.latestSession?.emit(.partial("Second"))
            await h.clock.waitUntil { await h.engine.currentState().liveDraftText == "Second" }
            await h.transport.setSuspendDispatch(true)
            let send = Task { await h.engine.sendAndStop() }
            await h.clock.waitUntil { await h.transport.isDispatchSuspended }
            await h.transport.emit(.queued(threadId: thread, runId: "old", userMessageId: nil, position: 1, held: true))
            await h.transport.emit(.waitingForApproval(threadId: thread, runId: "old", userMessageId: nil))
            if failed {
                await h.transport.emit(.failed(threadId: thread, runId: "old", userMessageId: nil, reason: "Old failure"))
            } else {
                await h.transport.emit(.completed(threadId: thread, runId: "old", userMessageId: nil, answerText: "Old reply"))
            }
            await h.clock.waitUntil { await !h.engine.currentState().isBusy }
            await h.clock.advance(by: 5)
            await h.clock.waitUntil { h.recorder.snapshot().contains { $0.kind == "softTick" } }
            XCTAssertFalse(h.recorder.snapshot().contains { $0.kind == "earcon:error" })
            await h.transport.releaseSuspendedDispatch()
            await send.value
            let state = await h.engine.currentState()
            XCTAssertTrue(state.isBusy)
            XCTAssertFalse(state.isCapturing)
            XCTAssertTrue(state.phase.isSessionActive)
        }
    }

    func testSendTicksSpanSlowAckAndStopAtFailure() async throws {
        for failed in [false, true] {
            let h = await EngineHarness.make()
            defer { Task { await h.engine.shutdown() } }
            await h.engine.tapOrb()
            let scribe = try XCTUnwrap(h.scribeFactory.latestSession)
            await scribe.setEmitCommitAutomatically(false)
            await scribe.emit(.partial("Question"))
            await h.clock.waitUntil { await h.engine.currentState().liveDraftText == "Question" }
            await h.transport.setSuspendDispatch(true)
            let send = Task { await h.engine.tapOrb() }
            await h.clock.waitUntil { await scribe.commitCount == 1 }
            await h.clock.waitUntil { h.recorder.snapshot().contains { $0.kind == "earcon:sent" } }
            await h.clock.advance(by: 0.25)
            await scribe.emit(.committed("Question"))
            await h.clock.waitUntil { await h.transport.isDispatchSuspended }
            let pending = await h.engine.currentState()
            let id = try XCTUnwrap(pending.sendingMessageID)
            XCTAssertNil(pending.lastAcceptedMessageID)
            await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 4.75) }
            await h.clock.advance(by: 4.75)
            await h.clock.waitUntil { h.recorder.snapshot().contains { $0.kind == "softTick" } }
            await h.clock.advance(by: 2)
            if failed {
                await h.transport.emit(.failed(threadId: EngineHarness.chiefBot.threadId,
                    runId: "failed", userMessageId: id, reason: "Request failed"))
                await h.clock.waitUntil { h.recorder.snapshot().contains { $0.kind == "earcon:error" } }
            }
            await h.transport.releaseSuspendedDispatch()
            await send.value
            let accepted = await h.engine.currentState()
            XCTAssertEqual(accepted.lastAcceptedMessageID, id)
            await h.clock.advance(by: 3)
            let events = h.recorder.snapshot()
            XCTAssertEqual(events.filter { $0.kind == "earcon:sent" }.map(\.time), [0])
            XCTAssertEqual(events.filter { $0.kind == "softTick" }.map(\.time), failed ? [5] : [5, 10])
            await h.engine.stopSession()
            await h.clock.advance(by: 6)
            XCTAssertFalse(h.recorder.snapshot().dropFirst(events.count).contains { $0.kind == "softTick" })
        }
    }

    func testMuteDuringOutgoingCommitKeepsSendAndEntersPlay() async throws {
        let h = await EngineHarness.make()
        defer { Task { await h.engine.shutdown() } }
        await h.engine.tapOrb()
        let input = try XCTUnwrap(h.scribeFactory.latestSession)
        await input.setEmitCommitAutomatically(false)
        await input.emit(.partial("First"))
        await h.clock.waitUntil { await h.engine.currentState().liveDraftText == "First" }
        let send = Task { await h.engine.tapOrb() }
        await h.clock.waitUntil { await input.commitCount == 1 }
        await h.engine.turnMicOff()
        await input.emit(.committed("First final"))
        await send.value
        let ui = await h.engine.currentState()
        XCTAssertTrue(ui.isPlayMode)
        XCTAssertFalse(ui.isCapturing)
        let sent = await h.transport.dispatched
        XCTAssertEqual(sent.count, 1)
        XCTAssertTrue(sent.first?.text.hasSuffix("First final") == true)
    }

    func testContinuousCaptureDuringCommitAndAck() async throws {
        let h = await EngineHarness.make()
        defer { Task { await h.engine.shutdown() } }
        await h.engine.tapOrb()
        let scribe = try XCTUnwrap(h.scribeFactory.latestSession)
        await scribe.setEmitCommitAutomatically(false)
        await scribe.emit(.partial("First"))
        await h.clock.waitUntil { await h.engine.currentState().liveDraftText == "First" }
        await h.transport.setSuspendDispatch(true)
        let baseline = h.recorder.snapshot().count
        let send = Task { await h.engine.tapOrb() }
        await h.clock.waitUntil { await scribe.commitCount == 1 }
        await h.clock.waitUntil { h.recorder.snapshot().contains { $0.kind == "earcon:sent" } }
        XCTAssertTrue(h.audioIO.isCapturing)
        await h.engine.handleLocalSpeechOnset()
        h.audioIO.emitPCM(Data([1, 2]))
        let beforeCommit = await scribe.chunks
        XCTAssertTrue(beforeCommit.isEmpty)
        await scribe.emit(.committed("First final"))
        await h.clock.waitUntil { await h.transport.isDispatchSuspended }
        let next = try XCTUnwrap(h.scribeFactory.latestSession)
        XCTAssertFalse(next === scribe)
        await h.clock.waitUntil { await next.chunks == [Data([1, 2])] }
        let pending = await h.engine.currentState()
        let messageID = await h.transport.attemptedDispatches.last?.messageId
        XCTAssertEqual(pending.currentSessionTurns.map(\.fullText), ["First final"])
        XCTAssertEqual(pending.currentSessionTurns.first?.id, messageID)
        XCTAssertTrue(pending.liveDraftPreview.isEmpty)
        await scribe.emit(.committed("Stale final"))
        await next.emit(.partial("Second"))
        await h.clock.waitUntil { await h.engine.currentState().liveDraftText == "Second" }
        let followUp = await h.engine.currentState()
        XCTAssertEqual(followUp.currentSessionTurns, pending.currentSessionTurns)
        XCTAssertEqual(followUp.liveDraftPreview, "Second")
        await h.transport.releaseSuspendedDispatch()
        await send.value
        let state = await h.engine.currentState()
        XCTAssertEqual(state.liveDraftText, "Second")
        XCTAssertEqual(state.currentSessionTurns.map(\.fullText), ["First final"])
        XCTAssertEqual(state.currentSessionTurns.first?.id, messageID)
        XCTAssertFalse(h.recorder.snapshot().dropFirst(baseline).contains { $0.kind.hasPrefix("mic:") })
        await h.engine.stopSession()
        XCTAssertFalse(h.audioIO.isCapturing)
    }

    func testSteeredRunSpeaksOneCombinedAnswer() async throws {
        let h = await EngineHarness.make()
        defer { Task { await h.engine.shutdown() } }
        await h.engine.tapOrb()
        let thread = EngineHarness.chiefBot.threadId
        var last = ""
        for phrase in ["First question", "One more detail"] {
            await h.clock.settleTasks()
            let scribe = try XCTUnwrap(h.scribeFactory.latestSession)
            await scribe.emit(.partial(phrase))
            await h.clock.waitUntil { await h.engine.currentState().liveDraftText == phrase }
            await h.engine.tapOrb()
            await h.clock.settleTasks()
            let messages = await h.transport.dispatched
            last = try XCTUnwrap(messages.last?.messageId)
            await h.transport.emit(.working(threadId: thread, runId: "shared", userMessageId: last))
            await h.clock.settleTasks()
        }
        for _ in 0..<2 {
            await h.transport.emit(.completed(threadId: thread, runId: "shared",
                                              userMessageId: last, answerText: "Combined reply."))
        }
        await h.clock.waitUntil { h.recorder.snapshot().contains { $0.kind == "earcon:preSpeechBeep" } }
        let state = await h.engine.currentState()
        XCTAssertEqual(state.currentSessionTurns.filter { $0.role == .assistant }.count, 1)
        XCTAssertEqual(state.currentSessionTurns.filter { $0.role == .user }.count, 2)
        XCTAssertFalse(state.isBusy)
        XCTAssertEqual(h.recorder.snapshot().filter { $0.kind == "earcon:preSpeechBeep" }.count, 1)
    }

    func testScenario4b_UnheardAnswerStaysVisibleAndIsReportedOnFollowUp() async throws {
        let h = await EngineHarness.make()
        defer { Task { await h.engine.shutdown() } }

        await h.engine.tapOrb()
        await h.clock.settleTasks()
        let scribe1 = try XCTUnwrap(h.scribeFactory.latestSession)
        await scribe1.emit(.partial("First question"))
        await h.clock.waitUntil { await h.engine.currentState().liveDraftText == "First question" }
        await h.engine.tapOrb()
        await h.clock.settleTasks()

        XCTAssertTrue(h.audioIO.isCapturing)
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

        await h.engine.tapOrb()
        await h.clock.settleTasks()
        XCTAssertFalse(h.recorder.snapshot().contains { $0.kind == "earcon:preSpeechBeep" })
        let messages = await h.transport.dispatched
        XCTAssertTrue(messages.last?.text.contains("has not heard") == true)
        XCTAssertTrue(messages.last?.text.hasSuffix("Second question") == true)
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

        // An unrelated run is visible but does not signal a phone reply.
        await h.transport.emit(.completed(threadId: EngineHarness.chiefBot.threadId,
            runId: "run-bg-chief", userMessageId: nil, answerText: "Background chief update."))
        await h.clock.settleTasks()
        XCTAssertFalse(h.recorder.snapshot().contains { $0.kind == "earcon:otherChatReply" })

        // A parked draft still owns the mic when switching back. Keep the unread answer.
        await h.engine.selectBot(id: EngineHarness.chiefBot.id)
        await h.clock.advance(by: 0.2)
        XCTAssertFalse(h.recorder.snapshot().contains { $0.kind == "tts:voice-chief:Background chief update." })
        let backOnChief = await h.engine.currentState()
        XCTAssertEqual(backOnChief.activeBot?.id, EngineHarness.chiefBot.id)
        XCTAssertEqual(backOnChief.liveDraftText, "Draft for chief")
        let clearedPill = try XCTUnwrap(backOnChief.bots.first(where: { $0.id == EngineHarness.chiefBot.id }))
        XCTAssertFalse(clearedPill.hasUnreadReply)
    }

    /// Scenario 6: Preflight reachability — Skiros reachable + T3 host unreachable ->
    /// "Agent request failed, holding your message"; neither reachable ->
    /// "Offline", draft preserved.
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
        XCTAssertTrue(asleep.recorder.snapshot().contains(where: { $0.kind == "narrator:Agent request failed, holding your message" }))

        // Case B: Neither reachable (Offline) at session start
        let offline = await EngineHarness.make(connected: false, reachabilityStatus: .offline)
        defer { Task { await offline.engine.shutdown() } }

        await offline.engine.tapOrb()
        await offline.clock.settleTasks()

        let offlineState = await offline.engine.currentState()
        XCTAssertEqual(offlineState.phase, .offline(reason: .networkDown, hasDraft: false))
        XCTAssertTrue(offline.recorder.snapshot().contains(where: { $0.kind == "earcon:error" }))
        XCTAssertTrue(offline.recorder.snapshot().contains(where: { $0.kind == "narrator:Offline" }))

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

    func testPlayHasNoIdleDeadlineAfterMicOffOrDuringLongRun() async throws {
        for waiting in [false, true] {
            let h = await EngineHarness.make()
            defer { Task { await h.engine.shutdown() } }
            var owner: String?
            if waiting {
                owner = try await sendQuestion(h, play: true)
            } else {
                await h.engine.tapOrb()
                await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 1200) }
                await h.engine.sendAndStop()
            }
            XCTAssertFalse(h.clock.hasSleeper(dueIn: 1200))
            await h.clock.advance(by: 7200)
            let state = await h.engine.currentState()
            XCTAssertTrue(state.isPlayMode)
            XCTAssertFalse(state.isCapturing)
            XCTAssertEqual(state.isBusy, waiting)
            if let owner {
                await h.transport.emit(.completed(threadId: EngineHarness.chiefBot.threadId, runId: "run",
                                                  userMessageId: owner, answerText: "Ready"))
            } else {
                await h.transport.snapshot([historyRow("new", "Ready")], fresh: ["new"])
            }
            await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 0.12) }
            await h.clock.advance(by: 0.12)
            await h.clock.waitUntil { h.recorder.snapshot().contains { $0.kind == "ttsPlay:end" } }
            let after = await h.engine.currentState()
            XCTAssertTrue(after.isPlayMode)
            XCTAssertFalse(after.isCapturing)
            XCTAssertFalse(h.recorder.snapshot().contains { $0.kind == "narrator:Mic off" })
        }
    }

    func testTwentyMinuteMicCutoffPreservesDraftAndDiscardUndoWindow() async throws {
        let empty = await EngineHarness.make()
        defer { Task { await empty.engine.shutdown() } }

        await empty.engine.tapOrb()
        await empty.clock.waitUntil { empty.clock.hasSleeper(dueIn: 1200) }
        await empty.clock.advance(by: 1199)
        let beforeCutoff = await empty.engine.currentState()
        XCTAssertEqual(beforeCutoff.phase, .listening(hasDraft: false))

        await empty.clock.advance(by: 1.0)
        await empty.clock.waitUntil { empty.audioIO.deactivatedCount > 0 }
        let emptyPaused = await empty.engine.currentState()
        XCTAssertEqual(emptyPaused.phase, .paused(hasDraft: false, undoDiscardDeadline: nil))
        XCTAssertTrue(empty.recorder.snapshot().contains(where: { $0.kind == "narrator:Mic off" }))
        XCTAssertGreaterThan(empty.audioIO.deactivatedCount, 0)

        let drafted = await EngineHarness.make()
        defer { Task { await drafted.engine.shutdown() } }

        await drafted.engine.tapOrb()
        await drafted.clock.settleTasks()
        let scribe = try XCTUnwrap(drafted.scribeFactory.latestSession)
        await scribe.emit(.partial("Important thought to keep"))
        await drafted.clock.waitUntil {
            await drafted.engine.currentState().liveDraftText == "Important thought to keep"
        }

        await drafted.clock.waitUntil { drafted.clock.hasSleeper(dueIn: 1200) }
        await drafted.clock.advance(by: 1199)
        let beforeDraftCutoff = await drafted.engine.currentState()
        XCTAssertEqual(beforeDraftCutoff.phase, .listening(hasDraft: true))

        await drafted.clock.advance(by: 1.0)
        await drafted.clock.waitUntil { await drafted.engine.currentState().phase == .paused(hasDraft: true, undoDiscardDeadline: nil) }
        let draftPaused = await drafted.engine.currentState()
        XCTAssertEqual(draftPaused.phase, .paused(hasDraft: true, undoDiscardDeadline: nil))
        XCTAssertEqual(draftPaused.orbLabel, "Paused · draft kept")
        XCTAssertEqual(draftPaused.liveDraftText, "Important thought to keep")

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

        await h.clock.waitUntil { await h.engine.currentState().lastSpokenTurnID == "reply-run-screen-only" }
        // Verify UI state has full text (including URL without raw tags) while TTS spoke ONLY spoken text!
        let afterReply = await h.engine.currentState()
        let replyTurn = try XCTUnwrap(afterReply.currentSessionTurns.first(where: { $0.role == .assistant }))
        XCTAssertTrue(replyTurn.fullText.contains("https://example.invalid/build/42"))
        XCTAssertFalse(replyTurn.fullText.contains("<screen_only>"))
        XCTAssertEqual(replyTurn.spokenText, "Deploy succeeded cleanly.")

        XCTAssertEqual(afterReply.lastSpokenTurnID, replyTurn.id)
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
    func testSilentStopAfterActionButtonLaunch() async {
        let h = await EngineHarness.make()
        defer { Task { await h.engine.shutdown() } }
        await h.engine.pressActionButton()
        XCTAssertTrue(h.audioIO.isCapturing)
        await h.engine.stopSession(preserveDraft: true, signalStop: false)
        XCTAssertFalse(h.audioIO.isCapturing)
        XCTAssertFalse(h.recorder.snapshot().contains { $0.kind == "earcon:sessionStopped" })
    }

    func testFlashStopWhileActionButtonConnectsDoesNotReopenMic() async {
        let h = await EngineHarness.make()
        defer { Task { await h.engine.shutdown() } }
        await h.transport.setConnected(false)
        await h.transport.setSuspendConnect(true)
        let launch = Task { await h.engine.pressActionButton() }
        await h.clock.waitUntil { await h.transport.isConnectSuspended }
        await h.engine.stopSession(preserveDraft: true)
        await h.transport.setSuspendConnect(false)
        await h.transport.releaseSuspendedConnect()
        await launch.value
        let state = await h.engine.currentState()
        XCTAssertEqual(state.phase, .idle)
        XCTAssertFalse(state.isCapturing)
        XCTAssertFalse(state.isPlayMode)
        XCTAssertFalse(h.audioIO.isCapturing)
    }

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

        // Socket #2 listens while the bot works. Socket #3 listens after playback.
        await clock.waitUntil { await wsFactory.socketCount == 2 }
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

        await clock.waitUntil { await wsFactory.socketCount == 3 }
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
        await idleHarness.clock.waitUntil { idleHarness.clock.hasSleeper(dueIn: 1200) }
        await idleHarness.clock.advance(by: 1200)
        await idleHarness.clock.waitUntil { idleHarness.audioIO.deactivatedCount > 0 }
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
        XCTAssertEqual(offlineState.liveDraftPreview, "Retry idempotently")
        XCTAssertTrue(offlineState.currentSessionTurns.isEmpty)
        XCTAssertTrue(h2.recorder.snapshot().contains { $0.kind == "earcon:error" })
        await h2.clock.advance(by: 6)
        XCTAssertFalse(h2.recorder.snapshot().contains { $0.kind == "softTick" })

        // Come back online and tap Retry -> must reuse the EXACT same (commandId, messageId)!
        h2.reachability.setStatus(.online)
        await h2.transport.setShouldFailDispatch(false)
        await h2.engine.tapOrb()
        await h2.clock.settleTasks()

        XCTAssertEqual(h2.recorder.snapshot().filter { $0.kind == "earcon:sent" }.count, 1)
        let attempts = seenIDs.snapshot()
        let retried = await h2.engine.currentState()
        XCTAssertEqual(retried.currentSessionTurns.map(\.id), [attempts[0].messageId])
        XCTAssertTrue(retried.liveDraftText.isEmpty)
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
        await h.clock.waitUntil { await h.transport.dispatched.count == 2 }

        // Run A completes while Run B is STILL queued!
        await h.transport.emit(.completed(
            threadId: EngineHarness.chiefBot.threadId,
            runId: "run-A",
            userMessageId: msgA,
            answerText: "Task A finished."
        ))
        await h.clock.waitUntil {
            if case .queued(let id, _, _) = await h.engine.currentState().phase, id == "run-B" {
                return true
            }
            return false
        }

        XCTAssertFalse(h.recorder.snapshot().contains { $0.kind == "earcon:preSpeechBeep" })
        let afterRunA = await h.engine.currentState()
        XCTAssertTrue(afterRunA.isBusy, "Bot must stay busy while Run B is still queued")
        if case .queued(let runId, _, _) = afterRunA.phase {
            XCTAssertEqual(runId, "run-B")
        } else {
            XCTFail("Expected .queued(run-B) after Run A finished speaking, got \(afterRunA.phase)")
        }

        // Queue progress must not leak into recognition.
        let queuedAnnouncements = h.recorder.snapshot().filter { $0.kind == "narrator:Chief is busy, I queued it" }
        XCTAssertEqual(queuedAnnouncements.count, 0)
    }

    /// Finding #8: Stopped (`.idle`) session MUST NEVER speak a late-arriving reply,
    /// AND switching bots while `.idle` preserves unread replies!
    func testStoppedSelectedChatHasNoUnreadDot() async throws {
        let h = await EngineHarness.make()
        defer { Task { await h.engine.shutdown() } }

        // User stops session -> `.idle`
        let initialPhase = await h.engine.currentState().phase
        XCTAssertEqual(initialPhase, .idle)

        // Late reply arrives while `.idle` -> MUST stay completely silent and remain visible.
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
        XCTAssertFalse(chiefPill1.hasUnreadReply)

        // Switching back must not create an unread marker.
        await h.engine.selectBot(id: EngineHarness.patientBot.id)
        await h.engine.selectBot(id: EngineHarness.chiefBot.id)
        let backIdleState = await h.engine.currentState()
        XCTAssertEqual(backIdleState.phase, .idle)
        let chiefPill2 = try XCTUnwrap(backIdleState.bots.first(where: { $0.id == EngineHarness.chiefBot.id }))
        XCTAssertFalse(chiefPill2.hasUnreadReply)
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
        await h.clock.waitUntil { await h.transport.reconnectCount == 2 && h.clock.pendingSleeperCount > 0 }
        await h.clock.advance(by: 1.0)
        await h.clock.waitUntil { await h.transport.reconnectCount == 3 && h.clock.pendingSleeperCount > 0 }
        await h.clock.advance(by: 2.0)
        await h.clock.waitUntil { await h.transport.reconnectCount == 4 && h.clock.pendingSleeperCount > 0 }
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
        await h.clock.advance(by: 6)
        let addedEvents = Array(h.recorder.snapshot().dropFirst(baselineCount))
        XCTAssertFalse(addedEvents.contains { $0.kind == "softTick" })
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
            await h.clock.waitUntil { await h.engine.currentState().lastAcceptedMessageID == msg.messageId }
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

        let pending = await h.engine.currentState()
        XCTAssertEqual(pending.currentSessionTurns.map(\.id), [msg.messageId])
        XCTAssertEqual(pending.sendingMessageID, msg.messageId)
        XCTAssertNil(pending.lastAcceptedMessageID)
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

        let early = await h.engine.currentState()
        XCTAssertNil(early.sendingMessageID)
        XCTAssertEqual(early.lastAcceptedMessageID, msg.messageId)
        XCTAssertEqual(early.currentSessionTurns.map(\.id), [msg.messageId, "reply-run-fast"])
        // Now ACK resolves -> must NOT recreate phantom `.working` run!
        await h.transport.releaseSuspendedDispatch()
        await sendTask.value
        await h.clock.settleTasks()

        let state = await h.engine.currentState()
        XCTAssertEqual(state.currentSessionTurns, early.currentSessionTurns)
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
    func testPatientExplicitHandoffSurvivesShortStableWindow() async throws {
        for ending in ["Go ahead.", "Go ahead. Go ahead.", "Send it.", "Давай."] {
            let h = await EngineHarness.make(initialBotId: EngineHarness.patientBot.id, gatekeeperOutcome: .send)
            await h.engine.tapOrb()
            let scribe = try XCTUnwrap(h.scribeFactory.latestSession)
            let text = "I've finished my thought. " + ending
            XCTAssertTrue(TurnEndRules.requestsEarlyEvaluation(text))
            await scribe.emit(.partial(text))
            await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 0.85) }
            await h.clock.advance(by: 0.86)
            await h.clock.waitUntil { await h.engine.currentState().phase == .grace }
            await h.clock.advance(by: 0.61)
            await h.clock.waitUntil { await h.transport.dispatched.count == 1 }
            await h.engine.shutdown()
        }
    }

    func testPatientHandoffContinuationCancelsAndRestoresReflectivePause() async throws {
        let h = await EngineHarness.make(initialBotId: EngineHarness.patientBot.id, gatekeeperOutcome: .send)
        defer { Task { await h.engine.shutdown() } }
        await h.engine.tapOrb()
        let scribe = try XCTUnwrap(h.scribeFactory.latestSession)
        await scribe.emit(.partial("My plan. Go ahead."))
        await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 0.85) }
        await h.clock.advance(by: 0.86)
        await h.clock.waitUntil { await h.engine.currentState().phase == .grace }
        for text in ["My plan. Go ahead and wait.", "Don't send it.", "I said ‘go ahead’.", "Should I go ahead?"] {
            await scribe.emit(.partial(text))
            await h.clock.waitUntil { await h.engine.currentState().liveDraftText == text }
            await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 2.5) }
            await h.clock.advance(by: 1.6)
            let count = await h.transport.dispatched.count
            XCTAssertEqual(count, 0)
        }
    }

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

    func testManualPauseStopsCaptureSilently() async throws {
        let h = await EngineHarness.make()
        defer { Task { await h.engine.shutdown() } }
        await h.engine.tapOrb()
        let scribe = try XCTUnwrap(h.scribeFactory.latestSession)
        await scribe.emit(.partial("Keep my draft"))
        await h.clock.waitUntil { await h.engine.currentState().liveDraftText == "Keep my draft" }
        await h.engine.longPressOrb()
        let state = await h.engine.currentState()
        XCTAssertEqual(state.phase, .paused(hasDraft: true, undoDiscardDeadline: nil))
        XCTAssertFalse(state.isCapturing)
        XCTAssertFalse(h.recorder.snapshot().contains { $0.kind.hasPrefix("narrator:") })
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

        // An automatic timeout announces the mic cutoff after a draft has been idle for 20 minutes.
        h.audioCues.suspendNextNarrator(matching: "Mic off")
        await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 1200) }
        let pauseTask = Task { await h.clock.advance(by: 1200) }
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
        await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 0.5) }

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
        XCTAssertEqual(h2Dispatched[0].text, firstAttempts[0].text)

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

extension VoiceSessionEngineTests {
    func testPlayingTurnWaitsForPCMAndRejectsOldStartAfterReplay() async throws {
        let h = await EngineHarness.make(historyCount: 2)
        defer { Task { await h.engine.shutdown() } }
        await h.tts.holdPlayback()
        h.audioIO.deferNextStart()
        await h.engine.replayTurn(id: "bot-chief-0")
        await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 0.12) }
        await h.clock.advance(by: 0.12)
        await h.clock.waitUntil { h.recorder.snapshot().contains { $0.kind == "ttsPlay:start" } }
        let start = try XCTUnwrap(h.audioIO.takeStart())
        let preparing = await h.engine.currentState()
        XCTAssertEqual(preparing.phase, .speaking(replyId: "bot-chief-0"))
        XCTAssertNil(preparing.playingTurnID)
        await start()
        let playing = await h.engine.currentState()
        XCTAssertEqual(playing.playingTurnID, "bot-chief-0")
        await h.engine.replayTurn(id: "bot-chief-0")
        await start()
        let restarted = await h.engine.currentState()
        XCTAssertNil(restarted.playingTurnID)
        await h.engine.stopSession()
        let stopped = await h.engine.currentState()
        XCTAssertNil(stopped.playingTurnID)
    }

    func testPlayingTurnNarratorClearsBetweenQueuedReplies() async throws {
        let h = await EngineHarness.make()
        defer { Task { await h.engine.shutdown() } }
        let a = historyRow("a", "First")
        let b = historyRow("b", "Second")
        await h.transport.snapshot([a, b])
        await h.tts.setShouldFail(true)
        await h.engine.replayTurn(id: a.id)
        for row in [a, b] {
            await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 0.12) }
            let cue = await h.engine.currentState()
            XCTAssertNil(cue.playingTurnID)
            XCTAssertEqual(cue.phase, .speaking(replyId: row.id))
            h.audioCues.suspendNextNarrator(matching: row.fullText)
            await h.clock.advance(by: 0.12)
            await h.clock.waitUntil { h.audioCues.isNarratorSuspended }
            let playing = await h.engine.currentState()
            XCTAssertEqual(playing.playingTurnID, row.id)
            h.audioCues.releaseSuspendedNarrator()
        }
        await h.clock.waitUntil { await h.engine.currentState().phase == .idle }
        let finished = await h.engine.currentState()
        XCTAssertNil(finished.playingTurnID)
        XCTAssertEqual(finished.lastSpokenTurnID, b.id)
    }

    func testReplayNavigationLatestFollowsNewRepliesDuringPlayback() async throws {
        let h = await EngineHarness.make()
        defer { Task { await h.engine.shutdown() } }
        let first = historyRow("a", "First")
        let second = historyRow("b", "Second")
        let live = historyRow("c", "Latest")
        let user = VoiceTurn(role: .user, botId: first.botId, fullText: "Question",
                             spokenText: "Question", createdAt: .distantPast)
        let silent = historyRow("silent", "  ")
        await h.transport.snapshot([user, silent])
        let unplayable = await h.engine.currentState()
        XCTAssertNil(unplayable.latestID)

        await h.transport.snapshot([first, second, user, silent])
        let history = await h.engine.currentState()
        XCTAssertEqual(history.latestID, second.id)
        await h.tts.holdPlayback()
        await h.engine.replayTurn(id: first.id)
        await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 0.12) }
        await h.clock.advance(by: 0.12)
        await h.clock.waitUntil { await h.engine.currentState().playingTurnID == first.id }

        await h.transport.snapshot([first, second, live, user, silent], fresh: ["c"])
        let playing = await h.engine.currentState()
        XCTAssertEqual(playing.replayID, first.id)
        XCTAssertEqual(playing.nextID, second.id)
        XCTAssertEqual(playing.latestID, live.id)
        await h.engine.replayTurn(id: try XCTUnwrap(playing.latestID))
        let selected = await h.engine.currentState()
        XCTAssertEqual(selected.replayID, live.id)
        XCTAssertNil(selected.nextID)
        XCTAssertEqual(selected.previousID, second.id)
    }

    func testReplayNavigationWalksBothWaysAndContinuesThroughLatest() async throws {
        for mode in ["stopped", "play", "listening", "paused"] {
            let h = await EngineHarness.make()
            defer { Task { await h.engine.shutdown() } }
            let a = historyRow("a", "First")
            let b = historyRow("b", "▶ Second")
            let c = historyRow("c", "Third")
            let user = VoiceTurn(role: .user, botId: a.botId, fullText: "Question",
                                 spokenText: "Question", createdAt: .distantPast)
            let silent = VoiceTurn(role: .assistant, botId: a.botId, fullText: "Details",
                                   spokenText: "  ", createdAt: .distantPast)
            await h.transport.snapshot([a, user, b, silent, c, user, silent])
            if mode == "play" { await h.engine.startPlayMode() }
            if mode == "listening" || mode == "paused" { await h.engine.tapOrb() }
            if mode == "paused" { await h.engine.longPressOrb() }
            let initial = await h.engine.currentState()
            XCTAssertEqual(initial.replayID, c.id)
            XCTAssertNil(initial.nextID)
            for id in [b.id, a.id, b.id] {
                let state = await h.engine.currentState()
                let target = state.replayID == a.id ? state.nextID : state.previousID
                XCTAssertEqual(target, id)
                await h.engine.replayTurn(id: try XCTUnwrap(target))
                let selected = await h.engine.currentState()
                XCTAssertEqual(selected.replayID, id)
                XCTAssertEqual(selected.previousID, id == a.id ? nil : a.id)
                XCTAssertEqual(selected.nextID, id == a.id ? b.id : c.id)
            }
            let start = h.recorder.snapshot().count
            for id in [b.id, c.id] {
                await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 0.12) }
                let current = await h.engine.currentState()
                XCTAssertEqual(current.replayID, id)
                XCTAssertFalse(current.isCapturing)
                await h.clock.advance(by: 0.12)
            }
            await h.clock.waitUntil { await h.engine.currentState().phase == initial.phase }
            let final = await h.engine.currentState()
            XCTAssertEqual(final.isPlayMode, mode == "play")
            XCTAssertEqual(final.isCapturing, mode == "listening")
            XCTAssertEqual(final.replayID, c.id)
            let events = h.recorder.snapshot().dropFirst(start).map(\.kind)
            XCTAssertEqual(events.filter { $0 == "ttsPlay:start" }.count, 2)
            XCTAssertEqual(events.filter { $0 == "mic:start" }.count, mode == "listening" ? 1 : 0)
            let calls = await h.tts.calls
            XCTAssertEqual(calls.suffix(2).map(\.text), ["Second", "Third"])
        }
    }

    func testReplayNavigationNewerFlickWinsDuringAudioTeardown() async throws {
        let h = await EngineHarness.make(historyCount: 4)
        defer { Task { await h.engine.shutdown() } }
        await h.engine.startPlayMode()
        h.audioIO.onNextMonitorStop {
            let during = await h.engine.currentState()
            XCTAssertEqual(during.replayID, "bot-chief-2")
            if let earlier = during.previousID { await h.engine.replayTurn(id: earlier) }
        }
        await h.engine.replayTurn(id: "bot-chief-2")
        await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 0.12) }
        let selected = await h.engine.currentState()
        XCTAssertEqual(selected.replayID, "bot-chief-1")
        XCTAssertEqual(selected.nextID, "bot-chief-2")
        let calls = await h.tts.calls
        XCTAssertEqual(calls.map(\.text), ["Answer 1"])
        await h.engine.stopSession()
        await h.clock.advance(by: 1)
        XCTAssertFalse(h.recorder.snapshot().contains { $0.kind == "ttsPlay:start" })
    }

    func testReplayNavigationReplacesQueuedSpeechThenDeliversLiveOnce() async throws {
        let h = await EngineHarness.make()
        defer { Task { await h.engine.shutdown() } }
        let a = historyRow("a", "First")
        let b = historyRow("b", "Second")
        let c = historyRow("c", "Third")
        let d = historyRow("d", "Live")
        await h.transport.snapshot([a, b])
        await h.engine.startPlayMode()
        await h.transport.snapshot([a, b, c], fresh: ["c"])
        await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 0.12) }
        let start = h.recorder.snapshot().count
        await h.engine.replayTurn(id: a.id)
        await h.transport.snapshot([a, b, c, d], fresh: ["b", "c", "d"])
        for id in [a.id, b.id, c.id, d.id] {
            await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 0.12) }
            let state = await h.engine.currentState()
            XCTAssertEqual(state.phase, .speaking(replyId: id))
            await h.clock.advance(by: 0.12)
        }
        await h.clock.waitUntil { await h.engine.currentState().phase == .idle }
        let events = h.recorder.snapshot().dropFirst(start).map(\.kind)
        XCTAssertEqual(events.filter { $0 == "ttsPlay:start" }.count, 4)
        XCTAssertEqual(events.filter { $0 == "earcon:preSpeechBeep" }.count, 4)
        XCTAssertFalse(events.contains("mic:start"))
    }

    func testReplayNavigationKeepsInterruptedCursorPerBotAndDropsTail() async throws {
        let h = await EngineHarness.make(historyCount: 3)
        defer { Task { await h.engine.shutdown() } }
        await h.tts.holdPlayback()
        await h.engine.replayTurn(id: "bot-chief-0")
        await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 0.12) }
        await h.clock.advance(by: 0.12)
        await h.clock.waitUntil { h.recorder.snapshot().contains { $0.kind == "ttsPlay:start" } }
        let during = await h.engine.currentState()
        await h.engine.replayTurn(id: try XCTUnwrap(during.nextID))
        await h.engine.selectBot(id: EngineHarness.patientBot.id)
        await h.clock.waitUntil { await h.engine.currentState().replayID == "bot-reflect-2" }
        let other = await h.engine.currentState()
        XCTAssertEqual(other.latestID, "bot-reflect-2")
        await h.engine.selectBot(id: EngineHarness.chiefBot.id)
        await h.clock.advance(by: 1)
        let state = await h.engine.currentState()
        XCTAssertEqual(state.replayID, "bot-chief-1")
        XCTAssertEqual(state.latestID, "bot-chief-2")
        XCTAssertEqual(state.nextID, "bot-chief-2")
        XCTAssertEqual(state.phase, .idle)
        XCTAssertFalse(state.isCapturing)
        XCTAssertEqual(h.recorder.snapshot().filter { $0.kind == "ttsPlay:start" }.count, 1)
    }

    func testReplayNavigationHistoryAndLateRunCallbacksShareOnePlayback() async throws {
        let h = await EngineHarness.make()
        defer { Task { await h.engine.shutdown() } }
        let owner = try await sendQuestion(h, play: true)
        let rows = [historyRow("progress", "Progress"), historyRow("final", "Result")]
        await h.transport.snapshot(rows, fresh: ["progress", "final"])
        await h.engine.replayTurn(id: rows[0].id)
        let thread = EngineHarness.chiefBot.threadId
        await h.transport.emit(.commentary(threadId: thread, runId: "run", userMessageId: owner,
                                           messageId: "progress", text: "Progress"))
        await h.transport.emit(.completed(threadId: thread, runId: "run", userMessageId: owner,
                                         answerText: "Result", messageId: "final"))
        await h.clock.waitUntil { await !h.engine.currentState().isBusy }
        for _ in rows {
            await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 0.12) }
            await h.clock.advance(by: 0.12)
        }
        await h.clock.waitUntil { await h.engine.currentState().phase == .idle }
        let calls = await h.tts.calls
        XCTAssertEqual(calls.map(\.text), ["Progress", "Result"])
    }

    func testReplayNavigationPreservesDraftAndStopsTailOnInterruption() async throws {
        let h = await EngineHarness.make(historyCount: 3)
        defer { Task { await h.engine.shutdown() } }
        await h.engine.tapOrb()
        await h.scribeFactory.latestSession?.emit(.partial("Keep this"))
        await h.clock.waitUntil { await h.engine.currentState().liveDraftText == "Keep this" }
        await h.engine.replayTurn(id: "bot-chief-0")
        await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 0.12) }
        await h.clock.advance(by: 0.12)
        await h.clock.waitUntil { await h.engine.currentState().replayID == "bot-chief-1" }
        await h.engine.tapOrb()
        await h.clock.advance(by: 1)
        let state = await h.engine.currentState()
        XCTAssertTrue(state.isCapturing)
        XCTAssertEqual(state.liveDraftText, "Keep this")
        XCTAssertEqual(state.replayID, "bot-chief-1")
        XCTAssertEqual(h.recorder.snapshot().filter { $0.kind == "ttsPlay:start" }.count, 1)
        let sent = await h.transport.dispatched
        XCTAssertTrue(sent.isEmpty)
    }
}

private struct StubReachabilityHTTP: HTTPTransport {
    let handler: @Sendable (URL) async throws -> HTTPResponse

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        try await handler(request.url)
    }
}

extension FakeT3Transport: PhotoMessageTransport {
    func dispatchPhoto(threadId: String, routeID: String, text: String, commandId: String, messageId: String,
                       jpeg: Data, progress: @escaping @Sendable (Double) -> Void) async throws -> T3DispatchResult {
        progress(0.44)
        progress(0.21)
        if let error = photoFailure { photoFailure = nil; throw error }
        guard routeID == "RouteA", jpeg == Data([1, 2, 3]) else { throw PhotoSendError.invalidImage }
        return try await dispatchUserMessage(threadId: threadId, text: text, commandId: commandId, messageId: messageId)
    }
}

extension VoiceSessionEngineTests {
    private func photoStore() -> PhotoOutbox {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return PhotoOutbox(directory: url)
    }

    func testPhotoProgressAndTextDispatchWhileUploadIsBlocked() async throws {
        let h = await EngineHarness.make(outbox: photoStore())
        defer { Task { await h.engine.shutdown() } }
        await h.transport.setSuspendDispatch(true)
        let jpeg = Data([1, 2, 3])
        let bot = EngineHarness.chiefBot
        try await h.engine.sendPhoto(jpeg: jpeg, botID: bot.id, routeID: "RouteA")
        await h.clock.waitUntil { await h.transport.isDispatchSuspended }
        await h.clock.waitUntil { await h.engine.currentState().photoProgress.values.contains(0.44) }
        let state = await h.engine.currentState()
        let id = try XCTUnwrap(state.pendingPhotoIDs.first)
        XCTAssertEqual(state.photoStatuses[id], .sending)
        let bytes = await h.engine.photoJPEG(id: id)
        XCTAssertEqual(bytes, jpeg)
        await h.transport.setSuspendDispatch(false)
        let textID = try await sendQuestion(h, play: true)
        let stillBlocked = await h.transport.isDispatchSuspended
        XCTAssertTrue(stillBlocked)
        let during = await h.engine.currentState()
        XCTAssertEqual(during.photoProgress[id], 0.44)
        XCTAssertEqual(during.lastAcceptedMessageID, textID)
        await h.transport.releaseSuspendedDispatch()
        await h.clock.waitUntil { await h.engine.currentState().pendingPhotoIDs.isEmpty }
        let done = await h.engine.currentState()
        XCTAssertEqual(done.photoProgress[id], 1)
        XCTAssertEqual(done.photoStatuses[id], .sent)
        let sends = await h.transport.dispatched
        XCTAssertEqual(sends.map(\.messageId), [textID, id])
    }

    func testPhotoRestartRespectsRateLimitOrderAndScope() async throws {
        let store = photoStore()
        let bot = EngineHarness.chiefBot
        let when = FakeVoiceClock().now
        func enqueue(_ scope: String) async throws -> PhotoOutbox.Item {
            try await store.enqueue(scope: scope, botID: bot.id, threadID: "RouteA",
                                    jpeg: Data([1, 2, 3]), createdAt: when)
        }
        let other = try await enqueue("other")
        let first = try await enqueue("test")
        let second = try await enqueue("test")
        try await store.setRetryAfter(when.addingTimeInterval(20), for: first)
        let h = await EngineHarness.make(outbox: store)
        defer { Task { await h.engine.shutdown() } }
        await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 20) }
        await h.engine.resumePhotos(reconnected: true)
        await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 20) }
        let before = await h.transport.attemptedDispatches
        XCTAssertTrue(before.isEmpty)
        await h.clock.advance(by: 20)
        await h.clock.waitUntil { await h.transport.dispatched.count == 2 }
        await h.clock.waitUntil { (try? await store.items(scope: "test").isEmpty) == true }
        let sent = await h.transport.dispatched
        XCTAssertEqual(sent.map(\.messageId), [first.messageID, second.messageID])
        XCTAssertEqual(sent.map(\.commandId), [first.commandID, second.commandID])
        XCTAssertEqual(sent.map(\.text), [first.wrappedText, second.wrappedText])
        let remaining = try await store.items(scope: "other")
        XCTAssertEqual(remaining, [other])
    }

    func testPhotoChangedRouteBlocksUntilDiscardAndMissingPinFailsClosed() async throws {
        let store = photoStore()
        let bot = EngineHarness.chiefBot
        let old = try await store.enqueue(scope: "test", botID: bot.id, threadID: "routea",
                                          jpeg: Data([1, 2, 3]), createdAt: FakeVoiceClock().now)
        let h = await EngineHarness.make(outbox: store)
        defer { Task { await h.engine.shutdown() } }
        await h.clock.waitUntil { await h.engine.currentState().photoStatuses[old.messageID] == .failed }
        for route in [nil, "", "routea"] {
            do {
                try await h.engine.sendPhoto(jpeg: Data([1, 2, 3]), botID: bot.id, routeID: route)
                XCTFail("Missing or changed destination accepted")
            } catch PhotoSendError.unavailable {}
        }
        await h.engine.retryPhoto(id: old.messageID)
        try await h.engine.sendPhoto(jpeg: Data([1, 2, 3]), botID: bot.id, routeID: "RouteA")
        let before = await h.transport.attemptedDispatches
        XCTAssertTrue(before.isEmpty)
        await h.engine.discardPhoto(id: old.messageID)
        await h.clock.waitUntil { await h.transport.dispatched.count == 1 }
        let sent = await h.transport.dispatched
        XCTAssertNotEqual(sent.first?.commandId, old.commandID)
    }

    func testPhotoOfflineResumesOriginalItemOnReconnect() async throws {
        let store = photoStore()
        let h = await EngineHarness.make(outbox: store)
        defer { Task { await h.engine.shutdown() } }
        await h.transport.failPhotoOnce(URLError(.notConnectedToInternet))
        try await h.engine.sendPhoto(jpeg: Data([1, 2, 3]), botID: EngineHarness.chiefBot.id, routeID: "RouteA")
        await h.clock.waitUntil { await h.transport.consumedPhotoFailure }
        await h.clock.waitUntil { await h.engine.currentState().photoStatuses.values.contains(.pending) }
        let saved = try await store.items(scope: "test")
        await h.transport.emit(.reconnected)
        await h.clock.waitUntil { await h.transport.dispatched.count == 1 }
        let sent = await h.transport.dispatched
        XCTAssertEqual(sent.first?.messageId, saved.first?.messageID)
    }

    func testPhotoRetryAfterSurvivesReconnect() async throws {
        let store = photoStore()
        let h = await EngineHarness.make(outbox: store)
        defer { Task { await h.engine.shutdown() } }
        let response = try XCTUnwrap(HTTPURLResponse(url: URL(string: "https://example.org")!, statusCode: 429,
            httpVersion: nil, headerFields: ["Retry-After": "45"]))
        await h.transport.failPhotoOnce(MessageHTTPFailure(response, now: h.clock.now))
        try await h.engine.sendPhoto(jpeg: Data([1, 2, 3]), botID: EngineHarness.chiefBot.id, routeID: "RouteA")
        await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 45) }
        let queued = try await store.items(scope: "test")
        XCTAssertEqual(queued.first?.retryAfter, h.clock.now.addingTimeInterval(45))
        await h.transport.emit(.reconnected)
        await h.clock.waitUntil { h.clock.hasSleeper(dueIn: 45) }
        await h.clock.advance(by: 45)
        await h.clock.waitUntil { await h.transport.dispatched.count == 1 }
        let sent = await h.transport.dispatched
        XCTAssertEqual(sent.first?.messageId, queued.first?.messageID)
    }

    func testPhotoRetryPreservesDraftCaptureAndTracksReply() async throws {
        let h = await EngineHarness.make(outbox: photoStore())
        defer { Task { await h.engine.shutdown() } }
        await h.engine.tapOrb()
        let scribe = try XCTUnwrap(h.scribeFactory.latestSession)
        await scribe.emit(.partial("Keep dictating"))
        await h.clock.waitUntil { await h.engine.currentState().liveDraftText == "Keep dictating" }
        let jpeg = Data([1, 2, 3])
        let bot = EngineHarness.chiefBot
        await h.transport.setShouldFailDispatch(true)
        try await h.engine.sendPhoto(jpeg: jpeg, botID: bot.id, routeID: "RouteA")
        await h.clock.waitUntil { await h.engine.currentState().photoStatuses.values.contains(.failed) }
        let failed = await h.engine.currentState()
        XCTAssertEqual(failed.liveDraftText, "Keep dictating")
        XCTAssertEqual(failed.currentSessionTurns.count, 1)
        XCTAssertNil(failed.sendingMessageID)
        await h.transport.setShouldFailDispatch(false)
        await h.transport.setReceiptRun("photo-run")
        await h.engine.retryPhoto(id: try XCTUnwrap(failed.currentSessionTurns.first?.id))
        await h.clock.waitUntil { await h.engine.currentState().photoStatuses.values.contains(.sent) }
        let attempts = await h.transport.attemptedDispatches
        XCTAssertEqual(attempts.count, 2)
        XCTAssertEqual(attempts.first, attempts.last)
        let msg = try XCTUnwrap(attempts.last)
        XCTAssertEqual(msg.threadId, bot.threadId)
        XCTAssertTrue(msg.text.hasPrefix("$mobile-voice-message "))
        XCTAssertEqual(msg.text.components(separatedBy: "\n\n").last, "Photo attached.")
        XCTAssertFalse(msg.text.contains("Keep dictating"))
        let accepted = await h.engine.currentState()
        XCTAssertTrue(accepted.isBusy)
        XCTAssertEqual(accepted.lastAcceptedMessageID, msg.messageId)
        XCTAssertEqual(accepted.currentSessionTurns.map(\.fullText), ["Photo attached."])
        XCTAssertTrue(accepted.isCapturing)
        XCTAssertTrue(h.scribeFactory.latestSession === scribe)
        let commits = await scribe.commitCount
        XCTAssertEqual(commits, 0)
        await h.transport.emit(.completed(threadId: bot.threadId, runId: "photo-run",
                                           userMessageId: msg.messageId, answerText: "Understood"))
        await h.clock.waitUntil { await h.engine.currentState().currentSessionTurns.count == 2 }
        let done = await h.engine.currentState()
        XCTAssertEqual(done.currentSessionTurns.last?.fullText, "Understood")
        XCTAssertEqual(done.liveDraftText, "Keep dictating")
        XCTAssertFalse(done.isBusy)
    }

    func testPhotoStaysWithSelectedBotAcrossSwitchAndEarlyCompletion() async throws {
        let h = await EngineHarness.make(outbox: photoStore())
        defer { Task { await h.engine.shutdown() } }
        let bot = EngineHarness.chiefBot
        let other = EngineHarness.patientBot
        let jpeg = Data([1, 2, 3])
        do {
            try await h.engine.sendPhoto(jpeg: jpeg, botID: other.id, routeID: "RouteA")
            XCTFail("Wrong bot")
        } catch PhotoSendError.unavailable {}
        await h.transport.setSuspendDispatch(true)
        try await h.engine.sendPhoto(jpeg: jpeg, botID: bot.id, routeID: "RouteA")
        await h.clock.waitUntil { await h.transport.isDispatchSuspended }
        let sending = await h.engine.currentState()
        let id = try XCTUnwrap(sending.sendingMessageID)
        XCTAssertEqual(sending.currentSessionTurns.first?.id, id)
        await h.engine.selectBot(id: other.id)
        await h.transport.emit(.completed(threadId: bot.threadId, runId: "early", userMessageId: id, answerText: "Done"))
        await h.clock.waitUntil { await h.engine.currentState().bots.first?.hasUnreadReply == true }
        await h.transport.releaseSuspendedDispatch()
        let current = await h.engine.currentState()
        XCTAssertEqual(current.activeBot?.id, other.id)
        XCTAssertTrue(current.currentSessionTurns.isEmpty)
        XCTAssertFalse(current.isCapturing)
        await h.engine.selectBot(id: bot.id)
        let original = await h.engine.currentState()
        XCTAssertFalse(original.isBusy)
        XCTAssertEqual(original.currentSessionTurns.map(\.fullText), ["Photo attached.", "Done"])
        let attempts = await h.transport.attemptedDispatches
        XCTAssertEqual(attempts.count, 1)
    }
}
