import Foundation

// MARK: - Clock & Injectable Protocols

public protocol VoiceClock: Sendable {
    var now: Date { get }
    func sleep(for duration: TimeInterval) async throws
}

public struct SystemVoiceClock: VoiceClock {
    public init() {}

    public var now: Date { Date() }

    public func sleep(for duration: TimeInterval) async throws {
        guard duration > 0 else { return }
        let nanos = UInt64((duration * 1_000_000_000).rounded())
        try await Task.sleep(nanoseconds: nanos)
    }
}

public enum AudioEarcon: String, Sendable, Equatable {
    case ready
    case sent
    case preSpeechBeep
    case error
}

public protocol AudioCueSink: Sendable {
    func playEarcon(_ earcon: AudioEarcon) async
    func playSoftTick() async
    func speakNarrator(_ text: String) async
    func stopNarrator() async
}

public protocol VoiceAudioIO: Sendable {
    func startCapture(onPCM16k: @escaping @Sendable (Data) -> Void) async throws
    func startCapture(
        onPCM16k: @escaping @Sendable (Data) -> Void,
        onLocalSpeechOnset: (@Sendable () -> Void)?
    ) async throws
    func stopCapture() async
    func playPCM24kStream(_ stream: AsyncThrowingStream<Data, Error>) async throws
    func stopPlayback() async
    func deactivateSession() async

    /// Ducks or restores TTS playback volume during provisional voice barge-in.
    func setPlaybackDucking(_ ducked: Bool) async
    /// Starts two-stage barge-in monitoring while TTS playback is active.
    func startBargeInMonitoring(
        enabled: Bool,
        onConfirmed: @escaping @Sendable ([Data]) -> Void
    ) async
    /// Stops barge-in monitoring and tears down any speech analyzer resources.
    func stopBargeInMonitoring() async
}

public extension VoiceAudioIO {
    func startCapture(
        onPCM16k: @escaping @Sendable (Data) -> Void,
        onLocalSpeechOnset: (@Sendable () -> Void)?
    ) async throws {
        try await startCapture(onPCM16k: onPCM16k)
    }

    func setPlaybackDucking(_ ducked: Bool) async {}
    func startBargeInMonitoring(
        enabled: Bool,
        onConfirmed: @escaping @Sendable ([Data]) -> Void
    ) async {}
    func stopBargeInMonitoring() async {}
}

public enum ReachabilityStatus: String, Sendable, Equatable {
    case online
    case hostAsleep
    case offline
}

public protocol ReachabilityProbe: Sendable {
    func check() async -> ReachabilityStatus
}

/// Probes the T3 server and optionally the automation server (`/healthz`) in parallel within a
/// short timeout (~3 s) to distinguish "Host is asleep" from "Offline" (Tailscale/network down).
public struct HTTPReachabilityProbe: ReachabilityProbe {
    private let t3BaseURL: URL?
    private let skirosBaseURL: URL?
    private let http: any HTTPTransport
    private let clock: any VoiceClock
    private let timeout: TimeInterval

    public init(
        t3BaseURL: URL?,
        skirosBaseURL: URL?,
        http: any HTTPTransport = URLSessionHTTPTransport(),
        clock: any VoiceClock = SystemVoiceClock(),
        timeout: TimeInterval = 3.0
    ) {
        self.t3BaseURL = t3BaseURL
        self.skirosBaseURL = skirosBaseURL
        self.http = http
        self.clock = clock
        self.timeout = timeout
    }

    public func check() async -> ReachabilityStatus {
        guard let t3BaseURL else { return .offline }
        let t3ProbeURL = Self.probeEndpoint(baseURL: t3BaseURL, path: "/.well-known/t3/environment")

        async let t3OK = probeURL(t3ProbeURL, acceptAuthGatedStatus: true)
        async let skirosOK: Bool = {
            guard let skirosBaseURL else { return false }
            let healthzURL = Self.probeEndpoint(baseURL: skirosBaseURL, path: "/healthz")
            return await probeURL(healthzURL, acceptAuthGatedStatus: false)
        }()

        if await t3OK {
            return .online
        }
        if await skirosOK {
            return .hostAsleep
        }
        return .offline
    }

    private static func probeEndpoint(baseURL: URL, path: String) -> URL {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            return baseURL.appendingPathComponent(path.trimmingCharacters(in: CharacterSet(charactersIn: "/")))
        }
        components.path = path
        components.query = nil
        components.fragment = nil
        return components.url ?? baseURL
    }

    private func probeURL(_ url: URL, acceptAuthGatedStatus: Bool) async -> Bool {
        let http = self.http
        let clock = self.clock
        let timeout = max(0.1, self.timeout)
        return await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                do {
                    let response = try await http.send(
                        HTTPRequest(method: "GET", url: url, timeoutInterval: timeout)
                    )
                    if (200...299).contains(response.statusCode) {
                        return true
                    }
                    if acceptAuthGatedStatus && (response.statusCode == 401 || response.statusCode == 403) {
                        return true
                    }
                    return false
                } catch {
                    return false
                }
            }
            group.addTask {
                try? await clock.sleep(for: timeout)
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
    }
}

public protocol T3VoiceTransport: Sendable {
    var isConnected: Bool { get async }
    func connect() async throws
    func disconnect() async
    func reconnectAndResubscribe() async throws
    func subscribeThread(threadId: String, afterSequence: Int?) async throws -> String
    func unsubscribeThread(threadId: String) async throws
    func waitUntilSynchronized(threadId: String) async throws
    func dispatchUserMessage(
        threadId: String,
        text: String,
        commandId: String,
        messageId: String
    ) async throws -> T3DispatchResult
    func makeEventStream() async -> AsyncStream<T3RunEvent>
}

public extension T3VoiceTransport {
    func unsubscribeThread(threadId: String) async throws {}
}

extension T3PairedClient: T3VoiceTransport {}

// MARK: - Canonical Voice State & UI Models

public enum OfflineReason: String, Sendable, Equatable {
    case hostAsleep
    case networkDown
}

public enum VoicePhase: Sendable, Equatable {
    case idle
    case listening(hasDraft: Bool)
    case holding
    case grace
    case working(runId: String, startedAt: Date)
    case queued(runId: String, position: Int?, startedAt: Date)
    case waitingForApproval(runId: String)
    case speaking(replyId: String)
    case paused(hasDraft: Bool, undoDiscardDeadline: Date?)
    case offline(reason: OfflineReason, hasDraft: Bool)

    public var isListeningLike: Bool {
        switch self {
        case .listening, .holding, .grace:
            return true
        default:
            return false
        }
    }

    public var isSessionActive: Bool {
        switch self {
        case .idle:
            return false
        default:
            return true
        }
    }
}

public struct VoiceTurn: Sendable, Equatable, Identifiable {
    public enum Role: String, Sendable, Equatable {
        case user
        case assistant
    }

    public let id: String
    public let role: Role
    public let botId: String
    public let fullText: String
    public let spokenText: String
    public let createdAt: Date
    public let runId: String?
    public let userMessageId: String?

    public init(
        id: String = UUID().uuidString.lowercased(),
        role: Role,
        botId: String,
        fullText: String,
        spokenText: String,
        createdAt: Date,
        runId: String? = nil,
        userMessageId: String? = nil
    ) {
        self.id = id
        self.role = role
        self.botId = botId
        self.fullText = fullText
        self.spokenText = spokenText
        self.createdAt = createdAt
        self.runId = runId
        self.userMessageId = userMessageId
    }
}

public struct BotPillState: Sendable, Equatable, Identifiable {
    public let bot: BotProfile
    public let isSelected: Bool
    public let hasParkedDraft: Bool
    public let hasUnreadReply: Bool
    public let isBusy: Bool

    public var id: String { bot.id }

    public init(
        bot: BotProfile,
        isSelected: Bool,
        hasParkedDraft: Bool,
        hasUnreadReply: Bool,
        isBusy: Bool
    ) {
        self.bot = bot
        self.isSelected = isSelected
        self.hasParkedDraft = hasParkedDraft
        self.hasUnreadReply = hasUnreadReply
        self.isBusy = isBusy
    }
}

/// Pure value-type UI snapshot produced by `VoiceSessionEngine`.
/// Views render deterministically from this struct with zero side-effect logic.
public struct VoiceUIState: Sendable, Equatable {
    public let activeBot: BotProfile?
    public let bots: [BotPillState]
    public let phase: VoicePhase
    public let orbLabel: String
    public let currentSessionTurns: [VoiceTurn]
    public let liveDraftText: String
    public let statusBanner: String?
    public let isBusy: Bool
    public let canUndoDiscard: Bool
    public let activeError: String?
    public let openInT3ThreadId: String?

    public init(
        activeBot: BotProfile?,
        bots: [BotPillState],
        phase: VoicePhase,
        orbLabel: String,
        currentSessionTurns: [VoiceTurn],
        liveDraftText: String,
        statusBanner: String?,
        isBusy: Bool,
        canUndoDiscard: Bool,
        activeError: String?,
        openInT3ThreadId: String? = nil
    ) {
        self.activeBot = activeBot
        self.bots = bots
        self.phase = phase
        self.orbLabel = orbLabel
        self.currentSessionTurns = currentSessionTurns
        self.liveDraftText = liveDraftText
        self.statusBanner = statusBanner
        self.isBusy = isBusy
        self.canUndoDiscard = canUndoDiscard
        self.activeError = activeError
        self.openInT3ThreadId = openInT3ThreadId
    }

    public static func empty(bots: [BotProfile] = [], selectedBotId: String? = nil) -> VoiceUIState {
        let selected = bots.first(where: { $0.id == selectedBotId })
            ?? bots.first(where: \.pinned)
            ?? bots.first
        let pills = bots.map { bot in
            BotPillState(
                bot: bot,
                isSelected: bot.id == selected?.id,
                hasParkedDraft: false,
                hasUnreadReply: false,
                isBusy: false
            )
        }
        return VoiceUIState(
            activeBot: selected,
            bots: pills,
            phase: .idle,
            orbLabel: "Tap to talk",
            currentSessionTurns: [],
            liveDraftText: "",
            statusBanner: nil,
            isBusy: false,
            canUndoDiscard: false,
            activeError: nil,
            openInT3ThreadId: nil
        )
    }

    public static func formatElapsed(_ interval: TimeInterval) -> String {
        let clamped = max(0, Int(interval.rounded(.down)))
        let minutes = clamped / 60
        let seconds = clamped % 60
        return String(format: "%d:%02d", minutes, seconds)
    }
}

public struct VoiceTimingConfig: Sendable, Equatable {
    public var preSpeechBeepLeadTime: TimeInterval
    public var slowWaitFirstTick: TimeInterval
    public var slowWaitNarratorDelay: TimeInterval
    public var slowWaitRepeatInterval: TimeInterval
    public var emptyDraftIdleCutoff: TimeInterval
    public var inProgressDraftIdleCutoff: TimeInterval
    public var patientHoldingDelay: TimeInterval
    public var sendGraceDuration: TimeInterval
    public var undoDiscardWindow: TimeInterval
    public var finalCommitTimeout: TimeInterval
    public var maxScribeReconnectAttempts: Int
    public var t3ReconnectBackoffSeconds: [TimeInterval]
    public var maxWords: Int
    public var hostDisplayName: String

    public init(
        preSpeechBeepLeadTime: TimeInterval = 0.12,
        slowWaitFirstTick: TimeInterval = 8.0,
        slowWaitNarratorDelay: TimeInterval = 30.0,
        slowWaitRepeatInterval: TimeInterval = 15.0,
        emptyDraftIdleCutoff: TimeInterval = 45.0,
        inProgressDraftIdleCutoff: TimeInterval = 300.0,
        patientHoldingDelay: TimeInterval = 8.0,
        sendGraceDuration: TimeInterval = 0.6,
        undoDiscardWindow: TimeInterval = 5.0,
        finalCommitTimeout: TimeInterval = 0.5,
        maxScribeReconnectAttempts: Int = 2,
        t3ReconnectBackoffSeconds: [TimeInterval] = [1.0, 2.0, 4.0],
        maxWords: Int = SetupBundle.defaultMaxWords,
        hostDisplayName: String = "Host"
    ) {
        self.preSpeechBeepLeadTime = preSpeechBeepLeadTime
        self.slowWaitFirstTick = slowWaitFirstTick
        self.slowWaitNarratorDelay = slowWaitNarratorDelay
        self.slowWaitRepeatInterval = slowWaitRepeatInterval
        self.emptyDraftIdleCutoff = emptyDraftIdleCutoff
        self.inProgressDraftIdleCutoff = inProgressDraftIdleCutoff
        self.patientHoldingDelay = patientHoldingDelay
        self.sendGraceDuration = sendGraceDuration
        self.undoDiscardWindow = undoDiscardWindow
        self.finalCommitTimeout = finalCommitTimeout
        self.maxScribeReconnectAttempts = max(0, maxScribeReconnectAttempts)
        self.t3ReconnectBackoffSeconds = t3ReconnectBackoffSeconds
        self.maxWords = maxWords
        let trimmedHost = hostDisplayName.trimmingCharacters(in: .whitespacesAndNewlines)
        self.hostDisplayName = trimmedHost.isEmpty ? "Host" : trimmedHost
    }
}

// MARK: - VoiceSessionEngine Actor

public actor VoiceSessionEngine {
    private enum BotRunState: Equatable {
        case working(runId: String, userMessageId: String?, startedAt: Date)
        case queued(runId: String, userMessageId: String?, position: Int?, startedAt: Date)
        case waitingForApproval(runId: String, userMessageId: String?)

        var runId: String {
            switch self {
            case .working(let runId, _, _),
                 .queued(let runId, _, _, _),
                 .waitingForApproval(let runId, _):
                return runId
            }
        }

        var userMessageId: String? {
            switch self {
            case .working(_, let msgId, _),
                 .queued(_, let msgId, _, _),
                 .waitingForApproval(_, let msgId):
                return msgId
            }
        }
    }

    private struct PendingDispatch: Equatable {
        let commandId: String
        let messageId: String
        let text: String
        let expectedRevision: UInt64
        let committedSegmentCount: Int
        var inFlight: Bool
    }

    private struct PerBotState {
        var draft = DraftBuffer()
        var turns: [VoiceTurn] = []
        var pendingRepliesToSpeak: [VoiceTurn] = []
        var activeRuns: [String: BotRunState] = [:]
        var activeRunOrder: [String] = []
        var announcedQueuedRunIds: Set<String> = []
        var acceptedUserMessageIds: Set<String> = []
        var settledUserMessageIds: Set<String> = []
        var hasUnreadReply: Bool = false
        var undoDiscardedDraft: String?
        var undoDiscardDeadline: Date?
        var pendingDispatch: PendingDispatch?
        var isCommittingOrDispatching: Bool = false
        var lastBotSentence: String?

        var isBusy: Bool {
            !activeRuns.isEmpty
        }

        /// Priority order for displaying an active run: approval > working > queued.
        var primaryActiveRun: BotRunState? {
            for key in activeRunOrder {
                if case .waitingForApproval = activeRuns[key] {
                    return activeRuns[key]
                }
            }
            for key in activeRunOrder {
                if case .working = activeRuns[key] {
                    return activeRuns[key]
                }
            }
            for key in activeRunOrder {
                if let run = activeRuns[key] {
                    return run
                }
            }
            return activeRuns.values.first
        }

        mutating func upsertRun(_ run: BotRunState) {
            // If a placeholder entry was stored under `userMessageId`, upgrade it to the real `runId`.
            if let msgId = run.userMessageId, msgId != run.runId, activeRuns[msgId] != nil {
                activeRuns.removeValue(forKey: msgId)
                if let idx = activeRunOrder.firstIndex(of: msgId) {
                    activeRunOrder[idx] = run.runId
                }
            }
            if !activeRunOrder.contains(run.runId) {
                activeRunOrder.append(run.runId)
            }
            activeRuns[run.runId] = run
        }

        mutating func removeRun(runId: String, userMessageId: String?) {
            let beforeCount = activeRuns.count
            activeRuns.removeValue(forKey: runId)
            activeRunOrder.removeAll { $0 == runId }
            if let userMessageId {
                activeRuns.removeValue(forKey: userMessageId)
                activeRunOrder.removeAll { $0 == userMessageId }
                let matchingKeys = activeRuns.compactMap { ($0.value.userMessageId == userMessageId) ? $0.key : nil }
                for key in matchingKeys {
                    activeRuns.removeValue(forKey: key)
                    activeRunOrder.removeAll { $0 == key }
                }
            }
            // If `userMessageId` was omitted and only a single placeholder dispatch entry exists
            // (not yet promoted to a server `runId`), clear that placeholder.
            if activeRuns.count == beforeCount,
               userMessageId == nil,
               activeRuns.count == 1,
               let only = activeRuns.values.first,
               only.userMessageId != nil,
               only.runId == only.userMessageId {
                activeRuns.removeAll()
                activeRunOrder.removeAll()
            }
        }

        mutating func reconcileAcceptedUserMessage(
            _ userMessageId: String?,
            botId: String,
            at timestamp: Date
        ) {
            guard let userMessageId, !userMessageId.isEmpty else { return }
            acceptedUserMessageIds.insert(userMessageId)
            guard let pending = pendingDispatch, pending.messageId == userMessageId else { return }
            pendingDispatch = nil
            draft.clearDispatched(
                expectedRevision: pending.expectedRevision,
                committedSegmentCount: pending.committedSegmentCount,
                sentText: pending.text
            )
            if !turns.contains(where: { $0.id == pending.messageId }) {
                turns.append(
                    VoiceTurn(
                        id: pending.messageId,
                        role: .user,
                        botId: botId,
                        fullText: pending.text,
                        spokenText: pending.text,
                        createdAt: timestamp,
                        runId: nil,
                        userMessageId: pending.messageId
                    )
                )
            }
        }

        func existingRun(runId: String, userMessageId: String?) -> BotRunState? {
            if let direct = activeRuns[runId] { return direct }
            if let msgId = userMessageId, let byMsg = activeRuns[msgId] { return byMsg }
            if let msgId = userMessageId {
                return activeRuns.values.first { $0.userMessageId == msgId }
            }
            return nil
        }
    }

    private let clock: any VoiceClock
    private let scribeFactory: any ScribeSessionFactory
    private let transport: any T3VoiceTransport
    private let ttsClient: any TTSStreamClient
    private let audioCues: any AudioCueSink
    private let audioIO: any VoiceAudioIO
    private let reachabilityProbe: any ReachabilityProbe
    private let gatekeeper: any TurnEndGatekeeper

    private var config: VoiceTimingConfig
    private var bots: [BotProfile]
    private var actionButtonDefaultBotId: String?
    private var activeBotId: String?
    private var botStates: [String: PerBotState] = [:]

    private var phase: VoicePhase = .idle
    private var statusBanner: String?
    private var activeError: String?
    private var openInT3ThreadId: String?
    private var lastTurnProbability: Double?
    private var afterBargeIn: Bool = false
    private var afterBargeInBotId: String?
    private var bargeInEnabled: Bool
    private var activeBargeInToken: BargeInMonitoringToken?
    private var audioSuspendedByDisconnect: Bool = false

    private var activeScribe: (any ScribeSessionProtocol)?
    private var scribeEventTask: Task<Void, Never>?
    private var pcmForwardingTask: Task<Void, Never>?
    private var pcmForwardingContinuation: AsyncStream<Data>.Continuation?
    private var scribeRecoveryTask: Task<Void, Never>?
    private var scribeReconnectAttempts: Int = 0
    private var scribeCommitSequence: UInt64 = 0
    private var pendingCommitWaiter: CheckedContinuation<Void, Never>?

    private var hasStartedT3Observer: Bool = false
    private var t3EventTask: Task<Void, Never>?
    private var t3ReconnectTask: Task<Void, Never>?

    private var slowWaitTask: Task<Void, Never>?
    private var slowWaitRunKey: String?
    private var idleCutoffTask: Task<Void, Never>?
    private var patientHoldingTask: Task<Void, Never>?
    private var pauseEvaluationTask: Task<Void, Never>?
    private var graceTask: Task<Void, Never>?
    private var gatekeeperTask: Task<Void, Never>?
    private var undoDiscardTask: Task<Void, Never>?
    private var speakingTask: Task<Void, Never>?
    private var postSpeechTask: Task<Void, Never>?

    private var sessionGeneration: UInt64 = 0
    private var speechEpoch: UInt64 = 0
    private var scribeGeneration: UInt64 = 0
    private var speechGeneration: UInt64 = 0
    private var subscribedThreads: Set<String> = []
    private var stateContinuations: [UUID: AsyncStream<VoiceUIState>.Continuation] = [:]

    public init(
        bots: [BotProfile],
        initialBotId: String? = nil,
        actionButtonDefaultBotId: String? = nil,
        config: VoiceTimingConfig = VoiceTimingConfig(),
        clock: any VoiceClock = SystemVoiceClock(),
        scribeFactory: any ScribeSessionFactory,
        transport: any T3VoiceTransport,
        ttsClient: any TTSStreamClient,
        audioCues: any AudioCueSink,
        audioIO: any VoiceAudioIO,
        reachabilityProbe: any ReachabilityProbe,
        gatekeeper: any TurnEndGatekeeper = ExplicitOnlyGatekeeper(),
        bargeInEnabled: Bool = true
    ) {
        self.bots = bots
        self.config = config
        self.clock = clock
        self.scribeFactory = scribeFactory
        self.transport = transport
        self.ttsClient = ttsClient
        self.audioCues = audioCues
        self.audioIO = audioIO
        self.reachabilityProbe = reachabilityProbe
        self.gatekeeper = gatekeeper
        self.bargeInEnabled = bargeInEnabled

        let defaultBot = bots.first(where: { $0.id == actionButtonDefaultBotId })
            ?? bots.first(where: \.pinned)
            ?? bots.first
        self.actionButtonDefaultBotId = defaultBot?.id

        let selected = bots.first(where: { $0.id == initialBotId }) ?? defaultBot
        self.activeBotId = selected?.id

        for bot in bots {
            self.botStates[bot.id] = PerBotState()
        }
    }

    // MARK: - State Stream & Inspection

    public func makeStateStream() -> AsyncStream<VoiceUIState> {
        let id = UUID()
        let initial = currentState()
        return AsyncStream { continuation in
            self.stateContinuations[id] = continuation
            continuation.yield(initial)
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeStateContinuation(id: id) }
            }
        }
    }

    private func removeStateContinuation(id: UUID) {
        stateContinuations.removeValue(forKey: id)
    }

    public func currentState() -> VoiceUIState {
        let activeBot = activeBotProfile()
        let activeState = activeBot.flatMap { botStates[$0.id] } ?? PerBotState()

        let pills = bots.map { bot -> BotPillState in
            let state = botStates[bot.id] ?? PerBotState()
            let selected = bot.id == activeBot?.id
            return BotPillState(
                bot: bot,
                isSelected: selected,
                hasParkedDraft: !selected && !state.draft.isEmpty,
                hasUnreadReply: state.hasUnreadReply,
                isBusy: state.isBusy
            )
        }

        let canUndo: Bool
        if case .paused(_, let deadline) = phase, let deadline {
            canUndo = clock.now < deadline && activeState.undoDiscardedDraft != nil
        } else {
            canUndo = false
        }

        return VoiceUIState(
            activeBot: activeBot,
            bots: pills,
            phase: phase,
            orbLabel: computeOrbLabel(for: phase, canUndo: canUndo),
            currentSessionTurns: activeState.turns,
            liveDraftText: activeState.draft.fullText,
            statusBanner: statusBanner,
            isBusy: activeState.isBusy,
            canUndoDiscard: canUndo,
            activeError: activeError,
            openInT3ThreadId: openInT3ThreadId
        )
    }

    public struct PreservedPendingDispatch: Sendable, Equatable {
        public let commandId: String
        public let messageId: String
        public let text: String
        public let expectedRevision: UInt64
        public let committedSegmentCount: Int

        public init(
            commandId: String,
            messageId: String,
            text: String,
            expectedRevision: UInt64,
            committedSegmentCount: Int
        ) {
            self.commandId = commandId
            self.messageId = messageId
            self.text = text
            self.expectedRevision = expectedRevision
            self.committedSegmentCount = committedSegmentCount
        }
    }

    public struct PreservedBotState: Sendable, Equatable {
        public let threadId: String
        public let draft: DraftBuffer
        public let turns: [VoiceTurn]
        public let lastBotSentence: String?
        public let pendingDispatch: PreservedPendingDispatch?
        public let acceptedUserMessageIds: Set<String>
        public let settledUserMessageIds: Set<String>

        public init(
            threadId: String,
            draft: DraftBuffer,
            turns: [VoiceTurn],
            lastBotSentence: String?,
            pendingDispatch: PreservedPendingDispatch? = nil,
            acceptedUserMessageIds: Set<String> = [],
            settledUserMessageIds: Set<String> = []
        ) {
            self.threadId = threadId
            self.draft = draft
            self.turns = turns
            self.lastBotSentence = lastBotSentence
            self.pendingDispatch = pendingDispatch
            self.acceptedUserMessageIds = acceptedUserMessageIds
            self.settledUserMessageIds = settledUserMessageIds
        }
    }

    /// Snapshots parked drafts, retry idempotency state, and visible conversation history
    /// bound to each bot's `threadId` so an engine rebuild never destroys user drafts or
    /// generates duplicate `commandId`/`messageId` retries.
    public func exportPreservedBotStates() -> [String: PreservedBotState] {
        var result: [String: PreservedBotState] = [:]
        for bot in bots {
            guard let state = botStates[bot.id] else { continue }
            let preservedDispatch = state.pendingDispatch.map { pending in
                PreservedPendingDispatch(
                    commandId: pending.commandId,
                    messageId: pending.messageId,
                    text: pending.text,
                    expectedRevision: pending.expectedRevision,
                    committedSegmentCount: pending.committedSegmentCount
                )
            }
            if !state.draft.isEmpty
                || !state.turns.isEmpty
                || state.lastBotSentence != nil
                || preservedDispatch != nil
                || !state.acceptedUserMessageIds.isEmpty
                || !state.settledUserMessageIds.isEmpty {
                result[bot.id] = PreservedBotState(
                    threadId: bot.threadId,
                    draft: state.draft,
                    turns: state.turns,
                    lastBotSentence: state.lastBotSentence,
                    pendingDispatch: preservedDispatch,
                    acceptedUserMessageIds: state.acceptedUserMessageIds,
                    settledUserMessageIds: state.settledUserMessageIds
                )
            }
        }
        return result
    }

    /// Restores previously exported drafts, retry idempotency IDs, and turns ONLY when the
    /// bot's `threadId` matches the original destination (preventing cross-thread delivery).
    public func restorePreservedBotStates(_ preserved: [String: PreservedBotState]) {
        guard !preserved.isEmpty else { return }
        var restoredAny = false
        for bot in bots {
            guard let saved = preserved[bot.id], saved.threadId == bot.threadId else { continue }
            var state = botStates[bot.id] ?? PerBotState()
            if !saved.draft.isEmpty {
                state.draft = saved.draft
                restoredAny = true
            }
            if !saved.turns.isEmpty {
                state.turns = saved.turns
                restoredAny = true
            }
            if let sentence = saved.lastBotSentence {
                state.lastBotSentence = sentence
                restoredAny = true
            }
            if let pending = saved.pendingDispatch {
                state.pendingDispatch = PendingDispatch(
                    commandId: pending.commandId,
                    messageId: pending.messageId,
                    text: pending.text,
                    expectedRevision: pending.expectedRevision,
                    committedSegmentCount: pending.committedSegmentCount,
                    inFlight: false
                )
                restoredAny = true
            }
            if !saved.acceptedUserMessageIds.isEmpty {
                state.acceptedUserMessageIds.formUnion(saved.acceptedUserMessageIds)
                restoredAny = true
            }
            if !saved.settledUserMessageIds.isEmpty {
                state.settledUserMessageIds.formUnion(saved.settledUserMessageIds)
                restoredAny = true
            }
            botStates[bot.id] = state
        }
        if restoredAny {
            publishState()
        }
    }

    public func updateMaxWords(_ maxWords: Int) {
        config.maxWords = max(1, maxWords)
    }

    public func updateBots(_ newBots: [BotProfile]) async {
        let previousById = Dictionary(uniqueKeysWithValues: bots.map { ($0.id, $0) })
        let previousThreadIds = Set(bots.map(\.threadId))
        let newThreadIds = Set(newBots.map(\.threadId))
        let removedThreadIds = previousThreadIds.subtracting(newThreadIds)

        self.bots = newBots
        for bot in newBots {
            if let previous = previousById[bot.id], previous.threadId != bot.threadId {
                // Never carry a draft, pending dispatch, or history across a threadId change.
                botStates[bot.id] = PerBotState()
                subscribedThreads.remove(previous.threadId)
            } else if botStates[bot.id] == nil {
                botStates[bot.id] = PerBotState()
            }
        }
        let newIds = Set(newBots.map(\.id))
        for removedId in Array(botStates.keys) where !newIds.contains(removedId) {
            botStates.removeValue(forKey: removedId)
        }
        for oldThreadId in removedThreadIds {
            subscribedThreads.remove(oldThreadId)
        }
        if let activeBotId, !newBots.contains(where: { $0.id == activeBotId }) {
            self.activeBotId = newBots.first(where: \.pinned)?.id ?? newBots.first?.id
        }
        let defaultStillValidPinned: Bool
        if let defaultId = actionButtonDefaultBotId {
            let hasAnyPinned = newBots.contains(where: \.pinned)
            if hasAnyPinned {
                defaultStillValidPinned = newBots.contains(where: { $0.id == defaultId && $0.pinned })
            } else {
                defaultStillValidPinned = newBots.contains(where: { $0.id == defaultId })
            }
        } else {
            defaultStillValidPinned = false
        }
        if !defaultStillValidPinned {
            self.actionButtonDefaultBotId = newBots.first(where: \.pinned)?.id ?? newBots.first?.id
        }
        publishState()

        for oldThreadId in removedThreadIds.sorted() {
            try? await transport.unsubscribeThread(threadId: oldThreadId)
        }
    }

    public func acknowledgeOpenInT3() {
        guard openInT3ThreadId != nil else { return }
        openInT3ThreadId = nil
        publishState()
    }

    /// Installs at most ONE T3 run event observer task (strictly idempotent across concurrent callers).
    public func startObservingTransport() async {
        guard !hasStartedT3Observer else { return }
        hasStartedT3Observer = true
        let stream = await transport.makeEventStream()
        guard hasStartedT3Observer else { return }
        t3EventTask = Task { [weak self] in
            for await event in stream {
                if Task.isCancelled { break }
                await self?.handleT3Event(event)
            }
        }
    }

    /// Clears cached subscribed thread IDs (for example, when the app intentionally disconnects
    /// on background so warm re-entry re-subscribes every thread on the fresh socket).
    public func resetSubscriptions() {
        subscribedThreads.removeAll()
    }

    /// Stops any active voice session and clears ALL per-server state (subscriptions, drafts,
    /// turns, queued replies, active runs, and pending dispatches) before switching to a newly paired T3 server.
    public func resetForNewPairing() async {
        await stopSession(preserveDraft: false)
        subscribedThreads.removeAll()
        for botId in Array(botStates.keys) {
            botStates[botId] = PerBotState()
        }
        activeError = nil
        statusBanner = nil
        openInT3ThreadId = nil
        publishState()
    }

    /// Tears down all active timers, audio capture/playback, Scribe, reconnects, and transport observation.
    public func shutdown() async {
        hasStartedT3Observer = false
        t3EventTask?.cancel()
        t3EventTask = nil
        subscribedThreads.removeAll()
        cancelT3ReconnectTask()
        await stopSession(preserveDraft: true)
    }

    // MARK: - Primary User Controls (Canonical State Table)

    /// Bottom ~45% orb tap handler matching the canonical state table.
    public func tapOrb() async {
        await startObservingTransport()
        guard let bot = activeBotProfile() else { return }
        openInT3ThreadId = nil
        audioSuspendedByDisconnect = false

        switch phase {
        case .idle:
            await startSessionListening(for: bot)

        case .listening(let hasDraft):
            if hasDraft || !(botStates[bot.id]?.draft.isEmpty ?? true) {
                await dispatchActiveDraft()
            } else {
                // Spec table: listening(empty) tap -> Pause -> Idle
                await pauseOrStopFromEmptyListening()
            }

        case .holding:
            await dispatchActiveDraft()

        case .grace:
            cancelGraceTimer()
            await dispatchActiveDraft()

        case .working, .queued:
            // Tap while working/queued -> Listen for follow-up (`queue_after_active`)
            await beginListening(for: bot, playReadyEarcon: true)

        case .waitingForApproval:
            // Tap while waitingForApproval -> Open in T3
            openInT3ThreadId = bot.threadId
            publishState()

        case .speaking:
            // Tap while speaking -> Interrupt -> Listening
            await interruptSpeakingAndListen(for: bot)

        case .paused(_, let undoDeadline):
            if undoDeadline != nil, botStates[bot.id]?.undoDiscardedDraft != nil {
                await undoDiscard()
            } else {
                await resumeListeningFromPaused(for: bot)
            }

        case .offline:
            await retryFromOffline(for: bot)
        }
    }

    /// Bottom ~45% orb long-press (0.6 s) handler matching the canonical state table.
    public func longPressOrb() async {
        guard let bot = activeBotProfile() else { return }
        openInT3ThreadId = nil

        switch phase {
        case .listening(let hasDraft):
            guard hasDraft || !(botStates[bot.id]?.draft.isEmpty ?? true) else { return }
            await pauseKeepingDraft(for: bot)

        case .holding:
            await pauseKeepingDraft(for: bot)

        case .speaking:
            // Long-press while speaking -> Stop -> Idle (no auto-listen!)
            await stopSession(preserveDraft: true)

        case .paused(let hasDraft, let undoDeadline):
            guard hasDraft, undoDeadline == nil else { return }
            await discardPausedDraftWithUndo(for: bot)

        default:
            break
        }
    }

    /// iPhone Action Button handler matching the canonical state table:
    /// - From `idle`: ALWAYS opens the fixed default pinned bot.
    /// - While active: ALWAYS controls the current bot (never switches back to the default bot).
    public func pressActionButton() async {
        await startObservingTransport()
        audioSuspendedByDisconnect = false

        if case .idle = phase {
            if let defaultId = actionButtonDefaultBotId,
               let defaultBot = bots.first(where: { $0.id == defaultId }) {
                activeBotId = defaultBot.id
                publishState()
                await startSessionListening(for: defaultBot)
            } else if let bot = activeBotProfile() {
                await startSessionListening(for: bot)
            }
            return
        }

        guard let bot = activeBotProfile() else { return }
        openInT3ThreadId = nil

        switch phase {
        case .idle:
            break

        case .listening(let hasDraft):
            if hasDraft || !(botStates[bot.id]?.draft.isEmpty ?? true) {
                await dispatchActiveDraft()
            } else {
                // Action Button on listening(empty) -> Stop -> Idle
                await stopSession(preserveDraft: true)
            }

        case .holding:
            await dispatchActiveDraft()

        case .grace:
            cancelGraceTimer()
            await dispatchActiveDraft()

        case .working:
            await audioCues.speakNarrator("Still working on \(bot.name)")

        case .queued:
            await audioCues.speakNarrator("\(bot.name) is busy, I queued it")

        case .waitingForApproval:
            await audioCues.speakNarrator("Needs you in T3")

        case .speaking:
            await interruptSpeakingAndListen(for: bot)

        case .paused:
            await resumeListeningFromPaused(for: bot)

        case .offline:
            await retryFromOffline(for: bot)
        }
    }

    /// Safe entry point for the public `automationmobile://action-button` URL scheme.
    /// Starts or focuses listening from `.idle` / `.paused` (or interrupts `.speaking`),
    /// and NEVER submits an existing draft (draft submission is reserved exclusively for
    /// trusted physical Action Button / `TalkToBotIntent` / explicit orb tap).
    public func activateFromPublicURL() async {
        await startObservingTransport()
        audioSuspendedByDisconnect = false

        if case .idle = phase {
            if let defaultId = actionButtonDefaultBotId,
               let defaultBot = bots.first(where: { $0.id == defaultId }) {
                activeBotId = defaultBot.id
                publishState()
                await startSessionListening(for: defaultBot)
            } else if let bot = activeBotProfile() {
                await startSessionListening(for: bot)
            }
            return
        }

        guard let bot = activeBotProfile() else { return }
        openInT3ThreadId = nil

        switch phase {
        case .idle:
            break

        case .listening, .holding, .grace:
            // Never submit a draft from a public URL; stay focused on listening and cancel any pending grace send.
            speechEpoch &+= 1
            cancelGatekeeper()
            cancelGraceTimer()
            let hasDraft = !(botStates[bot.id]?.draft.isEmpty ?? true)
            phase = .listening(hasDraft: hasDraft)
            publishState()

        case .speaking:
            await interruptSpeakingAndListen(for: bot)

        case .paused:
            await resumeListeningFromPaused(for: bot)

        case .offline:
            cancelT3ReconnectTask()
            let connected = await ensureConnectedWithPreflight(for: bot, pendingSend: false)
            guard connected else { return }
            statusBanner = nil
            activeError = nil
            if let primaryRun = botStates[bot.id]?.primaryActiveRun {
                restorePhaseForActiveRun(primaryRun, bot: bot)
            } else {
                await beginListening(for: bot, playReadyEarcon: true)
            }

        case .working, .queued, .waitingForApproval:
            break
        }
    }

    /// Restores a draft discarded within the 5-second undo window.
    public func undoDiscard() async {
        guard let bot = activeBotProfile(),
              var state = botStates[bot.id],
              let stashed = state.undoDiscardedDraft,
              let deadline = state.undoDiscardDeadline,
              clock.now < deadline else {
            return
        }
        cancelUndoDiscardTimer()
        state.draft.replace(with: stashed)
        state.undoDiscardedDraft = nil
        state.undoDiscardDeadline = nil
        botStates[bot.id] = state

        phase = .paused(hasDraft: !state.draft.isEmpty, undoDiscardDeadline: nil)
        statusBanner = nil
        publishState()
    }

    /// Switches active bot, parking the old bot's draft on its pill and speaking any queued reply
    /// on the destination bot when a session is active.
    /// When `.idle`, preserves unread replies without clearing or speaking them.
    public func selectBot(id: String) async {
        guard id != activeBotId,
              let destinationBot = bots.first(where: { $0.id == id }) else {
            return
        }

        let wasSessionActive = phase.isSessionActive
        let wasListeningLike = phase.isListeningLike

        // When `.idle`, keep any unread pending reply intact and touch zero audio resources.
        // Update selection and publish `.idle` synchronously BEFORE awaiting subscription so a
        // concurrent session start on another bot can NEVER be clobbered back to `.idle`!
        if !wasSessionActive {
            sessionGeneration &+= 1
            let expectedIdleGen = sessionGeneration
            activeBotId = destinationBot.id
            activeError = nil
            statusBanner = nil
            openInT3ThreadId = nil
            phase = .idle
            publishState()
            if await transport.isConnected {
                guard sessionGeneration == expectedIdleGen, activeBotId == destinationBot.id else { return }
                await ensureSubscribed(threadId: destinationBot.threadId)
            }
            return
        }

        sessionGeneration &+= 1
        let expectedSessionGen = sessionGeneration
        speechEpoch &+= 1
        activeBargeInToken = nil
        clearAfterBargeIn()
        cancelGatekeeper()
        cancelPostSpeechTask()
        cancelScribeRecoveryTask()

        // Park old bot cleanly (draft remains untouched in botStates[oldId].draft).
        await stopListeningPipeline(preserveProvisional: true)
        await cancelSpeakingPlayback()
        guard sessionGeneration == expectedSessionGen else { return }

        cancelSlowWaitTimer()
        cancelGraceTimer()
        cancelPatientHoldingTimer()
        cancelIdleCutoffTimer()
        openInT3ThreadId = nil

        activeBotId = destinationBot.id
        activeError = nil
        statusBanner = nil

        if await transport.isConnected {
            await ensureSubscribed(threadId: destinationBot.threadId)
        }

        guard sessionGeneration == expectedSessionGen,
              activeBotId == destinationBot.id else {
            return
        }

        // If audio is suspended due to headset/earbud disconnect, never auto-announce or speak on bot switch!
        if audioSuspendedByDisconnect {
            let hasDraft = !(botStates[destinationBot.id]?.draft.isEmpty ?? true)
            phase = .paused(hasDraft: hasDraft, undoDiscardDeadline: nil)
            await audioIO.deactivateSession()
            publishState()
            return
        }

        // Announce bot name BEFORE consuming any queued reply, then recheck ownership & suspension!
        await announceBotName(destinationBot, expectedSessionGen: expectedSessionGen)

        guard sessionGeneration == expectedSessionGen,
              !audioSuspendedByDisconnect,
              activeBotId == destinationBot.id else {
            return
        }

        // Mid-session switch: foreground destination bot, clear unread badge, and play any queued reply.
        var destState = botStates[destinationBot.id] ?? PerBotState()
        destState.hasUnreadReply = false
        let queuedReply: VoiceTurn? = destState.pendingRepliesToSpeak.isEmpty
            ? nil
            : destState.pendingRepliesToSpeak.removeFirst()
        botStates[destinationBot.id] = destState

        if let queuedReply {
            startSpeaking(
                turn: queuedReply,
                bot: destinationBot,
                autoListenAfter: true,
                returnToPausedAfter: false
            )
            return
        }

        if let primaryRun = destState.primaryActiveRun {
            restorePhaseForActiveRun(primaryRun, bot: destinationBot)
            return
        }

        if wasListeningLike {
            await beginListening(for: destinationBot, playReadyEarcon: true)
        } else if !destState.draft.isEmpty {
            phase = .paused(hasDraft: true, undoDiscardDeadline: nil)
            await audioIO.deactivateSession()
            publishState()
        } else {
            phase = .idle
            await audioIO.deactivateSession()
            publishState()
        }
    }

    /// Replays a prior assistant turn on tap (beep >=120 ms -> spoken text TTS, never resending to T3).
    public func replayTurn(id turnId: String) async {
        guard let bot = activeBotProfile(),
              var state = botStates[bot.id],
              let turn = state.turns.first(where: { $0.id == turnId && $0.role == .assistant }) else {
            return
        }
        audioSuspendedByDisconnect = false
        clearAfterBargeIn()

        // If this turn was sitting in unread pending replies, mark it read now.
        state.pendingRepliesToSpeak.removeAll { $0.id == turnId }
        if state.pendingRepliesToSpeak.isEmpty {
            state.hasUnreadReply = false
        }
        botStates[bot.id] = state

        let wasActive = phase.isSessionActive
        let wasPaused = {
            if case .paused = phase { return true }
            return false
        }()

        cancelGatekeeper()
        cancelPostSpeechTask()
        await stopListeningPipeline(preserveProvisional: true)
        await cancelSpeakingPlayback()
        cancelSlowWaitTimer()
        cancelGraceTimer()
        cancelPatientHoldingTimer()
        cancelIdleCutoffTimer()

        startSpeaking(
            turn: turn,
            bot: bot,
            autoListenAfter: wasActive && !wasPaused,
            returnToPausedAfter: wasPaused
        )
    }

    /// Stops all active audio and returns to `.idle`, deactivating the audio session.
    public func stopSession(preserveDraft: Bool = true) async {
        sessionGeneration &+= 1
        speechEpoch &+= 1
        activeBargeInToken = nil
        audioSuspendedByDisconnect = false
        clearAfterBargeIn()
        cancelGatekeeper()
        cancelPostSpeechTask()
        cancelScribeRecoveryTask()
        cancelT3ReconnectTask()
        await stopListeningPipeline(preserveProvisional: preserveDraft)
        await cancelSpeakingPlayback()
        cancelSlowWaitTimer()
        cancelGraceTimer()
        cancelPatientHoldingTimer()
        cancelIdleCutoffTimer()
        cancelUndoDiscardTimer()
        openInT3ThreadId = nil

        if !preserveDraft, let botId = activeBotId {
            botStates[botId]?.draft.clear()
            botStates[botId]?.pendingDispatch = nil
        }

        phase = .idle
        statusBanner = nil
        await audioIO.deactivateSession()
        publishState()
    }

    /// Returns whether hands-free voice barge-in is currently enabled.
    public func isBargeInEnabled() -> Bool {
        bargeInEnabled
    }

    /// Enables or disables hands-free voice barge-in. Physical/remote interrupts always remain active.
    public func setBargeInEnabled(_ enabled: Bool) async {
        guard bargeInEnabled != enabled else { return }
        bargeInEnabled = enabled

        if case .speaking = phase, let bot = activeBotProfile() {
            if enabled {
                let token = BargeInMonitoringToken(
                    sessionGeneration: sessionGeneration,
                    speechGeneration: speechGeneration,
                    botId: bot.id
                )
                activeBargeInToken = token
                await audioIO.startBargeInMonitoring(enabled: true) { [weak self] bufferedPCM in
                    Task { await self?.handleBargeInSpeechConfirmed(bufferedPCM: bufferedPCM, token: token) }
                }
            } else {
                activeBargeInToken = nil
                await audioIO.stopBargeInMonitoring()
                await audioIO.setPlaybackDucking(false)
            }
        }
    }

    /// Handles confirmed voice barge-in during TTS playback.
    /// ONLY fires while `.speaking`, `bargeInEnabled`, audio not suspended, and (when provided)
    /// the exact `(sessionGeneration, speechGeneration, botId)` monitoring token still matches.
    /// Cancels TTS + HTTP stream WITHOUT canceling any T3 run, keeps the live audio handoff buffer
    /// continuous across Scribe startup, and flushes all pre-roll + post-onset PCM in strict FIFO order.
    public func handleBargeInSpeechConfirmed(
        bufferedPCM: [Data],
        token: BargeInMonitoringToken? = nil
    ) async {
        guard bargeInEnabled,
              !audioSuspendedByDisconnect,
              case .speaking = phase,
              let bot = activeBotProfile() else {
            return
        }

        if let token {
            guard token.sessionGeneration == sessionGeneration,
                  token.speechGeneration == speechGeneration,
                  token.botId == bot.id,
                  activeBargeInToken == token else {
                return
            }
        }

        let expectedSessionGen = sessionGeneration
        activeBargeInToken = nil
        afterBargeIn = true
        afterBargeInBotId = bot.id
        let hasDraft = !(botStates[bot.id]?.draft.isEmpty ?? true)
        phase = .listening(hasDraft: hasDraft)
        publishState()

        await cancelSpeakingPlayback(preserveBargeInHandoff: true)
        guard sessionGeneration == expectedSessionGen,
              !audioSuspendedByDisconnect,
              activeBotId == bot.id,
              phase.isListeningLike else {
            await audioIO.stopBargeInMonitoring()
            return
        }
        await beginListening(
            for: bot,
            playReadyEarcon: false,
            preRollPCM: bufferedPCM,
            preserveBargeInHandoff: true
        )
    }

    /// Handles physical/remote play-pause interrupts (AirPods stem, steering wheel, Lock Screen).
    /// - While `.speaking`: interrupts playback and opens mic (identical to Action Button / tap interrupt).
    /// - While `.listening(hasDraft: true)` / `.holding` / `.grace`: sends draft.
    /// - While `.idle`: starts listening.
    /// Rejects delayed remote callbacks when audio was suspended by route disconnect.
    public func handleRemotePlayPauseInterrupt() async {
        guard !audioSuspendedByDisconnect else { return }
        await startObservingTransport()
        guard !audioSuspendedByDisconnect, let bot = activeBotProfile() else { return }
        openInT3ThreadId = nil

        switch phase {
        case .idle:
            await startSessionListening(for: bot)

        case .speaking:
            await interruptSpeakingAndListen(for: bot)

        case .listening(let hasDraft):
            if hasDraft || !(botStates[bot.id]?.draft.isEmpty ?? true) {
                await dispatchActiveDraft()
            } else {
                await stopSession(preserveDraft: true)
            }

        case .holding:
            await dispatchActiveDraft()

        case .grace:
            cancelGraceTimer()
            await dispatchActiveDraft()

        case .paused:
            await resumeListeningFromPaused(for: bot)

        case .offline:
            await retryFromOffline(for: bot)

        case .working, .queued, .waitingForApproval:
            break
        }
    }

    /// Handles earbud/headset disconnect (`.oldDeviceUnavailable`).
    /// Synchronously invalidates `sessionGeneration` and suspends audio BEFORE any `await` so
    /// in-flight barge-in handoffs, commits/dispatches, or subsequent T3 completions can NEVER
    /// reopen the mic, send a draft, or auto-play TTS until the user explicitly resumes.
    public func handleAudioRouteDisconnected() async {
        // Synchronously invalidate all in-flight session transitions BEFORE any `await`.
        sessionGeneration &+= 1
        speechEpoch &+= 1
        activeBargeInToken = nil
        audioSuspendedByDisconnect = true
        clearAfterBargeIn()
        cancelGatekeeper()
        cancelScribeRecoveryTask()
        cancelIdleCutoffTimer()
        cancelPatientHoldingTimer()
        cancelGraceTimer()
        cancelPostSpeechTask()
        cancelSlowWaitTimer()

        guard let bot = activeBotProfile() else {
            await cancelSpeakingPlayback(preserveBargeInHandoff: false)
            await stopListeningPipeline(preserveProvisional: true)
            await audioIO.deactivateSession()
            return
        }

        switch phase {
        case .listening, .holding, .grace:
            await stopListeningPipeline(preserveProvisional: true)
            await audioIO.stopBargeInMonitoring()
            let hasDraft = !(botStates[bot.id]?.draft.isEmpty ?? true)
            phase = .paused(hasDraft: hasDraft, undoDiscardDeadline: nil)
            statusBanner = nil
            publishState()
            await audioIO.deactivateSession()

        case .speaking:
            await cancelSpeakingPlayback(preserveBargeInHandoff: false)
            let hasDraft = !(botStates[bot.id]?.draft.isEmpty ?? true)
            phase = .paused(hasDraft: hasDraft, undoDiscardDeadline: nil)
            statusBanner = nil
            publishState()
            await audioIO.deactivateSession()

        case .working, .queued, .waitingForApproval:
            // Preserve active T3 runs in `botStates`, pause UI, silence cues/replies until explicit resume.
            await cancelSpeakingPlayback(preserveBargeInHandoff: false)
            let hasDraft = !(botStates[bot.id]?.draft.isEmpty ?? true)
            phase = .paused(hasDraft: hasDraft, undoDiscardDeadline: nil)
            statusBanner = nil
            publishState()
            await audioIO.deactivateSession()

        case .idle, .paused, .offline:
            await cancelSpeakingPlayback(preserveBargeInHandoff: false)
            await stopListeningPipeline(preserveProvisional: true)
            await audioIO.deactivateSession()
        }
    }

    /// Notifies the engine of local speech onset (for barge-in or cancelling in-flight gatekeeper / grace sends).
    public func handleLocalSpeechOnset() async {
        speechEpoch &+= 1
        cancelGatekeeper()

        guard let bot = activeBotProfile() else { return }
        if case .grace = phase {
            cancelGraceTimer()
            let hasDraft = !(botStates[bot.id]?.draft.isEmpty ?? true)
            phase = .listening(hasDraft: hasDraft)
            scheduleIdleCutoff(for: bot)
            publishState()
        } else if case .holding = phase {
            phase = .listening(hasDraft: true)
            schedulePatientHoldingTimerIfNeeded(for: bot)
            scheduleIdleCutoff(for: bot)
            publishState()
        }
    }

    /// Evaluates the configured `TurnEndGatekeeper` against the current draft tail.
    /// Cancelled immediately on speech onset, transcript arrival, bot switch, or stop.
    public func evaluateGatekeeperOnPause() async {
        cancelPauseEvaluationTimer()
        guard let bot = activeBotProfile(),
              phase.isListeningLike,
              let state = botStates[bot.id],
              !state.draft.isEmpty else {
            return
        }

        cancelGatekeeper()

        let botId = bot.id
        let policy = bot.turnPolicy
        let snapshot = state.draft.snapshot()
        let lastSentence = state.lastBotSentence
        let bargeInFlag = afterBargeIn && (afterBargeInBotId == botId)
        let capturedSessionGen = sessionGeneration
        let capturedSpeechEpoch = speechEpoch

        let task = Task { [weak self] in
            guard let self else { return }
            let outcome = await self.gatekeeper.evaluate(
                draftTail: snapshot.text,
                botLastSentence: lastSentence,
                policy: policy,
                afterBargeIn: bargeInFlag
            )
            guard !Task.isCancelled else { return }
            await self.applyGatekeeperOutcome(
                outcome,
                botId: botId,
                expectedSessionGen: capturedSessionGen,
                expectedSpeechEpoch: capturedSpeechEpoch,
                expectedRevision: snapshot.revision
            )
        }
        gatekeeperTask = task
        await task.value
    }

    private func applyGatekeeperOutcome(
        _ outcome: GatekeeperOutcome,
        botId: String,
        expectedSessionGen: UInt64,
        expectedSpeechEpoch: UInt64,
        expectedRevision: UInt64
    ) async {
        gatekeeperTask = nil

        // Verify ALL guards still match before acting on `.send` or `.stopOnly`.
        guard !Task.isCancelled,
              activeBotId == botId,
              sessionGeneration == expectedSessionGen,
              speechEpoch == expectedSpeechEpoch,
              phase.isListeningLike,
              let latestState = botStates[botId],
              latestState.draft.revision == expectedRevision,
              let bot = activeBotProfile() else {
            return
        }

        switch outcome {
        case .wait:
            break
        case .send:
            scheduleSendGrace(expectedRevision: expectedRevision, for: bot)
        case .stopOnly:
            clearAfterBargeIn()
            await stopSession(preserveDraft: false)
        }
    }

    // MARK: - Session Start, Preflight & Listening Pipeline

    private func startSessionListening(for bot: BotProfile) async {
        sessionGeneration &+= 1
        clearAfterBargeIn()
        audioSuspendedByDisconnect = false
        activeError = nil
        statusBanner = nil

        let connected = await ensureConnectedWithPreflight(for: bot, pendingSend: false)
        guard connected else { return }

        // If this bot had an unread reply waiting from while idle, speak it first!
        if let pendingReply = popPendingReply(for: bot.id) {
            botStates[bot.id]?.hasUnreadReply = false
            startSpeaking(
                turn: pendingReply,
                bot: bot,
                autoListenAfter: true,
                returnToPausedAfter: false
            )
            return
        }

        await beginListening(for: bot, playReadyEarcon: true)
    }

    private func resumeListeningFromPaused(for bot: BotProfile) async {
        cancelUndoDiscardTimer()
        clearAfterBargeIn()
        audioSuspendedByDisconnect = false
        botStates[bot.id]?.undoDiscardedDraft = nil
        botStates[bot.id]?.undoDiscardDeadline = nil
        statusBanner = nil
        activeError = nil

        let connected = await ensureConnectedWithPreflight(for: bot, pendingSend: false)
        guard connected else { return }

        // If a reply arrived while audio was suspended/paused and no draft is in progress, speak it first!
        if botStates[bot.id]?.draft.isEmpty == true,
           let pendingReply = popPendingReply(for: bot.id) {
            botStates[bot.id]?.hasUnreadReply = false
            startSpeaking(
                turn: pendingReply,
                bot: bot,
                autoListenAfter: true,
                returnToPausedAfter: false
            )
            return
        }

        await beginListening(for: bot, playReadyEarcon: true)
    }

    private func retryFromOffline(for bot: BotProfile) async {
        cancelT3ReconnectTask()
        let hasPendingDispatch = botStates[bot.id]?.pendingDispatch != nil
        let connected = await ensureConnectedWithPreflight(for: bot, pendingSend: hasPendingDispatch)
        guard connected else { return }

        statusBanner = nil
        activeError = nil

        if hasPendingDispatch, !(botStates[bot.id]?.draft.isEmpty ?? true) {
            await dispatchActiveDraft()
        } else if let primaryRun = botStates[bot.id]?.primaryActiveRun {
            restorePhaseForActiveRun(primaryRun, bot: bot)
        } else {
            await beginListening(for: bot, playReadyEarcon: true)
        }
    }

    private func ensureConnectedWithPreflight(for bot: BotProfile, pendingSend: Bool) async -> Bool {
        let expectedSessionGen = sessionGeneration
        if await transport.isConnected {
            guard sessionGeneration == expectedSessionGen, !audioSuspendedByDisconnect else { return false }
            let subscribed = await ensureSubscribed(threadId: bot.threadId)
            guard sessionGeneration == expectedSessionGen, !audioSuspendedByDisconnect else { return false }
            if subscribed {
                return true
            }
            let fallbackStatus = await reachabilityProbe.check()
            guard sessionGeneration == expectedSessionGen, !audioSuspendedByDisconnect else { return false }
            let reason: OfflineReason = (fallbackStatus == .offline) ? .networkDown : .hostAsleep
            await enterOffline(reason: reason, for: bot, keepPendingDispatch: pendingSend)
            return false
        }

        // Socket is not connected: any previous subscription cache belongs to a dead socket.
        subscribedThreads.removeAll()

        let reachability = await reachabilityProbe.check()
        guard sessionGeneration == expectedSessionGen, !audioSuspendedByDisconnect else { return false }

        switch reachability {
        case .hostAsleep:
            await enterOffline(reason: .hostAsleep, for: bot, keepPendingDispatch: pendingSend)
            return false
        case .offline:
            await enterOffline(reason: .networkDown, for: bot, keepPendingDispatch: pendingSend)
            return false
        case .online:
            do {
                try await transport.connect()
                guard sessionGeneration == expectedSessionGen, !audioSuspendedByDisconnect else { return false }
                let subscribed = await ensureSubscribed(threadId: bot.threadId)
                guard sessionGeneration == expectedSessionGen, !audioSuspendedByDisconnect else { return false }
                guard subscribed else {
                    throw T3WebSocketError.connectionClosed("Thread subscription failed to synchronize.")
                }
                return true
            } catch {
                guard sessionGeneration == expectedSessionGen, !audioSuspendedByDisconnect else { return false }
                let fallbackStatus = await reachabilityProbe.check()
                guard sessionGeneration == expectedSessionGen, !audioSuspendedByDisconnect else { return false }
                let reason: OfflineReason = (fallbackStatus == .offline) ? .networkDown : .hostAsleep
                await enterOffline(reason: reason, for: bot, keepPendingDispatch: pendingSend)
                return false
            }
        }
    }

    private func enterOffline(reason: OfflineReason, for bot: BotProfile, keepPendingDispatch: Bool) async {
        clearAfterBargeIn()
        cancelGatekeeper()
        cancelPostSpeechTask()
        await stopListeningPipeline(preserveProvisional: true)
        await cancelSpeakingPlayback()
        cancelSlowWaitTimer()
        cancelGraceTimer()
        cancelPatientHoldingTimer()
        cancelIdleCutoffTimer()

        if !keepPendingDispatch {
            botStates[bot.id]?.pendingDispatch?.inFlight = false
        } else if var pending = botStates[bot.id]?.pendingDispatch {
            pending.inFlight = false
            botStates[bot.id]?.pendingDispatch = pending
        }

        let hasDraft = !(botStates[bot.id]?.draft.isEmpty ?? true)
        phase = .offline(reason: reason, hasDraft: hasDraft)
        statusBanner = (reason == .hostAsleep) ? "\(config.hostDisplayName) is asleep" : "Offline"
        publishState()

        await audioCues.playEarcon(.error)
        let line = (reason == .hostAsleep)
            ? "\(config.hostDisplayName) is asleep, holding your message"
            : "Offline, holding your message"
        await audioCues.speakNarrator(line)
        await audioIO.deactivateSession()
    }

    @discardableResult
    private func ensureSubscribed(threadId: String) async -> Bool {
        if subscribedThreads.contains(threadId) {
            // Verify synchronization even on cached threads in case AppState replaced the
            // underlying subscription concurrently and it is still synchronizing!
            do {
                try await transport.waitUntilSynchronized(threadId: threadId)
                return true
            } catch {
                subscribedThreads.remove(threadId)
            }
        }
        do {
            _ = try await transport.subscribeThread(threadId: threadId, afterSequence: nil)
            try await transport.waitUntilSynchronized(threadId: threadId)
            subscribedThreads.insert(threadId)
            return true
        } catch {
            subscribedThreads.remove(threadId)
            return false
        }
    }

    private func beginListening(
        for bot: BotProfile,
        playReadyEarcon: Bool,
        preRollPCM: [Data] = [],
        preserveBargeInHandoff: Bool = false
    ) async {
        let expectedSessionGen = sessionGeneration
        await cancelSpeakingPlayback(preserveBargeInHandoff: preserveBargeInHandoff)
        guard sessionGeneration == expectedSessionGen,
              !audioSuspendedByDisconnect,
              activeBotId == bot.id else {
            await audioIO.stopBargeInMonitoring()
            return
        }

        cancelScribeRecoveryTask()
        await stopListeningPipeline(preserveProvisional: true)
        guard sessionGeneration == expectedSessionGen,
              !audioSuspendedByDisconnect,
              activeBotId == bot.id else {
            await audioIO.stopBargeInMonitoring()
            return
        }

        cancelGraceTimer()
        cancelGatekeeper()
        cancelUndoDiscardTimer()
        activeError = nil
        statusBanner = nil
        scribeReconnectAttempts = 0

        let hasDraft = !(botStates[bot.id]?.draft.isEmpty ?? true)
        phase = .listening(hasDraft: hasDraft)
        publishState()

        if playReadyEarcon {
            await audioCues.playEarcon(.ready)
            guard sessionGeneration == expectedSessionGen,
                  !audioSuspendedByDisconnect,
                  activeBotId == bot.id,
                  phase.isListeningLike else {
                await audioIO.stopBargeInMonitoring()
                return
            }
        }

        let opened = await openScribeAndCapture(
            for: bot,
            expectedSessionGen: expectedSessionGen,
            preRollPCM: preRollPCM
        )
        guard opened else { return }

        scheduleIdleCutoff(for: bot)
        schedulePatientHoldingTimerIfNeeded(for: bot)
    }

    /// Starts a fresh Scribe session + microphone capture without touching `DraftBuffer`.
    /// Uses a single FIFO `AsyncStream<Data>` so pre-roll, barge-in handoff chunks, and live capture
    /// chunks are guaranteed to arrive at Scribe in strict chronological order with zero drops or reordering.
    @discardableResult
    private func openScribeAndCapture(
        for bot: BotProfile,
        expectedSessionGen: UInt64? = nil,
        preRollPCM: [Data] = []
    ) async -> Bool {
        let targetSessionGen = expectedSessionGen ?? sessionGeneration
        scribeGeneration &+= 1
        let myGen = scribeGeneration
        let scribe = scribeFactory.makeSession()
        activeScribe = scribe

        let events = await scribe.makeEventStream()
        scribeEventTask = Task { [weak self] in
            for await event in events {
                if Task.isCancelled { break }
                await self?.handleScribeEvent(event, generation: myGen)
            }
        }

        // Bounded stream (~6.4 s @ 100 ms chunks) prevents unbounded memory growth if Scribe writes stall.
        let (pcmStream, pcmContinuation) = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingNewest(64))
        pcmForwardingContinuation?.finish()
        pcmForwardingTask?.cancel()
        pcmForwardingContinuation = pcmContinuation
        for chunk in preRollPCM where !chunk.isEmpty {
            pcmContinuation.yield(chunk)
        }

        do {
            try await scribe.start()
            guard scribeGeneration == myGen,
                  sessionGeneration == targetSessionGen,
                  !audioSuspendedByDisconnect,
                  phase.isListeningLike,
                  !Task.isCancelled else {
                pcmContinuation.finish()
                if scribeGeneration == myGen {
                    pcmForwardingContinuation = nil
                    await audioIO.stopBargeInMonitoring()
                }
                await scribe.stop()
                return false
            }

            let forwarding = Task {
                for await chunk in pcmStream {
                    if Task.isCancelled { break }
                    await scribe.sendAudio(chunk)
                }
            }
            pcmForwardingTask = forwarding

            try await audioIO.startCapture(
                onPCM16k: { pcm in
                    pcmContinuation.yield(pcm)
                },
                onLocalSpeechOnset: { [weak self] in
                    Task { await self?.handleLocalSpeechOnset() }
                }
            )

            guard scribeGeneration == myGen,
                  sessionGeneration == targetSessionGen,
                  !audioSuspendedByDisconnect,
                  phase.isListeningLike,
                  !Task.isCancelled else {
                pcmContinuation.finish()
                forwarding.cancel()
                if scribeGeneration == myGen {
                    pcmForwardingContinuation = nil
                    pcmForwardingTask = nil
                    await audioIO.stopCapture()
                    await audioIO.stopBargeInMonitoring()
                }
                await scribe.stop()
                return false
            }
            return true
        } catch {
            pcmContinuation.finish()
            guard scribeGeneration == myGen else {
                // A newer Scribe session already replaced this one; NEVER touch its forwarding task or audio!
                await scribe.stop()
                return false
            }
            pcmForwardingTask?.cancel()
            pcmForwardingContinuation = nil
            pcmForwardingTask = nil
            await audioIO.stopBargeInMonitoring()
            guard sessionGeneration == targetSessionGen,
                  !audioSuspendedByDisconnect else {
                await scribe.stop()
                return false
            }
            await failListeningIntoPaused(for: bot, errorMessage: error.localizedDescription)
            return false
        }
    }

    private func failListeningIntoPaused(for bot: BotProfile, errorMessage: String) async {
        clearAfterBargeIn()
        activeError = errorMessage
        cancelIdleCutoffTimer()
        cancelPatientHoldingTimer()
        cancelGraceTimer()
        cancelGatekeeper()
        await stopListeningPipeline(preserveProvisional: true)
        let draftExists = !(botStates[bot.id]?.draft.isEmpty ?? true)
        phase = .paused(hasDraft: draftExists, undoDiscardDeadline: nil)
        publishState()
        await audioCues.playEarcon(.error)
        await audioIO.deactivateSession()
    }

    /// Stops mic capture, drains queued PCM into Scribe, sends a final `scribe.commit()` and awaits
    /// `.committed` all under ONE shared end-to-end bounded deadline (`config.finalCommitTimeout`)
    /// so stalled Scribe writes can never wedge dispatch indefinitely.
    private func commitAndStopListeningPipeline() async {
        let myScribeGen = scribeGeneration
        let mySessionGen = sessionGeneration
        let capturedScribe = activeScribe

        await audioIO.stopCapture()
        let deadline = clock.now.addingTimeInterval(max(0, config.finalCommitTimeout))
        var drainedInTime = true

        if scribeGeneration == myScribeGen {
            pcmForwardingContinuation?.finish()
            pcmForwardingContinuation = nil
            if let forwarding = pcmForwardingTask {
                pcmForwardingTask = nil
                let drainBudget = max(0, deadline.timeIntervalSince(clock.now))
                drainedInTime = await awaitTaskWithTimeout(forwarding, timeout: drainBudget)
            }
        }

        guard scribeGeneration == myScribeGen, sessionGeneration == mySessionGen else {
            if let capturedScribe {
                await capturedScribe.stop()
            }
            return
        }

        if drainedInTime, let scribe = capturedScribe {
            let remainingForCommit = deadline.timeIntervalSince(clock.now)
            if remainingForCommit > 0 {
                let beforeSeq = scribeCommitSequence
                let commitTask = Task {
                    await scribe.commit()
                }
                let commitSent = await awaitTaskWithTimeout(commitTask, timeout: remainingForCommit)
                if commitSent, scribeGeneration == myScribeGen, sessionGeneration == mySessionGen {
                    let remainingAfterSend = deadline.timeIntervalSince(clock.now)
                    if remainingAfterSend > 0 {
                        await awaitFinalCommit(since: beforeSeq, timeout: remainingAfterSend)
                    }
                }
            }
        }

        guard scribeGeneration == myScribeGen, sessionGeneration == mySessionGen else {
            if let capturedScribe {
                await capturedScribe.stop()
            }
            return
        }

        await stopListeningPipeline(preserveProvisional: true)
    }

    private func awaitTaskWithTimeout(_ task: Task<Void, Never>, timeout: TimeInterval) async -> Bool {
        guard timeout > 0 else {
            task.cancel()
            return false
        }
        let clock = self.clock
        final class RaceState: @unchecked Sendable {
            private let lock = NSLock()
            private var resolved = false
            private var continuation: CheckedContinuation<Bool, Never>?
            private var pendingResult: Bool?

            func attach(_ cont: CheckedContinuation<Bool, Never>) {
                let immediate: Bool? = lock.withLock {
                    if let pending = pendingResult {
                        pendingResult = nil
                        return pending
                    }
                    continuation = cont
                    return nil
                }
                if let immediate {
                    cont.resume(returning: immediate)
                }
            }

            func finish(_ value: Bool) -> Bool {
                let cont: CheckedContinuation<Bool, Never>? = lock.withLock {
                    guard !resolved else { return nil }
                    resolved = true
                    if let c = continuation {
                        continuation = nil
                        return c
                    }
                    pendingResult = value
                    return nil
                }
                cont?.resume(returning: value)
                return cont != nil || lock.withLock { pendingResult == value }
            }
        }

        let race = RaceState()
        let timeoutTask = Task {
            try? await clock.sleep(for: timeout)
            if race.finish(false) {
                task.cancel()
            }
        }
        let completionWatcher = Task {
            await task.value
            if race.finish(true) {
                timeoutTask.cancel()
            }
        }
        let result = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            race.attach(continuation)
        }
        timeoutTask.cancel()
        if !result {
            task.cancel()
            completionWatcher.cancel()
        }
        return result
    }

    private func awaitFinalCommit(since beforeSeq: UInt64, timeout: TimeInterval) async {
        guard activeScribe != nil, timeout > 0, scribeCommitSequence == beforeSeq else { return }
        let timeoutTask = Task { [weak self] in
            guard let self else { return }
            try? await self.clock.sleep(for: timeout)
            await self.resumePendingCommitWaiter()
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            if scribeCommitSequence != beforeSeq {
                continuation.resume()
                return
            }
            if let existing = pendingCommitWaiter {
                existing.resume()
            }
            pendingCommitWaiter = continuation
        }
        timeoutTask.cancel()
    }

    private func resumePendingCommitWaiter() {
        if let waiter = pendingCommitWaiter {
            pendingCommitWaiter = nil
            waiter.resume()
        }
    }

    private func stopListeningPipeline(preserveProvisional: Bool) async {
        scribeGeneration &+= 1
        resumePendingCommitWaiter()
        scribeEventTask?.cancel()
        scribeEventTask = nil
        pcmForwardingContinuation?.finish()
        pcmForwardingContinuation = nil
        pcmForwardingTask?.cancel()
        pcmForwardingTask = nil
        await audioIO.stopCapture()
        if let scribe = activeScribe {
            activeScribe = nil
            await scribe.stop()
        }
        if preserveProvisional, let botId = activeBotId {
            botStates[botId]?.draft.preserveProvisionalOnDisconnect()
        }
    }

    private func pauseOrStopFromEmptyListening() async {
        guard let bot = activeBotProfile() else {
            await stopSession(preserveDraft: true)
            return
        }
        speechEpoch &+= 1
        clearAfterBargeIn()
        cancelGatekeeper()
        await stopListeningPipeline(preserveProvisional: true)
        cancelIdleCutoffTimer()
        cancelPatientHoldingTimer()
        cancelGraceTimer()

        if let pendingReply = popPendingReply(for: bot.id) {
            startSpeaking(
                turn: pendingReply,
                bot: bot,
                autoListenAfter: false,
                returnToPausedAfter: false
            )
            return
        }

        phase = .idle
        statusBanner = nil
        await audioIO.deactivateSession()
        publishState()
    }

    private func pauseKeepingDraft(for bot: BotProfile) async {
        let expectedSessionGen = sessionGeneration
        speechEpoch &+= 1
        clearAfterBargeIn()
        cancelGatekeeper()
        await stopListeningPipeline(preserveProvisional: true)
        guard sessionGeneration == expectedSessionGen,
              activeBotId == bot.id else {
            return
        }
        cancelIdleCutoffTimer()
        cancelPatientHoldingTimer()
        cancelGraceTimer()

        let hasDraft = !(botStates[bot.id]?.draft.isEmpty ?? true)
        phase = .paused(hasDraft: hasDraft, undoDiscardDeadline: nil)
        statusBanner = nil
        publishState()

        await audioCues.speakNarrator("Mic off")

        // Recheck session ownership after `"Mic off"` so Stop / bot switch / resume during narrator
        // playback NEVER pops a queued reply, starts TTS, or deactivates a newly started audio session.
        guard sessionGeneration == expectedSessionGen,
              !audioSuspendedByDisconnect,
              activeBotId == bot.id,
              case .paused = phase else {
            return
        }

        // If a reply arrived while the user was actively drafting, play it now that listening paused!
        if let pendingReply = popPendingReply(for: bot.id) {
            startSpeaking(
                turn: pendingReply,
                bot: bot,
                autoListenAfter: false,
                returnToPausedAfter: true
            )
            return
        }

        await audioIO.deactivateSession()
    }

    private func discardPausedDraftWithUndo(for bot: BotProfile) async {
        clearAfterBargeIn()
        guard var state = botStates[bot.id], !state.draft.isEmpty else { return }
        let stashed = state.draft.fullText
        let deadline = clock.now.addingTimeInterval(config.undoDiscardWindow)
        state.draft.clear()
        state.undoDiscardedDraft = stashed
        state.undoDiscardDeadline = deadline
        state.pendingDispatch = nil
        botStates[bot.id] = state

        phase = .paused(hasDraft: false, undoDiscardDeadline: deadline)
        statusBanner = "Draft discarded · Tap to undo"
        publishState()

        cancelUndoDiscardTimer()
        let botId = bot.id
        let window = config.undoDiscardWindow
        undoDiscardTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.clock.sleep(for: window)
                await self.expireUndoDiscardWindow(for: botId, expectedDeadline: deadline)
            } catch {
                // Cancelled by undo or resume.
            }
        }
    }

    private func expireUndoDiscardWindow(for botId: String, expectedDeadline: Date) {
        undoDiscardTask = nil
        guard var state = botStates[botId],
              state.undoDiscardDeadline == expectedDeadline else {
            return
        }
        state.undoDiscardedDraft = nil
        state.undoDiscardDeadline = nil
        botStates[botId] = state

        if activeBotId == botId, case .paused(let hasDraft, _) = phase {
            phase = .paused(hasDraft: hasDraft, undoDiscardDeadline: nil)
            statusBanner = nil
            publishState()
        }
    }

    // MARK: - Scribe Events (Draft-Safe + Bounded Reconnect!)

    private func handleScribeEvent(_ event: ScribeEvent, generation: UInt64) async {
        guard generation == scribeGeneration,
              let bot = activeBotProfile(),
              phase.isListeningLike else {
            return
        }

        switch event {
        case .connected:
            scribeReconnectAttempts = 0

        case .partial(let text):
            let changed = botStates[bot.id]?.draft.applyPartial(text) ?? false
            if changed {
                speechEpoch &+= 1
                cancelGatekeeper()
                if case .grace = phase {
                    cancelGraceTimer()
                }
                let hasDraft = !(botStates[bot.id]?.draft.isEmpty ?? true)
                phase = .listening(hasDraft: hasDraft)
                scheduleIdleCutoff(for: bot)
                schedulePatientHoldingTimerIfNeeded(for: bot)
                if hasDraft {
                    schedulePauseEvaluationTimer(for: bot)
                }
                publishState()
            }

        case .committed(let text):
            // Crucial draft-safety rule: segment auto-commits (~36 s) append to DraftBuffer
            // and NEVER wipe or auto-dispatch a turn!
            scribeCommitSequence &+= 1
            _ = botStates[bot.id]?.draft.applyCommitted(text)
            resumePendingCommitWaiter()
            if botStates[bot.id]?.isCommittingOrDispatching != true {
                speechEpoch &+= 1
                cancelGatekeeper()
                if case .grace = phase {
                    cancelGraceTimer()
                }
                let hasDraft = !(botStates[bot.id]?.draft.isEmpty ?? true)
                phase = .listening(hasDraft: hasDraft)
                scheduleIdleCutoff(for: bot)
                schedulePatientHoldingTimerIfNeeded(for: bot)
                if hasDraft {
                    schedulePauseEvaluationTimer(for: bot)
                }
            }
            publishState()

        case .turnProbability(let probability):
            lastTurnProbability = probability

        case .disconnected(let reason):
            // Socket drop NEVER wipes or dispatches the draft!
            scribeCommitSequence &+= 1
            resumePendingCommitWaiter()
            botStates[bot.id]?.draft.preserveProvisionalOnDisconnect()

            // If we're already committing/sending, let the dispatch flow finish cleanly.
            guard botStates[bot.id]?.isCommittingOrDispatching != true else {
                publishState()
                return
            }

            // Immediately cancel any in-flight gatekeeper evaluation or send grace timer so a
            // Scribe disconnect during `.grace` NEVER dispatches an unfinished draft.
            speechEpoch &+= 1
            cancelGatekeeper()
            cancelGraceTimer()
            if case .grace = phase {
                let hasDraft = !(botStates[bot.id]?.draft.isEmpty ?? true)
                phase = .listening(hasDraft: hasDraft)
            }
            publishState()

            // Launch recovery in a fresh engine-owned task so stopping `scribeEventTask`
            // NEVER self-cancels reconnect or error earcon playback!
            let expectedSessionGen = sessionGeneration
            cancelScribeRecoveryTask()
            scribeRecoveryTask = Task { [weak self] in
                guard let self else { return }
                await self.recoverFromScribeDisconnect(
                    bot: bot,
                    reason: reason,
                    expectedSessionGen: expectedSessionGen
                )
            }
        }
    }

    private func recoverFromScribeDisconnect(
        bot: BotProfile,
        reason: String?,
        expectedSessionGen: UInt64
    ) async {
        scribeRecoveryTask = nil
        guard !Task.isCancelled,
              sessionGeneration == expectedSessionGen,
              activeBotId == bot.id,
              phase.isListeningLike,
              botStates[bot.id]?.isCommittingOrDispatching != true else {
            return
        }

        // Stop capture on the dead session, then attempt bounded reconnect (never silently discard speech!).
        await stopListeningPipeline(preserveProvisional: true)
        guard !Task.isCancelled,
              sessionGeneration == expectedSessionGen,
              activeBotId == bot.id,
              phase.isListeningLike else {
            return
        }

        if scribeReconnectAttempts < config.maxScribeReconnectAttempts {
            scribeReconnectAttempts += 1
            _ = await openScribeAndCapture(for: bot)
        } else {
            await failListeningIntoPaused(
                for: bot,
                errorMessage: reason ?? "Speech recognition disconnected."
            )
        }
    }

    private func cancelScribeRecoveryTask() {
        scribeRecoveryTask?.cancel()
        scribeRecoveryTask = nil
    }

    // MARK: - Dispatching a Turn (Per-Bot Reservation, Stable IDs, Final Commit)

    private func scheduleSendGrace(expectedRevision: UInt64, for bot: BotProfile) {
        cancelGraceTimer()
        cancelPatientHoldingTimer()
        phase = .grace
        publishState()

        let delay = config.sendGraceDuration
        let botId = bot.id
        graceTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.clock.sleep(for: delay)
                await self.handleGraceTimerFired(botId: botId, expectedRevision: expectedRevision)
            } catch {
                // Cancelled by speech onset or immediate tap.
            }
        }
    }

    private func handleGraceTimerFired(botId: String, expectedRevision: UInt64) async {
        // Clear self-reference BEFORE dispatching so `cancelGraceTimer()` never self-cancels this task!
        graceTask = nil
        guard activeBotId == botId,
              case .grace = phase,
              let state = botStates[botId],
              state.draft.revision == expectedRevision,
              !state.draft.isEmpty else {
            return
        }
        await dispatchActiveDraft()
    }

    private func dispatchActiveDraft() async {
        guard let bot = activeBotProfile() else { return }
        let dispatchSessionGeneration = sessionGeneration

        // Synchronous per-bot reservation guard BEFORE any `await`: prevents rapid double-taps!
        guard botStates[bot.id]?.isCommittingOrDispatching != true,
              botStates[bot.id]?.pendingDispatch?.inFlight != true else {
            return
        }
        botStates[bot.id]?.isCommittingOrDispatching = true
        var reservationMessageId: String?
        var dispatchAccepted = false
        defer {
            botStates[bot.id]?.isCommittingOrDispatching = false
            if !dispatchAccepted,
               let msgId = reservationMessageId,
               botStates[bot.id]?.pendingDispatch?.messageId == msgId {
                botStates[bot.id]?.pendingDispatch?.inFlight = false
            }
        }

        speechEpoch &+= 1
        cancelGatekeeper()
        cancelIdleCutoffTimer()
        cancelPatientHoldingTimer()
        cancelGraceTimer()

        // Request final Scribe commit (bounded wait) before tearing down Scribe so final words aren't clipped.
        await commitAndStopListeningPipeline()

        guard sessionGeneration == dispatchSessionGeneration,
              !audioSuspendedByDisconnect,
              !isPausedPhase,
              activeBotId == bot.id,
              phase.isSessionActive else {
            return
        }

        guard let currentState = botStates[bot.id] else { return }
        let draftText = currentState.draft.fullText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !draftText.isEmpty else {
            phase = .idle
            await audioIO.deactivateSession()
            publishState()
            return
        }

        // Reuse the SAME (commandId, messageId) across retries of the same draft text!
        let reservation: PendingDispatch
        if var existing = currentState.pendingDispatch, existing.text == draftText {
            existing.inFlight = true
            reservation = existing
        } else {
            reservation = PendingDispatch(
                commandId: "cmd-\(UUID().uuidString.lowercased())",
                messageId: "msg-\(UUID().uuidString.lowercased())",
                text: draftText,
                expectedRevision: currentState.draft.revision,
                committedSegmentCount: currentState.draft.committedSegments.count,
                inFlight: true
            )
        }
        reservationMessageId = reservation.messageId
        botStates[bot.id]?.pendingDispatch = reservation

        // Verify connectivity AND a synchronized thread subscription before sending;
        // if offline or subscription fails, hold draft + stable reservation intact!
        let connected = await ensureConnectedWithPreflight(for: bot, pendingSend: true)
        guard connected else { return }

        guard sessionGeneration == dispatchSessionGeneration,
              !audioSuspendedByDisconnect,
              !isPausedPhase,
              activeBotId == bot.id,
              phase.isSessionActive else {
            return
        }

        let subscribed = await ensureSubscribed(threadId: bot.threadId)
        guard subscribed else {
            guard sessionGeneration == dispatchSessionGeneration,
                  !audioSuspendedByDisconnect,
                  activeBotId == bot.id,
                  phase.isSessionActive else {
                return
            }
            let reachability = await reachabilityProbe.check()
            guard sessionGeneration == dispatchSessionGeneration,
                  !audioSuspendedByDisconnect,
                  activeBotId == bot.id,
                  phase.isSessionActive else {
                return
            }
            let reason: OfflineReason = (reachability == .offline) ? .networkDown : .hostAsleep
            await enterOffline(reason: reason, for: bot, keepPendingDispatch: true)
            return
        }

        guard sessionGeneration == dispatchSessionGeneration,
              !audioSuspendedByDisconnect,
              !isPausedPhase,
              activeBotId == bot.id,
              phase.isSessionActive else {
            return
        }

        let wrappedText = VoicePromptBuilder.wrapUserMessage(reservation.text, maxWords: config.maxWords)

        do {
            _ = try await transport.dispatchUserMessage(
                threadId: bot.threadId,
                text: wrappedText,
                commandId: reservation.commandId,
                messageId: reservation.messageId
            )
            dispatchAccepted = true
        } catch {
            // If T3 already emitted an event referencing `reservation.messageId`, the turn was accepted
            // even though the dispatch ACK was lost. Do NOT leave the draft stuck or enter offline!
            if botStates[bot.id]?.acceptedUserMessageIds.contains(reservation.messageId) == true {
                dispatchAccepted = true
                publishState()
                return
            }

            // Preserve draft and exact reservation IDs on genuine dispatch failure.
            botStates[bot.id]?.pendingDispatch?.inFlight = false
            guard sessionGeneration == dispatchSessionGeneration,
                  activeBotId == bot.id,
                  phase.isSessionActive else {
                publishState()
                return
            }
            let reachability = await reachabilityProbe.check()
            guard sessionGeneration == dispatchSessionGeneration,
                  activeBotId == bot.id,
                  phase.isSessionActive else {
                publishState()
                return
            }
            let reason: OfflineReason = (reachability == .offline) ? .networkDown : .hostAsleep
            await enterOffline(reason: reason, for: bot, keepPendingDispatch: true)
            return
        }

        let startedAt = clock.now
        var state = botStates[bot.id] ?? PerBotState()
        state.reconcileAcceptedUserMessage(reservation.messageId, botId: bot.id, at: startedAt)
        if state.pendingDispatch?.messageId == reservation.messageId {
            state.pendingDispatch = nil
            state.draft.clearDispatched(
                expectedRevision: reservation.expectedRevision,
                committedSegmentCount: reservation.committedSegmentCount,
                sentText: reservation.text
            )
        }
        if !state.turns.contains(where: { $0.id == reservation.messageId }) {
            state.turns.append(
                VoiceTurn(
                    id: reservation.messageId,
                    role: .user,
                    botId: bot.id,
                    fullText: reservation.text,
                    spokenText: reservation.text,
                    createdAt: startedAt,
                    runId: nil,
                    userMessageId: reservation.messageId
                )
            )
        }

        let alreadySettled = state.settledUserMessageIds.contains(reservation.messageId)

        // Only add placeholder working run if T3 events haven't already registered or settled this messageId.
        if !alreadySettled,
           state.existingRun(runId: reservation.messageId, userMessageId: reservation.messageId) == nil {
            state.upsertRun(.working(
                runId: reservation.messageId,
                userMessageId: reservation.messageId,
                startedAt: startedAt
            ))
        }
        botStates[bot.id] = state

        // If the user stopped the session or switched bots while awaiting the dispatch ACK,
        // keep per-bot state updated above without hijacking foreground phase or audio!
        guard sessionGeneration == dispatchSessionGeneration,
              activeBotId == bot.id,
              phase.isSessionActive else {
            publishState()
            return
        }

        clearAfterBargeIn()
        activeError = nil
        statusBanner = nil

        // If the turn already completed/failed before the ACK arrived, preserve whatever foreground
        // phase the completion/failure handler already transitioned into (e.g. `.speaking` or `.listening`).
        if alreadySettled {
            publishState()
            return
        }

        if let primaryRun = state.primaryActiveRun {
            switch primaryRun {
            case .working(let runId, _, let start):
                phase = .working(runId: runId, startedAt: start)
            case .queued(let runId, _, let pos, let start):
                phase = .queued(runId: runId, position: pos, startedAt: start)
            case .waitingForApproval(let runId, _):
                phase = .waitingForApproval(runId: runId)
            }
        } else {
            phase = .working(runId: reservation.messageId, startedAt: startedAt)
        }
        publishState()

        await audioCues.playEarcon(.sent)

        guard sessionGeneration == dispatchSessionGeneration,
              activeBotId == bot.id,
              phase.isSessionActive else {
            return
        }

        // Announce any queued run that arrived before dispatch ACK resolved (once per queued runId).
        if let queuedRun = botStates[bot.id]?.activeRuns.values.first(where: { run in
            if case .queued(let qRunId, _, _, _) = run {
                return !(botStates[bot.id]?.announcedQueuedRunIds.contains(qRunId) ?? true)
            }
            return false
        }), case .queued(let qRunId, _, _, _) = queuedRun {
            botStates[bot.id]?.announcedQueuedRunIds.insert(qRunId)
            await audioCues.speakNarrator("\(bot.name) is busy, I queued it")
        }

        guard sessionGeneration == dispatchSessionGeneration,
              activeBotId == bot.id,
              phase.isSessionActive else {
            return
        }

        // If an earlier reply arrived while the user was drafting this follow-up, play it now!
        if let pendingReply = popPendingReply(for: bot.id) {
            startSpeaking(
                turn: pendingReply,
                bot: bot,
                autoListenAfter: true,
                returnToPausedAfter: false
            )
            return
        }

        if case .working(let runId, _) = phase {
            startSlowWaitCues(for: bot, runKey: runId)
        }
    }

    // MARK: - T3 Run Event Handling & Bounded Reconnect

    private func handleT3Event(_ event: T3RunEvent) async {
        switch event {
        case .queued(let threadId, let runId, let userMessageId, let position, _):
            guard let bot = bot(forThreadId: threadId) else { return }
            let startedAt = clock.now
            var state = botStates[bot.id] ?? PerBotState()
            state.reconcileAcceptedUserMessage(userMessageId, botId: bot.id, at: startedAt)
            state.upsertRun(.queued(
                runId: runId,
                userMessageId: userMessageId,
                position: position,
                startedAt: startedAt
            ))

            if bot.id == activeBotId {
                if let primary = state.primaryActiveRun, case .queued(let primaryId, _, let pos, let start) = primary {
                    cancelSlowWaitTimer()
                    if !audioSuspendedByDisconnect && !phase.isListeningLike && !isCurrentlySpeaking && phase.isSessionActive {
                        phase = .queued(runId: primaryId, position: pos, startedAt: start)
                    }
                }
                let canAnnounceNow = !audioSuspendedByDisconnect && !phase.isListeningLike && !isCurrentlySpeaking && phase.isSessionActive
                let shouldAnnounceQueued = canAnnounceNow && state.announcedQueuedRunIds.insert(runId).inserted
                botStates[bot.id] = state
                publishState()
                // Speak busy queue line once per queued runId.
                if shouldAnnounceQueued {
                    await audioCues.speakNarrator("\(bot.name) is busy, I queued it")
                }
            } else {
                botStates[bot.id] = state
                publishState()
            }

        case .working(let threadId, let runId, let userMessageId):
            guard let bot = bot(forThreadId: threadId) else { return }
            var state = botStates[bot.id] ?? PerBotState()
            state.reconcileAcceptedUserMessage(userMessageId, botId: bot.id, at: clock.now)
            let existingStart: Date
            let alreadyTimingSameWork: Bool
            if let existing = state.existingRun(runId: runId, userMessageId: userMessageId),
               case .working(_, _, let start) = existing {
                existingStart = start
                alreadyTimingSameWork = true
            } else {
                existingStart = clock.now
                alreadyTimingSameWork = false
            }

            state.upsertRun(.working(
                runId: runId,
                userMessageId: userMessageId,
                startedAt: existingStart
            ))
            botStates[bot.id] = state

            if bot.id == activeBotId, !audioSuspendedByDisconnect, !phase.isListeningLike, !isCurrentlySpeaking, phase.isSessionActive {
                if let primary = state.primaryActiveRun, case .working(let activeId, _, let start) = primary {
                    phase = .working(runId: activeId, startedAt: start)
                    publishState()
                    if !alreadyTimingSameWork || slowWaitTask == nil {
                        startSlowWaitCues(for: bot, runKey: activeId)
                    }
                } else {
                    publishState()
                }
            } else {
                publishState()
            }

        case .waitingForApproval(let threadId, let runId, let userMessageId):
            guard let bot = bot(forThreadId: threadId) else { return }
            var state = botStates[bot.id] ?? PerBotState()
            state.reconcileAcceptedUserMessage(userMessageId, botId: bot.id, at: clock.now)
            state.upsertRun(.waitingForApproval(
                runId: runId,
                userMessageId: userMessageId
            ))
            botStates[bot.id] = state

            if bot.id == activeBotId {
                // Stop slow-wait ticks immediately on approval wait!
                cancelSlowWaitTimer()
                if !audioSuspendedByDisconnect && !phase.isListeningLike && !isCurrentlySpeaking && phase.isSessionActive {
                    phase = .waitingForApproval(runId: runId)
                    publishState()
                    await audioCues.speakNarrator("Needs you in T3")
                } else {
                    publishState()
                }
            } else {
                publishState()
                if !audioSuspendedByDisconnect && phase.isSessionActive {
                    await audioCues.playSoftTick()
                }
            }

        case .completed(let threadId, let runId, let userMessageId, let answerText):
            guard let bot = bot(forThreadId: threadId) else { return }
            let split = VoiceTextSplitter.split(answerText)
            let turn = VoiceTurn(
                id: "reply-\(runId)",
                role: .assistant,
                botId: bot.id,
                fullText: split.full,
                spokenText: split.spoken,
                createdAt: clock.now,
                runId: runId,
                userMessageId: userMessageId
            )

            var state = botStates[bot.id] ?? PerBotState()
            state.reconcileAcceptedUserMessage(userMessageId, botId: bot.id, at: clock.now)
            if let userMessageId, !userMessageId.isEmpty {
                state.settledUserMessageIds.insert(userMessageId)
            }
            state.turns.append(turn)
            state.lastBotSentence = Self.extractLastSentence(from: split.spoken)
            // Remove ONLY this completed run; any other queued/active runs remain tracked!
            state.removeRun(runId: runId, userMessageId: userMessageId)

            if bot.id == activeBotId {
                cancelSlowWaitTimer()

                // Stopped (`.idle`) or route-disconnected sessions MUST NEVER auto-play TTS or earcons!
                if case .idle = phase {
                    state.pendingRepliesToSpeak.append(turn)
                    state.hasUnreadReply = true
                    botStates[bot.id] = state
                    publishState()
                    return
                }
                if audioSuspendedByDisconnect {
                    state.pendingRepliesToSpeak.append(turn)
                    state.hasUnreadReply = true
                    botStates[bot.id] = state
                    publishState()
                    return
                }

                // Never talk over the user while actively speaking/drafting or already hearing a reply!
                if phase.isListeningLike || isCurrentlySpeaking {
                    state.pendingRepliesToSpeak.append(turn)
                    botStates[bot.id] = state
                    publishState()
                } else {
                    let wasPaused: Bool = {
                        if case .paused = phase { return true }
                        return false
                    }()
                    botStates[bot.id] = state
                    startSpeaking(
                        turn: turn,
                        bot: bot,
                        autoListenAfter: !wasPaused,
                        returnToPausedAfter: wasPaused
                    )
                }
            } else {
                // Background bot reply: chime + pill dot, speak only when switched back!
                state.pendingRepliesToSpeak.append(turn)
                state.hasUnreadReply = true
                botStates[bot.id] = state
                publishState()
                if !audioSuspendedByDisconnect && phase.isSessionActive {
                    await audioCues.playSoftTick()
                }
            }

        case .failed(let threadId, let runId, let userMessageId, let reason):
            guard let bot = bot(forThreadId: threadId) else { return }
            var state = botStates[bot.id] ?? PerBotState()
            state.reconcileAcceptedUserMessage(userMessageId, botId: bot.id, at: clock.now)
            if let userMessageId, !userMessageId.isEmpty {
                state.settledUserMessageIds.insert(userMessageId)
            }
            state.removeRun(runId: runId, userMessageId: userMessageId)
            botStates[bot.id] = state

            if bot.id == activeBotId {
                cancelSlowWaitTimer()
                activeError = reason
                if audioSuspendedByDisconnect {
                    publishState()
                    return
                }
                if let remainingRun = state.primaryActiveRun, phase.isSessionActive, !phase.isListeningLike {
                    restorePhaseForActiveRun(remainingRun, bot: bot)
                } else if !phase.isListeningLike && phase.isSessionActive {
                    phase = .idle
                    publishState()
                    await audioCues.playEarcon(.error)
                    await audioIO.deactivateSession()
                } else {
                    publishState()
                }
            } else {
                publishState()
            }

        case .disconnected:
            subscribedThreads.removeAll()
            let hasAnyActiveRun = botStates.values.contains(where: \.isBusy)
            guard phase.isSessionActive || hasAnyActiveRun, let bot = activeBotProfile() else {
                return
            }
            if case .working = phase {
                cancelSlowWaitTimer()
            }
            scheduleBoundedT3Reconnect(for: bot)

        case .reconnected:
            // If our own bounded reconnect loop is actively awaiting thread synchronization,
            // keep its single retry budget alive until synchronization actually succeeds!
            if t3ReconnectTask != nil {
                return
            }
            if let bot = activeBotProfile() {
                if audioSuspendedByDisconnect {
                    publishState()
                    return
                }
                if case .offline = phase {
                    statusBanner = nil
                    if let primaryRun = botStates[bot.id]?.primaryActiveRun {
                        restorePhaseForActiveRun(primaryRun, bot: bot)
                    } else {
                        let hasDraft = !(botStates[bot.id]?.draft.isEmpty ?? true)
                        phase = .paused(hasDraft: hasDraft, undoDiscardDeadline: nil)
                        publishState()
                    }
                } else if case .working(let runId, _) = phase, slowWaitTask == nil {
                    startSlowWaitCues(for: bot, runKey: runId)
                }
            }

        case .authExpired:
            cancelT3ReconnectTask()
            cancelSlowWaitTimer()
            activeError = "T3 pairing expired. Please re-pair."
            await stopSession(preserveDraft: true)
        }
    }

    private func scheduleBoundedT3Reconnect(for bot: BotProfile) {
        // Keep the existing bounded retry budget intact if a reconnect loop is already running.
        guard t3ReconnectTask == nil else { return }
        let backoffs = config.t3ReconnectBackoffSeconds
        let botId = bot.id

        t3ReconnectTask = Task { [weak self] in
            guard let self else { return }
            await self.runBoundedT3Reconnect(forBotId: botId, backoffs: backoffs)
        }
    }

    private func threadsNeedingSubscription() -> [String] {
        var needed = Set<String>()
        if let activeBot = activeBotProfile() {
            needed.insert(activeBot.threadId)
        }
        for bot in bots where botStates[bot.id]?.isBusy == true {
            needed.insert(bot.threadId)
        }
        return needed.sorted()
    }

    private func runBoundedT3Reconnect(forBotId botId: String, backoffs: [TimeInterval]) async {
        defer { t3ReconnectTask = nil }

        for delay in backoffs {
            guard !Task.isCancelled else { return }
            let targetThreads = threadsNeedingSubscription()
            if await transport.isConnected {
                var allSubscribed = true
                for threadId in targetThreads where !subscribedThreads.contains(threadId) {
                    if !(await ensureSubscribed(threadId: threadId)) {
                        allSubscribed = false
                        break
                    }
                }
                let currentNeeded = threadsNeedingSubscription()
                if allSubscribed,
                   currentNeeded.allSatisfy({ subscribedThreads.contains($0) }) {
                    if let bot = activeBotProfile(),
                       phase.isSessionActive,
                       !audioSuspendedByDisconnect,
                       let primary = botStates[bot.id]?.primaryActiveRun,
                       !phase.isListeningLike,
                       !isCurrentlySpeaking {
                        restorePhaseForActiveRun(primary, bot: bot)
                    }
                    return
                }
            }

            let reachability = await reachabilityProbe.check()
            guard !Task.isCancelled else { return }

            if reachability == .online {
                do {
                    try await transport.reconnectAndResubscribe()
                    var allSynchronized = true
                    for threadId in targetThreads {
                        do {
                            try await transport.waitUntilSynchronized(threadId: threadId)
                            subscribedThreads.insert(threadId)
                        } catch {
                            if !(await ensureSubscribed(threadId: threadId)) {
                                allSynchronized = false
                                break
                            }
                        }
                    }
                    let currentNeeded = threadsNeedingSubscription()
                    if allSynchronized,
                       currentNeeded.allSatisfy({ subscribedThreads.contains($0) }) {
                        if let bot = activeBotProfile(),
                           phase.isSessionActive,
                           !audioSuspendedByDisconnect,
                           let primary = botStates[bot.id]?.primaryActiveRun,
                           !phase.isListeningLike,
                           !isCurrentlySpeaking {
                            restorePhaseForActiveRun(primary, bot: bot)
                        }
                        return
                    }
                } catch {
                    // Fall through to backoff before next retry.
                }
            }

            do {
                try await clock.sleep(for: delay)
            } catch {
                return
            }
        }

        guard !Task.isCancelled else { return }
        let finalTargetThreads = threadsNeedingSubscription()
        if await transport.isConnected,
           finalTargetThreads.allSatisfy({ subscribedThreads.contains($0) }) {
            return
        }

        t3ReconnectTask = nil
        if phase.isSessionActive, !audioSuspendedByDisconnect, let bot = activeBotProfile() {
            let finalReachability = await reachabilityProbe.check()
            guard !Task.isCancelled, phase.isSessionActive, !audioSuspendedByDisconnect else { return }
            let reason: OfflineReason = (finalReachability == .offline) ? .networkDown : .hostAsleep
            await enterOffline(reason: reason, for: bot, keepPendingDispatch: true)
        }
    }

    private func cancelT3ReconnectTask() {
        t3ReconnectTask?.cancel()
        t3ReconnectTask = nil
    }

    // MARK: - Playback & TTS (Pre-Speech Beep >= 120 ms + Narrator Fallback)

    private var isCurrentlySpeaking: Bool {
        if case .speaking = phase { return true }
        return false
    }

    private func startSpeaking(
        turn: VoiceTurn,
        bot: BotProfile,
        autoListenAfter: Bool,
        returnToPausedAfter: Bool
    ) {
        speechGeneration &+= 1
        let myGen = speechGeneration
        speakingTask?.cancel()
        cancelPostSpeechTask()

        phase = .speaking(replyId: turn.id)
        activeError = nil
        statusBanner = nil
        publishState()

        speakingTask = Task { [weak self] in
            guard let self else { return }
            await self.runSpeakingPipeline(
                turn: turn,
                bot: bot,
                generation: myGen,
                autoListenAfter: autoListenAfter,
                returnToPausedAfter: returnToPausedAfter
            )
        }
    }

    private func runSpeakingPipeline(
        turn: VoiceTurn,
        bot: BotProfile,
        generation: UInt64,
        autoListenAfter: Bool,
        returnToPausedAfter: Bool
    ) async {
        // 1. Pre-speech beep strictly BEFORE TTS playback with >= 120 ms lead time.
        await audioCues.playEarcon(.preSpeechBeep)
        guard !Task.isCancelled, speechGeneration == generation else { return }

        do {
            try await clock.sleep(for: config.preSpeechBeepLeadTime)
        } catch {
            return
        }
        guard !Task.isCancelled, speechGeneration == generation else { return }

        // 2. Speak `spokenText` (which has `<screen_only>` stripped), falling back to narrator if TTS fails.
        let spoken = turn.spokenText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !spoken.isEmpty {
            do {
                let pcmStream = try await ttsClient.synthesizeStream(text: spoken, voiceId: bot.voiceId)
                guard !Task.isCancelled, speechGeneration == generation else { return }
                if bargeInEnabled {
                    let token = BargeInMonitoringToken(
                        sessionGeneration: sessionGeneration,
                        speechGeneration: generation,
                        botId: bot.id
                    )
                    activeBargeInToken = token
                    await audioIO.startBargeInMonitoring(enabled: true) { [weak self] bufferedPCM in
                        Task { await self?.handleBargeInSpeechConfirmed(bufferedPCM: bufferedPCM, token: token) }
                    }
                    guard !Task.isCancelled, speechGeneration == generation else {
                        activeBargeInToken = nil
                        await audioIO.stopBargeInMonitoring()
                        await audioIO.setPlaybackDucking(false)
                        return
                    }
                }
                try await audioIO.playPCM24kStream(pcmStream)
                if speechGeneration == generation {
                    activeBargeInToken = nil
                    await audioIO.stopBargeInMonitoring()
                    await audioIO.setPlaybackDucking(false)
                }
            } catch is CancellationError {
                if speechGeneration == generation {
                    activeBargeInToken = nil
                    await audioIO.stopBargeInMonitoring()
                    await audioIO.setPlaybackDucking(false)
                }
                return
            } catch {
                if speechGeneration == generation {
                    activeBargeInToken = nil
                    await audioIO.stopBargeInMonitoring()
                    await audioIO.setPlaybackDucking(false)
                }
                guard !Task.isCancelled, speechGeneration == generation else { return }
                await audioCues.speakNarrator(spoken)
            }
        }

        guard !Task.isCancelled, speechGeneration == generation else { return }

        // Clear `speakingTask` BEFORE post-speech transitions so auto-listening NEVER self-cancels!
        speakingTask = nil

        // 3. Post-speech transition.
        if let nextPending = popPendingReply(for: bot.id) {
            startSpeaking(
                turn: nextPending,
                bot: bot,
                autoListenAfter: autoListenAfter,
                returnToPausedAfter: returnToPausedAfter
            )
            return
        }

        if let primaryRun = botStates[bot.id]?.primaryActiveRun {
            restorePhaseForActiveRun(primaryRun, bot: bot)
            return
        }

        if returnToPausedAfter {
            let hasDraft = !(botStates[bot.id]?.draft.isEmpty ?? true)
            phase = .paused(hasDraft: hasDraft, undoDiscardDeadline: nil)
            await audioIO.deactivateSession()
            publishState()
        } else if autoListenAfter {
            // Launch auto-listen in a fresh engine-owned task detached from `speakingTask`.
            let expectedSessionGen = sessionGeneration
            postSpeechTask = Task { [weak self] in
                guard let self else { return }
                await self.runAutoListenAfterSpeech(for: bot, expectedSessionGen: expectedSessionGen)
            }
        } else {
            phase = .idle
            await audioIO.deactivateSession()
            publishState()
        }
    }

    private func runAutoListenAfterSpeech(for bot: BotProfile, expectedSessionGen: UInt64) async {
        postSpeechTask = nil
        guard !Task.isCancelled,
              sessionGeneration == expectedSessionGen,
              activeBotId == bot.id else {
            return
        }
        await beginListening(for: bot, playReadyEarcon: true)
    }

    private func interruptSpeakingAndListen(for bot: BotProfile) async {
        let expectedSessionGen = sessionGeneration
        afterBargeIn = true
        afterBargeInBotId = bot.id
        await cancelSpeakingPlayback(preserveBargeInHandoff: false)
        guard sessionGeneration == expectedSessionGen,
              !audioSuspendedByDisconnect,
              activeBotId == bot.id else {
            return
        }
        await beginListening(for: bot, playReadyEarcon: true)
    }

    private func cancelSpeakingPlayback(preserveBargeInHandoff: Bool = false) async {
        speechGeneration &+= 1
        activeBargeInToken = nil
        speakingTask?.cancel()
        speakingTask = nil
        if !preserveBargeInHandoff {
            await audioIO.stopBargeInMonitoring()
        }
        await audioIO.setPlaybackDucking(false)
        await ttsClient.cancelAll()
        await audioIO.stopPlayback()
        await audioCues.stopNarrator()
    }

    private var isPausedPhase: Bool {
        if case .paused = phase { return true }
        return false
    }

    private func clearAfterBargeIn() {
        afterBargeIn = false
        afterBargeInBotId = nil
    }

    private func cancelPostSpeechTask() {
        postSpeechTask?.cancel()
        postSpeechTask = nil
    }

    private func announceBotName(_ bot: BotProfile, expectedSessionGen: UInt64) async {
        let name = bot.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        do {
            let stream = try await ttsClient.synthesizeStream(text: name, voiceId: bot.voiceId)
            guard sessionGeneration == expectedSessionGen,
                  !audioSuspendedByDisconnect,
                  activeBotId == bot.id else {
                await ttsClient.cancelAll()
                return
            }
            try await audioIO.playPCM24kStream(stream)
        } catch is CancellationError {
            return
        } catch {
            guard sessionGeneration == expectedSessionGen,
                  !audioSuspendedByDisconnect,
                  activeBotId == bot.id else {
                return
            }
            await audioCues.speakNarrator(name)
        }
    }

    // MARK: - Timers (Slow Wait, Idle Cutoff, Patient Holding, Undo)

    private func startSlowWaitCues(for bot: BotProfile, runKey: String) {
        cancelSlowWaitTimer()
        slowWaitRunKey = runKey

        let policy = bot.turnPolicy
        let firstTick = config.slowWaitFirstTick
        let narratorAt = config.slowWaitNarratorDelay
        let repeatInterval = config.slowWaitRepeatInterval
        let botId = bot.id

        slowWaitTask = Task { [weak self] in
            guard let self else { return }
            do {
                // 1. 8 s soft tick
                try await self.clock.sleep(for: firstTick)
                guard await self.isSlowWaitStillActive(botId: botId, runKey: runKey) else { return }
                await self.audioCues.playSoftTick()

                // 2. 30 s: narrator "Still on it" on .brisk bots ONLY; soft tick on .patient bots
                let deltaTo30 = max(0, narratorAt - firstTick)
                if deltaTo30 > 0 {
                    try await self.clock.sleep(for: deltaTo30)
                }
                guard await self.isSlowWaitStillActive(botId: botId, runKey: runKey) else { return }
                if policy == .brisk {
                    await self.audioCues.speakNarrator("Still on it")
                } else {
                    await self.audioCues.playSoftTick()
                }

                // 3. Quiet tick every 15 s thereafter (45 s, 60 s, ...)
                while !Task.isCancelled {
                    try await self.clock.sleep(for: repeatInterval)
                    guard await self.isSlowWaitStillActive(botId: botId, runKey: runKey) else { return }
                    await self.audioCues.playSoftTick()
                }
            } catch {
                // Cancelled when run finishes, enters approval wait, or user switches bots.
            }
        }
    }

    private func isSlowWaitStillActive(botId: String, runKey: String) -> Bool {
        guard activeBotId == botId, slowWaitRunKey == runKey else { return false }
        if case .working = phase {
            return true
        }
        return false
    }

    private func cancelSlowWaitTimer() {
        slowWaitTask?.cancel()
        slowWaitTask = nil
        slowWaitRunKey = nil
    }

    private func scheduleIdleCutoff(for bot: BotProfile) {
        cancelIdleCutoffTimer()
        let hasDraft = !(botStates[bot.id]?.draft.isEmpty ?? true)
        let delay = hasDraft ? config.inProgressDraftIdleCutoff : config.emptyDraftIdleCutoff
        let botId = bot.id

        idleCutoffTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.clock.sleep(for: delay)
                await self.handleIdleCutoffExpired(for: botId)
            } catch {
                // Cancelled on new speech, send, or stop.
            }
        }
    }

    private func handleIdleCutoffExpired(for botId: String) async {
        // Clear self-reference BEFORE pausing so `cancelIdleCutoffTimer()` never self-cancels `"Mic off"`!
        idleCutoffTask = nil
        guard activeBotId == botId,
              phase.isListeningLike,
              let bot = activeBotProfile() else {
            return
        }
        await pauseKeepingDraft(for: bot)
    }

    private func cancelIdleCutoffTimer() {
        idleCutoffTask?.cancel()
        idleCutoffTask = nil
    }

    private func schedulePatientHoldingTimerIfNeeded(for bot: BotProfile) {
        cancelPatientHoldingTimer()
        guard bot.turnPolicy == .patient,
              !(botStates[bot.id]?.draft.isEmpty ?? true) else {
            return
        }
        let delay = config.patientHoldingDelay
        let botId = bot.id
        patientHoldingTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.clock.sleep(for: delay)
                await self.enterHoldingIfStillPatientListening(for: botId)
            } catch {
                // Cancelled on new speech or send.
            }
        }
    }

    private func enterHoldingIfStillPatientListening(for botId: String) {
        patientHoldingTask = nil
        guard activeBotId == botId,
              case .listening(let hasDraft) = phase,
              hasDraft else {
            return
        }
        phase = .holding
        publishState()
    }

    private func cancelPatientHoldingTimer() {
        patientHoldingTask?.cancel()
        patientHoldingTask = nil
    }

    private func schedulePauseEvaluationTimer(for bot: BotProfile) {
        cancelPauseEvaluationTimer()
        guard let state = botStates[bot.id], !state.draft.isEmpty else { return }
        let delay = TurnGatekeeperPolicy.forTurnPolicy(bot.turnPolicy).silenceThresholdSeconds
        let botId = bot.id
        let expectedSessionGen = sessionGeneration
        let expectedSpeechEpoch = speechEpoch
        let expectedRevision = state.draft.revision

        pauseEvaluationTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.clock.sleep(for: delay)
                await self.handlePauseEvaluationTimerFired(
                    botId: botId,
                    expectedSessionGen: expectedSessionGen,
                    expectedSpeechEpoch: expectedSpeechEpoch,
                    expectedRevision: expectedRevision
                )
            } catch {
                // Cancelled on speech onset, newer transcript, send, pause, or stop.
            }
        }
    }

    private func handlePauseEvaluationTimerFired(
        botId: String,
        expectedSessionGen: UInt64,
        expectedSpeechEpoch: UInt64,
        expectedRevision: UInt64
    ) async {
        pauseEvaluationTask = nil
        guard activeBotId == botId,
              sessionGeneration == expectedSessionGen,
              speechEpoch == expectedSpeechEpoch,
              phase.isListeningLike,
              let state = botStates[botId],
              state.draft.revision == expectedRevision,
              !state.draft.isEmpty else {
            return
        }
        await evaluateGatekeeperOnPause()
    }

    private func cancelPauseEvaluationTimer() {
        pauseEvaluationTask?.cancel()
        pauseEvaluationTask = nil
    }

    private func cancelGraceTimer() {
        graceTask?.cancel()
        graceTask = nil
    }

    private func cancelGatekeeper() {
        cancelPauseEvaluationTimer()
        gatekeeperTask?.cancel()
        gatekeeperTask = nil
    }

    private func cancelUndoDiscardTimer() {
        undoDiscardTask?.cancel()
        undoDiscardTask = nil
    }

    // MARK: - Internal Helpers

    private func restorePhaseForActiveRun(_ run: BotRunState, bot: BotProfile) {
        switch run {
        case .working(let runId, _, let startedAt):
            phase = .working(runId: runId, startedAt: startedAt)
            publishState()
            startSlowWaitCues(for: bot, runKey: runId)
        case .queued(let runId, _, let position, let startedAt):
            phase = .queued(runId: runId, position: position, startedAt: startedAt)
            publishState()
        case .waitingForApproval(let runId, _):
            phase = .waitingForApproval(runId: runId)
            publishState()
        }
    }

    private func popPendingReply(for botId: String) -> VoiceTurn? {
        guard var state = botStates[botId], !state.pendingRepliesToSpeak.isEmpty else {
            return nil
        }
        let next = state.pendingRepliesToSpeak.removeFirst()
        botStates[botId] = state
        return next
    }

    private func activeBotProfile() -> BotProfile? {
        if let activeBotId, let match = bots.first(where: { $0.id == activeBotId }) {
            return match
        }
        return bots.first(where: \.pinned) ?? bots.first
    }

    private func bot(forThreadId threadId: String) -> BotProfile? {
        bots.first(where: { $0.threadId == threadId })
    }

    private func computeOrbLabel(for phase: VoicePhase, canUndo: Bool) -> String {
        switch phase {
        case .idle:
            return "Tap to talk"
        case .listening:
            return "Listening"
        case .holding:
            return "Holding · say \"go ahead\" or tap"
        case .grace:
            return "Listening"
        case .working(_, let startedAt):
            let elapsed = clock.now.timeIntervalSince(startedAt)
            return "Working \(VoiceUIState.formatElapsed(elapsed))"
        case .queued:
            return "Queued"
        case .waitingForApproval:
            return "Needs you in T3"
        case .speaking:
            return "Speaking"
        case .paused(let hasDraft, _):
            if canUndo {
                return "Undo available"
            }
            return hasDraft ? "Paused · draft kept" : "Paused"
        case .offline(let reason, let hasDraft):
            switch reason {
            case .hostAsleep:
                return hasDraft ? "\(config.hostDisplayName) asleep · draft kept" : "\(config.hostDisplayName) asleep"
            case .networkDown:
                return hasDraft ? "Offline · draft kept" : "Offline"
            }
        }
    }

    private func publishState() {
        let snapshot = currentState()
        for continuation in stateContinuations.values {
            continuation.yield(snapshot)
        }
    }

    private static func extractLastSentence(from text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let parts = trimmed.split(whereSeparator: { $0 == "." || $0 == "!" || $0 == "?" || $0 == "\n" })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return parts.last ?? trimmed
    }

    // MARK: - Urgent Alert Coordination

    private enum UrgentAlertReturnTarget: Sendable {
        case idle
        case paused
        case activeRun
        case offline(OfflineReason)
    }

    private var urgentAlertReturnTarget: UrgentAlertReturnTarget?

    /// Switches to `botId` (parking any prior bot's draft cleanly) and enters `.listening`
    /// idempotently without accidentally dispatching an existing draft or undoing a discard.
    @discardableResult
    public func startListeningForBot(id botId: String) async -> Bool {
        guard let destinationBot = bots.first(where: { $0.id == botId }) else {
            return false
        }

        await startObservingTransport()
        openInT3ThreadId = nil

        // Already listening on the target bot: stay in `.listening` idempotently
        // while invalidating any in-flight gatekeeper evaluation or pending grace send.
        if activeBotId == destinationBot.id, phase.isListeningLike {
            speechEpoch &+= 1
            cancelGatekeeper()
            cancelGraceTimer()
            let hasDraft = !(botStates[destinationBot.id]?.draft.isEmpty ?? true)
            phase = .listening(hasDraft: hasDraft)
            publishState()
            return true
        }

        sessionGeneration &+= 1
        let targetSessionGen = sessionGeneration
        speechEpoch &+= 1
        audioSuspendedByDisconnect = false
        clearAfterBargeIn()
        urgentAlertReturnTarget = nil
        cancelGatekeeper()
        cancelPostSpeechTask()
        cancelScribeRecoveryTask()
        cancelSlowWaitTimer()
        cancelGraceTimer()
        cancelPatientHoldingTimer()
        cancelIdleCutoffTimer()
        cancelUndoDiscardTimer()

        await stopListeningPipeline(preserveProvisional: true)
        await cancelSpeakingPlayback()

        guard sessionGeneration == targetSessionGen else { return false }

        activeBotId = destinationBot.id
        activeError = nil
        statusBanner = nil

        // Never undo a prior discard when explicitly replying by voice to an urgent alert.
        botStates[destinationBot.id]?.undoDiscardedDraft = nil
        botStates[destinationBot.id]?.undoDiscardDeadline = nil

        let connected = await ensureConnectedWithPreflight(for: destinationBot, pendingSend: false)
        guard connected,
              sessionGeneration == targetSessionGen,
              activeBotId == destinationBot.id else {
            return false
        }

        await beginListening(for: destinationBot, playReadyEarcon: true)
        return sessionGeneration == targetSessionGen && activeBotId == destinationBot.id && phase.isListeningLike
    }

    /// Single-owner urgent alert TTS playback coordinated through `VoiceSessionEngine`.
    ///
    /// - Automatic reads (`isAutomatic == true`) NEVER interrupt active TTS or active mic capture,
    ///   and recheck `shouldProceedBeforePlayback` immediately before playback (after synthesis) so a
    ///   route change to `.phoneSpeaker` or `.unknown` aborts playback cleanly.
    /// - Explicit reads (`isAutomatic == false`) cancel any active playback and explicitly pause
    ///   capture first (preserving draft).
    /// - Restores the prior phase and deactivates `audioIO` cleanly when returning to `.idle`/`.paused`.
    @discardableResult
    public func speakUrgentAlert(
        alertId: String,
        text: String,
        botId: String,
        isAutomatic: Bool,
        shouldProceedBeforePlayback: (@Sendable () async -> Bool)? = nil
    ) async -> Bool {
        let spoken = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !spoken.isEmpty else { return false }

        if isAutomatic {
            // Never interrupt active speaking, active recording, or disconnect-suspended audio for automatic playback.
            if audioSuspendedByDisconnect || isCurrentlySpeaking || phase.isListeningLike {
                return false
            }
            if let shouldProceedBeforePlayback, !(await shouldProceedBeforePlayback()) {
                return false
            }
            // Re-check after awaiting route probe in case capture, speaking, or disconnect occurred concurrently.
            if audioSuspendedByDisconnect || isCurrentlySpeaking || phase.isListeningLike {
                return false
            }
        } else {
            audioSuspendedByDisconnect = false
        }

        let returnTarget = resolveUrgentAlertReturnTarget()
        urgentAlertReturnTarget = returnTarget

        if !isAutomatic {
            cancelGatekeeper()
            cancelGraceTimer()
            cancelPatientHoldingTimer()
            cancelIdleCutoffTimer()
            if phase.isListeningLike {
                await stopListeningPipeline(preserveProvisional: true)
            }
            await cancelSpeakingPlayback()
        } else {
            cancelPostSpeechTask()
        }

        if let targetBot = bots.first(where: { $0.id == botId }), activeBotId != targetBot.id {
            activeBotId = targetBot.id
            if await transport.isConnected {
                await ensureSubscribed(threadId: targetBot.threadId)
            }
        }

        speechGeneration &+= 1
        let myGen = speechGeneration
        speakingTask?.cancel()

        phase = .speaking(replyId: "urgent-alert:\(alertId)")
        activeError = nil
        statusBanner = nil
        publishState()

        let botVoiceId = bots.first(where: { $0.id == botId })?.voiceId
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        let playbackTask = Task<Bool, Never> { [weak self] in
            guard let self else { return false }
            return await self.runUrgentAlertSpeakingPipeline(
                spoken: spoken,
                voiceId: botVoiceId,
                generation: myGen,
                isAutomatic: isAutomatic,
                shouldProceedBeforePlayback: shouldProceedBeforePlayback
            )
        }
        speakingTask = Task {
            await withTaskCancellationHandler {
                _ = await playbackTask.value
            } onCancel: {
                playbackTask.cancel()
            }
        }

        return await withTaskCancellationHandler {
            await playbackTask.value
        } onCancel: {
            playbackTask.cancel()
        }
    }

    /// Cancels active urgent-alert playback (if any), restores the prior phase, and deactivates audio.
    public func stopUrgentAlertPlayback(alertId: String? = nil) async {
        guard case .speaking(let replyId) = phase,
              replyId.hasPrefix("urgent-alert:") else {
            return
        }
        if let alertId, replyId != "urgent-alert:\(alertId)" {
            return
        }
        await cancelSpeakingPlayback()
        await restorePhaseAfterUrgentAlert()
    }

    private func runUrgentAlertSpeakingPipeline(
        spoken: String,
        voiceId: String,
        generation: UInt64,
        isAutomatic: Bool,
        shouldProceedBeforePlayback: (@Sendable () async -> Bool)?
    ) async -> Bool {
        // 1. Synthesize TTS stream first so route recheck happens immediately before audio output.
        var synthesizedStream: AsyncThrowingStream<Data, Error>?
        if !voiceId.isEmpty {
            do {
                synthesizedStream = try await ttsClient.synthesizeStream(text: spoken, voiceId: voiceId)
            } catch is CancellationError {
                await cleanupCancelledUrgentAlertIfStillOwner(generation: generation)
                return false
            } catch {
                synthesizedStream = nil
            }
        }

        guard !Task.isCancelled, speechGeneration == generation else {
            await cleanupCancelledUrgentAlertIfStillOwner(generation: generation)
            return false
        }

        // 2. Recheck audio route immediately before pre-speech beep (Finding 6).
        if isAutomatic, let shouldProceedBeforePlayback {
            let stillAllowed = await shouldProceedBeforePlayback()
            guard !Task.isCancelled, speechGeneration == generation else {
                await cleanupCancelledUrgentAlertIfStillOwner(generation: generation)
                return false
            }
            if !stillAllowed {
                await ttsClient.cancelAll()
                speakingTask = nil
                await restorePhaseAfterUrgentAlert()
                return false
            }
        }

        // 3. Pre-speech beep strictly before TTS.
        await audioCues.playEarcon(.preSpeechBeep)
        guard !Task.isCancelled, speechGeneration == generation else {
            await cleanupCancelledUrgentAlertIfStillOwner(generation: generation)
            return false
        }

        do {
            try await clock.sleep(for: config.preSpeechBeepLeadTime)
        } catch {
            await cleanupCancelledUrgentAlertIfStillOwner(generation: generation)
            return false
        }
        guard !Task.isCancelled, speechGeneration == generation else {
            await cleanupCancelledUrgentAlertIfStillOwner(generation: generation)
            return false
        }

        // 3b. Recheck audio route AGAIN after beep/activation right before playing private PCM!
        if isAutomatic, let shouldProceedBeforePlayback {
            let stillAllowed = await shouldProceedBeforePlayback()
            guard !Task.isCancelled, speechGeneration == generation else {
                await cleanupCancelledUrgentAlertIfStillOwner(generation: generation)
                return false
            }
            if !stillAllowed {
                await ttsClient.cancelAll()
                speakingTask = nil
                await restorePhaseAfterUrgentAlert()
                return false
            }
        }

        // 4. Play synthesized PCM stream, falling back to on-device narrator on TTS failure.
        var played = false
        if let stream = synthesizedStream {
            do {
                try await audioIO.playPCM24kStream(stream)
                played = true
            } catch is CancellationError {
                await cleanupCancelledUrgentAlertIfStillOwner(generation: generation)
                return false
            } catch {
                played = false
            }
        }

        if !played {
            guard !Task.isCancelled, speechGeneration == generation else {
                await cleanupCancelledUrgentAlertIfStillOwner(generation: generation)
                return false
            }
            if isAutomatic, let shouldProceedBeforePlayback, !(await shouldProceedBeforePlayback()) {
                speakingTask = nil
                await restorePhaseAfterUrgentAlert()
                return false
            }
            guard !Task.isCancelled, speechGeneration == generation else {
                await cleanupCancelledUrgentAlertIfStillOwner(generation: generation)
                return false
            }
            await audioCues.speakNarrator(spoken)
            played = !Task.isCancelled && speechGeneration == generation
        }

        guard !Task.isCancelled, speechGeneration == generation else {
            await cleanupCancelledUrgentAlertIfStillOwner(generation: generation)
            return false
        }

        speakingTask = nil
        await restorePhaseAfterUrgentAlert()
        return played
    }

    private func cleanupCancelledUrgentAlertIfStillOwner(generation: UInt64) async {
        await ttsClient.cancelAll()
        guard speechGeneration == generation else { return }
        speakingTask = nil
        await restorePhaseAfterUrgentAlert()
    }

    private func resolveUrgentAlertReturnTarget() -> UrgentAlertReturnTarget {
        switch phase {
        case .idle:
            return .idle
        case .listening, .holding, .grace, .paused:
            return .paused
        case .working, .queued, .waitingForApproval:
            return .activeRun
        case .offline(let reason, _):
            return .offline(reason)
        case .speaking(let replyId):
            if replyId.hasPrefix("urgent-alert:"), let existing = urgentAlertReturnTarget {
                return existing
            }
            return .idle
        }
    }

    private func restorePhaseAfterUrgentAlert() async {
        let target = urgentAlertReturnTarget ?? .idle
        urgentAlertReturnTarget = nil
        let bot = activeBotProfile()
        let hasDraft = bot.map { !(botStates[$0.id]?.draft.isEmpty ?? true) } ?? false

        switch target {
        case .idle:
            phase = .idle
            await audioIO.deactivateSession()
            publishState()
        case .paused:
            phase = .paused(hasDraft: hasDraft, undoDiscardDeadline: nil)
            await audioIO.deactivateSession()
            publishState()
        case .offline(let reason):
            phase = .offline(reason: reason, hasDraft: hasDraft)
            await audioIO.deactivateSession()
            publishState()
        case .activeRun:
            if let bot, let primaryRun = botStates[bot.id]?.primaryActiveRun {
                restorePhaseForActiveRun(primaryRun, bot: bot)
            } else {
                phase = .idle
                publishState()
            }
            await audioIO.deactivateSession()
        }
    }
}
