import Foundation
import Network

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

public enum AudioEarcon: String, Sendable, Equatable, CaseIterable {
    case routeChanged
    case otherChatReply
    case ready
    case micOff
    case sent
    case stopCountdown, sessionStopped
    case replyWaiting
    case preSpeechBeep
    case error
}

public protocol AudioCueSink: Sendable {
    func playEarcon(_ earcon: AudioEarcon) async
    func playSoftTick() async
    func speakNarrator(_ text: String) async
    func speakNarrator(_ text: String, onStart: @escaping @Sendable () async -> Void) async
    func stopNarrator() async
}

public extension AudioCueSink {
    func speakNarrator(_ text: String, onStart: @escaping @Sendable () async -> Void) async {
        await onStart()
        await speakNarrator(text)
    }
}

public protocol VoiceAudioIO: Sendable {
    func pendingInterruptionAudio() async -> [Data]
    var needsEchoProtection: Bool { get }
    func startCapture(onPCM16k: @escaping @Sendable (Data) -> Void) async throws
    func startCapture(
        onPCM16k: @escaping @Sendable (Data) -> Void,
        onLocalSpeechOnset: (@Sendable () -> Void)?
    ) async throws
    func stopCapture() async
    func playPCM24kStream(_ stream: AsyncThrowingStream<Data, Error>) async throws
    func playPCM24kStream(_ stream: AsyncThrowingStream<Data, Error>, onStart: @escaping @Sendable () async -> Void) async throws
    func renderedSpeechSeconds() -> Double?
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
    func playPCM24kStream(_ stream: AsyncThrowingStream<Data, Error>, onStart: @escaping @Sendable () async -> Void) async throws {
        await onStart()
        try await playPCM24kStream(stream)
    }
    func pendingInterruptionAudio() async -> [Data] { [] }
    var needsEchoProtection: Bool { true }
    func renderedSpeechSeconds() -> Double? { nil }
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
        guard let t3BaseURL else {
            guard let skirosBaseURL else { return .offline }
            return await probeURL(Self.probeEndpoint(baseURL: skirosBaseURL, path: "/healthz"), acceptAuthGatedStatus: false) ? .online : .offline
        }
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

protocol BotHistorySource: Sendable {
    func history(botId: String) async throws -> [VoiceTurn]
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
    public let canonicalMessageId: String?
    // Only the automatic queue marks its own copies. A result or explicit
    // replay remains essential even when its text starts with a triangle.
    fileprivate enum QueueKind { case reply, acceptedUpdate, disposable, question }
    fileprivate var queueKind = QueueKind.reply

    private static func markerBody(_ text: String) -> Substring? {
        guard let first = text.first, first == "▶" || first == "▶︎" || first == "▶️" else { return nil }
        let tail = text.dropFirst()
        guard tail.first?.isWhitespace == true else { return nil }
        return tail.drop(while: { $0.isWhitespace })
    }

    fileprivate var markedProgress: Bool {
        role == .assistant && Self.markerBody(fullText)?.isEmpty == false
    }

    fileprivate var playbackText: String {
        let text = spokenText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard markedProgress else { return text }
        // Speech filtering can remove the entire body (a link or screen-only text).
        if text == "▶" || text == "▶︎" || text == "▶️" { return "" }
        return Self.markerBody(text).map(String.init) ?? text
    }

    fileprivate var hasSpeech: Bool { !playbackText.isEmpty }

    public init(
        id: String = UUID().uuidString.lowercased(),
        role: Role,
        botId: String,
        fullText: String,
        spokenText: String,
        createdAt: Date,
        runId: String? = nil,
        userMessageId: String? = nil,
        canonicalMessageId: String? = nil
    ) {
        self.canonicalMessageId = canonicalMessageId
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
extension Array where Element == VoiceTurn {
    func replyID(previous: Bool) -> String? {
        reversed().lazy.filter { $0.role == .assistant && $0.hasSpeech }
            .dropFirst(previous ? 1 : 0).first?.id
    }
}

public enum PhotoDeliveryStatus: Sendable, Equatable {
    case pending, sending, sent, failed
}

public enum VoiceHistoryState: Sendable, Equatable {
    case loading, loaded, failed
}

public struct VoiceUIState: Sendable, Equatable {
    public let activeBot: BotProfile?
    public let bots: [BotPillState]
    public let phase: VoicePhase
    public let orbLabel: String
    /// First PCM buffer scheduled or narrator started, excluding preparation and cues.
    public let playingTurnID: String?
    public let lastSpokenTurnID: String?
    public let photoStatuses: [String: PhotoDeliveryStatus]
    public let pendingPhotoIDs: [String]
    public let photoProgress: [String: Double]
    public let uploadingPhoto: Bool
    public let recoveryDrafts: [String]
    public let retryableVoiceIDs: Set<String>
    public let pendingVoiceIDs: Set<String>
    public let failedVoiceMessages: [String: String]
    public let acceptedVoiceIDs: Set<String>
    public let sendingVoice: Bool
    public let sendingMessageID: String?
    public let lastAcceptedMessageID: String?
    public let question: BotQuestion?
    public let historyState: VoiceHistoryState
    public let currentSessionTurns: [VoiceTurn]
    public let replayID: String?
    public let previousID: String?
    public let nextID: String?
    public let latestID: String?
    public let liveDraftText: String
    public let liveDraftPreview: String
    public let canTurnMicOn: Bool
    public let hasUnconfirmedSpeech: Bool
    public let isCapturing: Bool
    public let isPlayMode: Bool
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
        recoveryDrafts: [String] = [],
        retryableVoiceIDs: Set<String> = [],
        pendingVoiceIDs: Set<String> = [],
        failedVoiceMessages: [String: String] = [:],
        acceptedVoiceIDs: Set<String> = [],
        sendingVoice: Bool = false,
        sendingMessageID: String? = nil,
        lastAcceptedMessageID: String? = nil,
        liveDraftText: String,
        statusBanner: String?,
        isBusy: Bool,
        canUndoDiscard: Bool,
        activeError: String?,
        openInT3ThreadId: String? = nil,
        liveDraftPreview: String? = nil,
        lastSpokenTurnID: String? = nil,
        canTurnMicOn: Bool = false,
        hasUnconfirmedSpeech: Bool = false,
        isCapturing: Bool = false,
        isPlayMode: Bool = false,
        replayCursorID: String? = nil,
        playingTurnID: String? = nil,
        photoStatuses: [String: PhotoDeliveryStatus] = [:],
        pendingPhotoIDs: [String] = [],
        photoProgress: [String: Double] = [:],
        uploadingPhoto: Bool = false,
        historyState: VoiceHistoryState = .loaded,
        question: BotQuestion? = nil
    ) {
        let playable = currentSessionTurns.filter { $0.role == .assistant && $0.hasSpeech }.map(\.id)
        let cursor = replayCursorID.flatMap { playable.firstIndex(of: $0) } ?? (playable.count - 1)
        latestID = playable.last
        replayID = playable.isEmpty ? nil : playable[cursor]
        previousID = cursor > 0 ? playable[cursor - 1] : nil
        nextID = cursor + 1 < playable.count ? playable[cursor + 1] : nil
        self.isPlayMode = isPlayMode
        self.activeBot = activeBot
        self.bots = bots
        self.phase = phase
        self.orbLabel = orbLabel
        self.playingTurnID = playingTurnID
        self.photoStatuses = photoStatuses
        self.pendingPhotoIDs = pendingPhotoIDs
        self.photoProgress = photoProgress
        self.uploadingPhoto = uploadingPhoto
        self.historyState = historyState
        self.question = question
        self.lastSpokenTurnID = lastSpokenTurnID
        self.recoveryDrafts = recoveryDrafts
        self.retryableVoiceIDs = retryableVoiceIDs
        self.pendingVoiceIDs = pendingVoiceIDs
        self.failedVoiceMessages = failedVoiceMessages
        self.acceptedVoiceIDs = acceptedVoiceIDs
        self.sendingVoice = sendingVoice
        self.sendingMessageID = sendingMessageID
        self.lastAcceptedMessageID = lastAcceptedMessageID
        self.currentSessionTurns = currentSessionTurns
        self.liveDraftText = liveDraftText
        self.liveDraftPreview = liveDraftPreview ?? liveDraftText
        self.canTurnMicOn = canTurnMicOn
        self.hasUnconfirmedSpeech = hasUnconfirmedSpeech
        self.isCapturing = isCapturing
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
            openInT3ThreadId: nil,
            historyState: selected == nil ? .loaded : .loading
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
    public var slowWaitRepeatInterval: TimeInterval
    public var emptyDraftIdleCutoff: TimeInterval
    public var inProgressDraftIdleCutoff: TimeInterval
    public var patientHoldingDelay: TimeInterval
    public var sendGraceDuration: TimeInterval
    public var undoDiscardWindow: TimeInterval
    public var finalCommitTimeout: TimeInterval
    public var maxScribeReconnectAttempts: Int
    public var t3ReconnectBackoffSeconds: [TimeInterval]
    public var hostDisplayName: String

    public init(
        preSpeechBeepLeadTime: TimeInterval = 0.12,
        slowWaitFirstTick: TimeInterval = 5.0,
        slowWaitRepeatInterval: TimeInterval = 5.0,
        emptyDraftIdleCutoff: TimeInterval = 20 * 60,
        inProgressDraftIdleCutoff: TimeInterval = 20 * 60,
        patientHoldingDelay: TimeInterval = 8.0,
        sendGraceDuration: TimeInterval = 0.6,
        undoDiscardWindow: TimeInterval = 5.0,
        finalCommitTimeout: TimeInterval = 0.5,
        maxScribeReconnectAttempts: Int = 2,
        t3ReconnectBackoffSeconds: [TimeInterval] = [1.0, 2.0, 4.0],
        hostDisplayName: String = "Host"
    ) {
        self.preSpeechBeepLeadTime = preSpeechBeepLeadTime
        self.slowWaitFirstTick = slowWaitFirstTick
        self.slowWaitRepeatInterval = slowWaitRepeatInterval
        self.emptyDraftIdleCutoff = emptyDraftIdleCutoff
        self.inProgressDraftIdleCutoff = inProgressDraftIdleCutoff
        self.patientHoldingDelay = patientHoldingDelay
        self.sendGraceDuration = sendGraceDuration
        self.undoDiscardWindow = undoDiscardWindow
        self.finalCommitTimeout = finalCommitTimeout
        self.maxScribeReconnectAttempts = max(0, maxScribeReconnectAttempts)
        self.t3ReconnectBackoffSeconds = t3ReconnectBackoffSeconds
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
        let displayDate = Date()
        let commandId: String
        let messageId: String
        let text: String
        let wrappedText: String
        let expectedRevision: UInt64
        let committedSegmentCount: Int
        var inFlight: Bool
    }

    private struct PerBotState {
        var pendingQuestion: BotQuestion?
        var presentedQuestion: BotQuestion?
        var answeredRequestID: String?
        var draftRequestID: String?
        var undoRequestID: String?
        var recoveryDrafts: [String] = []
        var outbox: [VoiceOutboxItem] = []
        var outboxDirty = false
        var sendingVoiceID: String?
        var photos: [PhotoOutbox.Item] = []
        var sendingPhoto: String?
        var uploadAttempt: UUID?
        var uploadedFraction = 0.0
        var photoProgress: [String: Double] {
            var values = Dictionary(uniqueKeysWithValues: sentPhotos.map { ($0, 1.0) })
            for photo in photos where !sentPhotos.contains(photo.messageID) {
                values[photo.messageID] = photo.messageID == sendingPhoto ? uploadedFraction : 0
            }
            return values
        }
        var sentPhotos = Set<String>()
        var photoStatuses: [String: PhotoDeliveryStatus] {
            var result = [String: PhotoDeliveryStatus]()
            for id in sentPhotos { result[id] = .sent }
            for item in photos where !sentPhotos.contains(item.messageID) {
                result[item.messageID] = item.failed ? .failed : (sendingPhoto == item.messageID ? .sending : .pending)
            }
            return result
        }
        var draft = DraftBuffer()
        var caption = DraftCaptionPreview()
        var mixedSpeech = false
        var settledRunIDs = Set<String>()
        var unheard: String?
        var obsoleteIDs = Set<String>()
        var visibleDraft: DraftBuffer {
            guard let pending = pendingDispatch, pending.inFlight else { return draft }
            var next = draft
            next.clearDispatched(expectedRevision: pending.expectedRevision,
                committedSegmentCount: pending.committedSegmentCount, sentText: pending.text)
            return next
        }
        // Project the reserved prefix only while visibleDraft excludes it. Keep
        // unconfirmed messages out of saved history and reuse the ACK's row ID.
        func visibleTurns(botId: String) -> [VoiceTurn] {
            var visible = turns
            if let pending = pendingDispatch, pending.inFlight, !turns.contains(where: { $0.id == pending.messageId }) {
                visible.append(VoiceTurn(id: pending.messageId, role: .user, botId: botId,
                                         fullText: pending.text, spokenText: pending.text,
                                         createdAt: pending.displayDate, userMessageId: pending.messageId))
            }
            for item in outbox where !visible.contains(where: { $0.id == item.messageId }) {
                visible.append(VoiceTurn(id: item.messageId, role: .user, botId: botId,
                                         fullText: item.text, spokenText: item.text,
                                         createdAt: item.createdAt, userMessageId: item.messageId))
            }
            for photo in photos where !turns.contains(where: { $0.id == photo.messageID }) {
                visible.append(photo.turn())
            }
            return visible
        }
        var turns: [VoiceTurn] = []
        mutating func attachReceipt(_ canonical: String, to localID: String) {
            // The history row may beat both the working event and the receipt.
            // Keep its server text and position, but retain the pending row's ID.
            if turns.contains(where: { $0.canonicalMessageId == canonical && $0.id != localID }) {
                turns.removeAll { $0.id == localID }
            }
            guard let index = turns.firstIndex(where: { $0.canonicalMessageId == canonical || $0.id == localID }) else { return }
            let row = turns[index]
            if historyIDs.remove(row.id) != nil { historyIDs.insert(localID) }
            turns[index] = VoiceTurn(id: localID, role: .user, botId: row.botId, fullText: row.fullText,
                spokenText: row.spokenText, createdAt: row.createdAt, runId: row.runId,
                userMessageId: localID, canonicalMessageId: canonical)
        }

        var historyIDs = Set<String>()
        var silentIDs = Set<String>()
        var handledIDs = Set<String>()
        var bufferedIDs = Set<String>()
        var terminalIDs: [String: String] = [:]
        var unresolvedRuns = Set<String>()

        // The run stream owns speech through its last final. A later row may
        // reuse the run ID, so the boundary is a message, not the whole run.
        mutating func drainHistory() -> [VoiceTurn] {
            var ready: [VoiceTurn] = []
            guard pendingDispatch?.inFlight != true, sendingVoiceID == nil, sendingPhoto == nil,
                  !activeRuns.values.contains(where: { $0.runId == $0.userMessageId }) else { return [] }
            for (index, turn) in turns.enumerated() {
                guard let id = turn.canonicalMessageId, bufferedIDs.contains(id) else { continue }
                if let run = turn.runId {
                    if activeRuns[run] != nil { continue }
                    if unresolvedRuns.contains(run) { bufferedIDs.remove(id); continue }
                    if let terminal = terminalIDs[run] {
                        guard let end = turns.firstIndex(where: { $0.canonicalMessageId == terminal && historyIDs.contains($0.id) }),
                              index > end else {
                            bufferedIDs.remove(id)
                            continue
                        }
                    }
                } else if !activeRuns.isEmpty {
                    // A row without ownership metadata may be part of a combined
                    // answer. Leave speech to the run stream in that case.
                    bufferedIDs.remove(id)
                    continue
                }
                bufferedIDs.remove(id)
                if handledIDs.insert(id).inserted {
                    if turn.hasSpeech, !turn.markedProgress { spokenHistoryIDs.insert(id) }
                    ready.append(turn)
                }
            }
            return ready
        }
        var pendingRepliesToSpeak: [VoiceTurn] = []
        var stoppedReplies: [VoiceTurn] = []
        var activeRuns: [String: BotRunState] = [:]
        var activeRunOrder: [String] = []
        var acceptedUserMessageIds: Set<String> = []
        var settledUserMessageIds: Set<String> = []
        var hasUnreadReply = false
        var signaledReply = false
        var phoneMessages = Set<String>()
        var undoDiscardedDraft: String?
        var undoDiscardDeadline: Date?
        var pendingDispatch: PendingDispatch?
        var dispatchingMessageID: String?
        var isCommittingOrDispatching: Bool { dispatchingMessageID != nil }
        func isOtherDispatch(_ owner: String?) -> Bool {
            if let dispatchingMessageID { return dispatchingMessageID != owner }
            return false
        }
        var lastSpokenTurnID: String?
        var replayCursorID: String?
        var spokenHistoryIDs = Set<String>()
        var lastBotSentence: String?

        var isBusy: Bool {
            !activeRuns.isEmpty
        }

        /// Priority order for displaying an active run: approval > working > queued.
        var primaryActiveRun: BotRunState? {
            for key in activeRunOrder where !obsoleteIDs.contains(key) {
                if case .waitingForApproval = activeRuns[key] {
                    return activeRuns[key]
                }
            }
            for key in activeRunOrder where !obsoleteIDs.contains(key) {
                if case .working = activeRuns[key] {
                    return activeRuns[key]
                }
            }
            for key in activeRunOrder where !obsoleteIDs.contains(key) {
                if let run = activeRuns[key] {
                    return run
                }
            }
            return nil
        }

        mutating func upsertRun(_ run: BotRunState) {
            // If a placeholder entry was stored under `userMessageId`, upgrade it to the real `runId`.
            if let msgId = run.userMessageId, msgId != run.runId, activeRuns[msgId] != nil {
                activeRuns.removeValue(forKey: msgId)
                if activeRunOrder.contains(run.runId) {
                    activeRunOrder.removeAll { $0 == msgId }
                } else if let idx = activeRunOrder.firstIndex(of: msgId) {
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
            at timestamp: Date,
            supersedesRuns: Bool = true,
            queue: inout [VoiceTurn]
        ) {
            guard let userMessageId, !userMessageId.isEmpty else { return }
            acceptedUserMessageIds.insert(userMessageId)
            if let photo = photos.first(where: { $0.messageID == userMessageId }) {
                sentPhotos.insert(userMessageId)
                if !turns.contains(where: { $0.id == userMessageId }) {
                    turns.append(photo.turn())
                }
                return
            }
            let text: String
            if let index = outbox.firstIndex(where: { $0.messageId == userMessageId }) {
                text = outbox.remove(at: index).text
                outboxDirty = true
                if sendingVoiceID == userMessageId { sendingVoiceID = nil }
            } else if let pending = pendingDispatch, pending.messageId == userMessageId {
                text = pending.text
                pendingDispatch = nil
                unheard = nil
                mixedSpeech = false
                draft.clearDispatched(expectedRevision: pending.expectedRevision,
                                      committedSegmentCount: pending.committedSegmentCount, sentText: text)
            } else { return }
            if !turns.contains(where: { $0.id == userMessageId }) {
                turns.append(
                    VoiceTurn(
                        id: userMessageId,
                        role: .user,
                        botId: botId,
                        fullText: text,
                        spokenText: text,
                        createdAt: timestamp,
                        runId: nil,
                        userMessageId: userMessageId
                    )
                )
            }
            // A runless receipt may have steered a run we already follow.
            // Keep its stream and any final that arrived just before the receipt.
            guard supersedesRuns else { return }
            // A transport event naming the message proves acceptance even if its ACK was lost.
            // Supersede older answers and reject subsequent stale callbacks.
            // An update already admitted to speech survives a change of owner.
            for run in activeRuns.values where run.userMessageId != userMessageId {
                obsoleteIDs.insert(run.runId)
                if let id = run.userMessageId { obsoleteIDs.insert(id) }
            }
            let held = Set(pendingRepliesToSpeak.map(\.id))
            queue.removeAll { turn in
                turn.queueKind != .acceptedUpdate && turn.botId == botId && turn.userMessageId != userMessageId &&
                    (turn.userMessageId != nil || held.contains(turn.id))
            }
            pendingRepliesToSpeak.removeAll { $0.userMessageId != userMessageId }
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
    private let playbackClassifier: (any PlaybackIntentClassifier)?

    private let config: VoiceTimingConfig
    private var bots: [BotProfile]
    private var actionButtonDefaultBotId: String?
    private var foreground = true
    private var historyGeneration = 0
    private var historyWorking = false
    private let historyWaitKey = "history:working"
    private var awaitingBaseline = false
    private var awaitingOwners = Set<String>()
    private var canPlay: Bool { isPlayMode && foreground }
    private var historyTask: Task<Void, Never>?
    private var activeBotId: String? {
        didSet {
            if oldValue != activeBotId {
                pendingUpdates.removeAll()
                if let oldValue { botStates[oldValue]?.bufferedIDs.removeAll() }
                if let activeBotId {
                    botStates[activeBotId]?.hasUnreadReply = false
                    botStates[activeBotId]?.signaledReply = false
                }
                refreshHistory()
            }
        }
    }

    private var historyState: VoiceHistoryState = .loaded
    private var historyStarted = ContinuousClock.now
    private var historyDelay: Task<Void, Never>?
    private var historyRequest: Task<Void, Never>?
    private var historyDeadline: Task<Void, Never>?

    private func cancelHistoryRecovery() {
        historyDelay?.cancel()
        historyDelay = nil
        historyRequest?.cancel()
        historyRequest = nil
        historyDeadline?.cancel()
        historyDeadline = nil
    }

    // With the screen locked only the active microphone session needs
    // questions. Play and Stopped must release the stream immediately.
    private var needsQuestionStream: Bool {
        !isPlayMode && !micOffReplay && phase.isSessionActive && !isPausedPhase &&
            !isOfflinePhase && !audioSuspendedByDisconnect && urgentAlertReturnTarget == nil
    }

    private func cancelHistory() {
        cancelQuestionTimer()
        clearHistoryWork()
        historyTask?.cancel()
        historyTask = nil
        cancelHistoryRecovery()
        historyGeneration += 1
        awaitingBaseline = false
        awaitingOwners.removeAll()
    }

    public func retryHistory(botID: String? = nil) {
        guard foreground, historyState == .failed, let bot = activeBotProfile(),
              botID == nil || botID == bot.id else { return }
        VoiceDiagnostics.record("history.retry", "\(bot.id) manual")
        refreshHistory()
        publishState()
    }

    private func refreshHistory() {
        cancelHistory()
        guard foreground || needsQuestionStream, hasStartedT3Observer, let source = transport as? any BotHistorySource,
              let bot = activeBotProfile() else { return }
        let generation = historyGeneration
        if botStates[bot.id] == nil { botStates[bot.id] = PerBotState() }
        historyState = .loading
        historyStarted = .now
        VoiceDiagnostics.record("history.start", "\(bot.id) \(generation)")
        guard let live = source as? any BotLiveHistorySource else {
            startHistoryRequest(for: bot, generation: generation)
            return
        }
        awaitingBaseline = true
        if let state = botStates[bot.id] {
            awaitingOwners.formUnion(state.activeRuns.values.compactMap(\.userMessageId))
            awaitingOwners.formUnion(state.outbox.map(\.messageId))
            if let id = state.pendingDispatch?.messageId { awaitingOwners.insert(id) }
        }
        // A live connection can emit only heartbeats, or retry forever. Give
        // normal snapshots a head start, then race one independent bounded GET.
        historyDelay = Task { [weak self, clock] in
            do { try await clock.sleep(for: 8) } catch { return }
            await self?.startHistoryRequest(for: bot, generation: generation)
        }
        historyTask = Task { [weak self] in
            await live.observeHistory(botId: bot.id, onFailure: { [weak self] in
                await self?.historyDisconnected(bot, generation: generation)
            }) { [weak self] snapshot in
                await self?.applyHistory(snapshot, for: bot, generation: generation)
            }
            await self?.historyDisconnected(bot, generation: generation)
        }
    }

    private func clearHistoryWork() {
        historyWorking = false
        if slowWaitRunKey == historyWaitKey { cancelSlowWaitTimer() }
    }

    private func historyDisconnected(_ bot: BotProfile, generation: Int) {
        guard generation == historyGeneration else { return }
        clearHistoryWork()
        startHistoryRequest(for: bot, generation: generation)
    }

    private func startHistoryRequest(for bot: BotProfile, generation: Int) {
        guard !Task.isCancelled, generation == historyGeneration, historyState == .loading,
              historyRequest == nil, let source = transport as? any BotHistorySource else { return }
        historyDelay?.cancel()
        historyDelay = nil
        VoiceDiagnostics.record("history.retry", "\(bot.id) \(generation) REST")
        historyDeadline = Task { [weak self, clock] in
            do { try await clock.sleep(for: 14) } catch { return }
            await self?.historyFailed(bot.id, generation: generation, reason: "timeout")
        }
        historyRequest = Task { [weak self] in
            do {
                let turns = try await source.history(botId: bot.id)
                await self?.applyHistory(.init(turns: turns, newAssistantIds: [], isBaseline: true),
                                         for: bot, generation: generation, fromREST: true)
            } catch {
                await self?.historyFailed(bot.id, generation: generation, reason: String((error as NSError).code))
            }
        }
    }

    private func historyFailed(_ id: String, generation: Int, reason: String) {
        guard !Task.isCancelled, generation == historyGeneration, historyState == .loading else { return }
        cancelHistoryRecovery()
        historyState = .failed
        VoiceDiagnostics.record("history.failure", "\(id) \(generation) REST \(reason) \(historyStarted.duration(to: .now))")
        publishState()
    }

    private func applyHistory(_ snapshot: BotHistorySnapshot, for bot: BotProfile, generation: Int, fromREST: Bool = false) {
        guard !Task.isCancelled, foreground || needsQuestionStream, generation == historyGeneration,
              activeBotId == bot.id, activeBotProfile()?.threadId == bot.threadId,
              var state = botStates[bot.id] else { return }
        let acceptsSpeech = isPlayMode || activeScribe != nil || (isCurrentlySpeaking && !micOffReplay && urgentAlertReturnTarget == nil)
        guard !fromREST || historyState == .loading else { return }
        if !fromREST {
            historyWorking = snapshot.working == true
            let question = snapshot.question.flatMap { $0.requestId == state.answeredRequestID ? nil : $0 }
            if question?.requestId != state.presentedQuestion?.requestId {
                state.presentedQuestion = nil
            }
            state.pendingQuestion = question
            if state.draftRequestID != nil, question?.requestId == state.draftRequestID {
                state.presentedQuestion = question
            }
        }
        let baseline = awaitingBaseline || snapshot.isBaseline
        if historyState != .loaded {
            let channel = fromREST ? "REST" : "live"
            VoiceDiagnostics.record("history.baseline", "\(bot.id) \(generation) \(channel) count=\(snapshot.turns.count) \(historyStarted.duration(to: .now))")
            historyState = .loaded
            if fromREST { historyRequest = nil }
            cancelHistoryRecovery()
        }
        // The first live frame is silent even if REST got here first.
        if !fromREST { awaitingBaseline = false }
        if !foreground {
            botStates[bot.id] = state
            publishState()
            return
        }
        awaitingOwners.removeAll()
        let recent = snapshot.turns.filter { $0.botId == bot.id }.suffix(20)
        var local = state.turns.filter { !state.historyIDs.contains($0.id) }
        var merged: [VoiceTurn] = []
        let pending = state.pendingDispatch.flatMap { $0.inFlight ? $0 : nil }
        let pendingRow = recent.last { row in
            row.role == .user && pending?.text == row.fullText &&
                !state.historyIDs.contains(row.id) && !state.turns.contains(where: { $0.canonicalMessageId == row.canonicalMessageId })
        }
        for row in recent {
            let id = row.canonicalMessageId
            if let id, row.role == .assistant {
                if baseline || !acceptsSpeech {
                    state.silentIDs.insert(id)
                    state.bufferedIDs.remove(id)
                } else if snapshot.newAssistantIds.contains(id), !state.silentIDs.contains(id), !state.handledIDs.contains(id) {
                    if row.markedProgress && !canQueueProgress(state) {
                        // Suppress a later commentary callback, never a confirmed result.
                        state.handledIDs.insert(id)
                        state.bufferedIDs.remove(id)
                    } else {
                        state.bufferedIDs.insert(id)
                    }
                }
            }
            let match = local.lastIndex { item in
                guard item.role == row.role else { return false }
                if let canonical = item.canonicalMessageId {
                    return canonical == id
                }
                return item.fullText == row.fullText && abs(item.createdAt.timeIntervalSince(row.createdAt)) < 60
            }
            let old = match.map { local.remove(at: $0) } ?? state.turns.first { $0.canonicalMessageId == id && id != nil }
            let pendingID = row.id == pendingRow?.id ? pending?.messageId : nil
            let stableID = old?.id ?? pendingID ?? row.id
            merged.append(VoiceTurn(id: stableID, role: row.role, botId: bot.id, fullText: row.fullText,
                spokenText: row.spokenText, createdAt: row.createdAt, runId: row.runId,
                userMessageId: old?.userMessageId ?? pendingID ?? row.userMessageId, canonicalMessageId: id))
        }
        state.historyIDs = Set(merged.map(\.id))
        state.turns = Array((merged + local).suffix(20))
        state.bufferedIDs.formIntersection(merged.compactMap(\.canonicalMessageId))
        if acceptsSpeech { queueHistory(state: &state) }
        botStates[bot.id] = state
        publishState()
        if acceptsSpeech { playPendingIfReady(for: bot) }
    }

    private var botStates: [String: PerBotState] = [:]
    private let draftStore: VoiceDraftStore?
    private var savedRequestIDs: [String: String] = [:]
    private var savedDrafts: [String: String] = [:]
    private var draftStorageError = false

    private func saveChangedDrafts() {
        guard let draftStore else { return }
        var failed = false
        for bot in bots {
            guard let state = botStates[bot.id] else { continue }
            guard savedDrafts[bot.id] != nil else { failed = true; continue }
            let text = state.draft.fullText
            do {
                if state.outboxDirty {
                    try draftStore.saveOutbox(state.outbox, for: bot)
                    botStates[bot.id]?.outboxDirty = false
                }
                guard savedDrafts[bot.id] != text || savedRequestIDs[bot.id] != state.draftRequestID else { continue }
                try draftStore.save(text, for: bot, requestId: state.draftRequestID)
                savedRequestIDs[bot.id] = state.draftRequestID
                savedDrafts[bot.id] = text
            } catch { failed = true }
        }
        draftStorageError = failed
    }

    private var phase: VoicePhase = .idle
    private var statusBanner: String?
    private var activeError: String?
    private var openInT3ThreadId: String?
    private var lastTurnProbability: Double?
    private var afterBargeIn: Bool = false
    private var afterBargeInBotId: String?
    private var bargeInEnabled: Bool
    private var intentTask: Task<Void, Never>?
    private var activeBargeInToken: BargeInMonitoringToken?
    private var audioSuspendedByDisconnect: Bool = false

    // Swap the PCM destination synchronously at Send, before draining the old stream.
    private final class CaptureRoute: @unchecked Sendable {
        private let lock = NSLock()
        private var output: AsyncStream<Data>.Continuation?
        func route(to next: AsyncStream<Data>.Continuation?) {
            lock.withLock {
                output = next
                overflowed = false
            }
        }
        private var overflowed = false

        func send(_ data: Data) -> Bool {
            lock.withLock {
                if case .dropped = output?.yield(data), !overflowed {
                    overflowed = true
                    return false
                }
                return true
            }
        }
    }
    private var route = CaptureRoute()
    private var muteDuringSend: UInt64?
    private var finalizingGeneration: UInt64?
    private var finalizing: Bool { finalizingGeneration == scribeGeneration }
    private var onsetTask: Task<Void, Never>?
    private var preparingReply: VoiceTurn?
    private var deliveryTurn: VoiceTurn?
    private var recentPlayback: (botID: String, excerpt: String, ended: Date)?
    private var echoCandidate: String?
    private var echoEligible = false
    private var followUpStarted = false
    private var playingTurnID: String?
    private var playbackToken: UUID?
    private var playbackStarted = false
    private var replyTiming: SpeechTiming?
    private let onCommand: (@Sendable (VoiceCommand) async -> Void)?
    private var commandRevision: UInt64?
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
    private var deferredForSound = false
    private var pauseEvaluationTask: Task<Void, Never>?
    private var graceTask: Task<Void, Never>?
    private var gatekeeperTask: Task<Void, Never>?
    private var undoDiscardTask: Task<Void, Never>?
    private var speakingTask: Task<Void, Never>?
    private var postSpeechTask: Task<Void, Never>?

    private var linkRequest: (message: String, generation: UInt64)?
    private let openLink: @MainActor @Sendable (URL) -> Void
    private struct ReplayBatch {
        let id = UUID()
        let autoListen: Bool
        let returnToPause: Bool
        var remaining: ArraySlice<String>
    }
    private var replayBatch: ReplayBatch?
    private var micOffReplay = false
    private var isPlayMode = false {
        didSet {
            guard oldValue != isPlayMode else { return }
            if isPlayMode { cancelIdleCutoffTimer() }
            VoiceDiagnostics.record("play.mode", isPlayMode ? "on" : "off")
        }
    }
    // The selected chat plays messages in arrival order. Listening also parks
    // finals per bot so switching away never loses an unheard answer.
    private var pendingUpdates: [VoiceTurn] = []
    private var sessionGeneration: UInt64 = 0 {
        didSet { isPlayMode = false; pendingUpdates.removeAll(); replayBatch = nil }
    }
    private var speechEpoch: UInt64 = 0
    private var scribeGeneration: UInt64 = 0
    private var speechGeneration: UInt64 = 0
    private var subscribedThreads: Set<String> = []
    private var stateContinuations: [UUID: AsyncStream<VoiceUIState>.Continuation] = [:]

    public init(
        bots: [BotProfile],
        initialBotId: String? = nil,
        draftStore: VoiceDraftStore? = nil,
        photoOutbox: PhotoOutbox = .shared,
        photoScope: String? = nil,
        reportPhotoError: @escaping @MainActor @Sendable (String) -> Void = { _ in },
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
        playbackClassifier: (any PlaybackIntentClassifier)? = nil,
        bargeInEnabled: Bool = true,
        openLink: @escaping @MainActor @Sendable (URL) -> Void = { _ in },
        onCommand: (@Sendable (VoiceCommand) async -> Void)? = nil
    ) {
        self.photoScope = photoScope
        self.photoOutbox = photoOutbox
        self.reportPhotoError = reportPhotoError
        self.draftStore = draftStore
        self.openLink = openLink
        self.onCommand = onCommand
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
        self.playbackClassifier = playbackClassifier
        self.bargeInEnabled = bargeInEnabled

        let defaultBot = bots.first(where: { $0.id == actionButtonDefaultBotId })
            ?? bots.first(where: \.pinned)
            ?? bots.first
        self.actionButtonDefaultBotId = defaultBot?.id

        let selected = bots.first(where: { $0.id == initialBotId }) ?? defaultBot
        self.activeBotId = selected?.id

        for bot in bots {
            let state = Self.loadState(bot, from: draftStore)
            if state == nil { draftStorageError = true }
            savedDrafts[bot.id] = state?.draft.fullText
            savedRequestIDs[bot.id] = state?.draftRequestID
            botStates[bot.id] = state ?? PerBotState()
        }
    }

    private static func loadState(_ bot: BotProfile, from store: VoiceDraftStore?) -> PerBotState? {
        var state = PerBotState()
        guard let store else { return state }
        guard let snapshot = try? store.loadSnapshot(bot),
              Set(snapshot.outbox.map(\.messageId)).count == snapshot.outbox.count,
              Set(snapshot.outbox.map(\.commandId)).count == snapshot.outbox.count else { return nil }
        state.recoveryDrafts = snapshot.recoveryDrafts.map(\.text)
        state.outbox = snapshot.outbox
        state.draftRequestID = snapshot.requestId
        if !snapshot.text.isEmpty { state.draft.replace(with: snapshot.text) }
        return state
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
            currentSessionTurns: activeBot.map { activeState.visibleTurns(botId: $0.id) } ?? [],
            recoveryDrafts: activeState.recoveryDrafts,
            retryableVoiceIDs: Set(activeState.outbox.filter {
                $0.failure != nil && $0.retryable == true && $0.routeId == activeBot?.routeId && !voiceAuthPaused
            }.map(\.messageId)),
            pendingVoiceIDs: Set(activeState.outbox.filter { $0.failure == nil }.map(\.messageId)),
            failedVoiceMessages: Dictionary(uniqueKeysWithValues: activeState.outbox.compactMap { item in
                item.failure.map { (item.messageId, $0) }
            }),
            acceptedVoiceIDs: activeState.acceptedUserMessageIds.subtracting(activeState.sentPhotos),
            sendingVoice: botStates.values.contains { $0.sendingVoiceID != nil },
            sendingMessageID: activeState.sendingVoiceID ?? activeState.pendingDispatch.flatMap { $0.inFlight ? $0.messageId : nil }
                ?? activeState.sendingPhoto,
            lastAcceptedMessageID: activeState.turns.last(where: { $0.role == .user })?.userMessageId.flatMap {
                activeState.acceptedUserMessageIds.contains($0) ? $0 : nil
            },
            liveDraftText: activeState.visibleDraft.fullText,
            statusBanner: statusBanner,
            isBusy: activeState.isBusy,
            canUndoDiscard: canUndo,
            activeError: draftStorageError ? "Draft storage unavailable. Keep the app open." : activeError,
            openInT3ThreadId: openInT3ThreadId,
            liveDraftPreview: activeState.visibleDraft.isEmpty ? "" : activeState.caption.display(activeState.visibleDraft),
            lastSpokenTurnID: activeState.lastSpokenTurnID,
            canTurnMicOn: canTurnMicOn,
            hasUnconfirmedSpeech: canSendCandidate,
            isCapturing: activeScribe != nil,
            isPlayMode: isPlayMode,
            replayCursorID: activeState.replayCursorID ?? (playbackStarted ? activeState.lastSpokenTurnID : nil),
            playingTurnID: playingTurnID,
            photoStatuses: activeState.photoStatuses,
            pendingPhotoIDs: activeState.photos.map(\.messageID).filter { !activeState.sentPhotos.contains($0) },
            photoProgress: activeState.photoProgress,
            uploadingPhoto: botStates.values.contains { $0.sendingPhoto != nil },
            historyState: historyState,
            question: activeState.presentedQuestion
        )
    }

    public struct PreservedPendingDispatch: Sendable, Equatable {
        public let commandId: String
        public let messageId: String
        public let text: String
        public let wrappedText: String
        public let expectedRevision: UInt64
        public let committedSegmentCount: Int

        public init(
            commandId: String,
            messageId: String,
            text: String,
            expectedRevision: UInt64,
            committedSegmentCount: Int,
            wrappedText: String? = nil
        ) {
            self.commandId = commandId
            self.messageId = messageId
            self.text = text
            self.wrappedText = wrappedText ?? VoicePromptBuilder.wrapUserMessage(text)
            self.expectedRevision = expectedRevision
            self.committedSegmentCount = committedSegmentCount
        }
    }

    public struct PreservedBotState: Sendable, Equatable {
        public let threadId: String
        public let routeId: String?
        public let draft: DraftBuffer
        public let turns: [VoiceTurn]
        public let lastSpokenTurnID: String?
        public let lastBotSentence: String?
        public let pendingDispatch: PreservedPendingDispatch?
        public let acceptedUserMessageIds: Set<String>
        public let settledUserMessageIds: Set<String>
        public let pendingReplies: [VoiceTurn]
        public let stoppedReplies: [VoiceTurn]
        public let unheard: String?
        public let draftRequestID: String?
        public let mixedSpeech: Bool

        public init(
            threadId: String,
            routeId: String? = nil,
            draft: DraftBuffer,
            turns: [VoiceTurn],
            lastBotSentence: String?,
            lastSpokenTurnID: String? = nil,
            pendingDispatch: PreservedPendingDispatch? = nil,
            acceptedUserMessageIds: Set<String> = [],
            settledUserMessageIds: Set<String> = [],
            pendingReplies: [VoiceTurn] = [],
            stoppedReplies: [VoiceTurn] = [],
            unheard: String? = nil,
            mixedSpeech: Bool = false,
            draftRequestID: String? = nil
        ) {
            self.threadId = threadId
            self.routeId = routeId
            self.draft = draft
            self.turns = turns
            self.lastSpokenTurnID = lastSpokenTurnID
            self.lastBotSentence = lastBotSentence
            self.pendingDispatch = pendingDispatch
            self.acceptedUserMessageIds = acceptedUserMessageIds
            self.settledUserMessageIds = settledUserMessageIds
            self.pendingReplies = pendingReplies
            self.stoppedReplies = stoppedReplies
            self.unheard = unheard
            self.mixedSpeech = mixedSpeech
            self.draftRequestID = draftRequestID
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
                    committedSegmentCount: pending.committedSegmentCount,
                    wrappedText: pending.wrappedText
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
                    routeId: bot.routeId,
                    draft: state.draft,
                    turns: state.turns,
                    lastBotSentence: state.lastBotSentence,
                    lastSpokenTurnID: state.lastSpokenTurnID,
                    pendingDispatch: preservedDispatch,
                    acceptedUserMessageIds: state.acceptedUserMessageIds,
                    settledUserMessageIds: state.settledUserMessageIds,
                    pendingReplies: state.pendingRepliesToSpeak,
                    stoppedReplies: state.stoppedReplies,
                    unheard: state.unheard,
                    mixedSpeech: state.mixedSpeech,
                    draftRequestID: state.draftRequestID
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
            guard let saved = preserved[bot.id], saved.threadId == bot.threadId, saved.routeId == bot.routeId else { continue }
            var state = botStates[bot.id] ?? PerBotState()
            state.unheard = saved.unheard
            state.mixedSpeech = saved.mixedSpeech
            state.pendingRepliesToSpeak = saved.pendingReplies
            state.stoppedReplies = saved.stoppedReplies
            state.settledRunIDs.formUnion(saved.turns.compactMap(\.runId))
            if !saved.draft.isEmpty, draftStore == nil {
                state.draft = saved.draft
                state.draftRequestID = saved.draftRequestID
                state.draft.preserveProvisionalOnDisconnect()
                state.caption.reset()
                restoredAny = true
            }
            if !saved.turns.isEmpty {
                state.turns = saved.turns
                restoredAny = true
            }
            state.lastSpokenTurnID = saved.lastSpokenTurnID
            if let sentence = saved.lastBotSentence {
                state.lastBotSentence = sentence
                restoredAny = true
            }
            if draftStore == nil, let pending = saved.pendingDispatch {
                state.pendingDispatch = PendingDispatch(
                    commandId: pending.commandId,
                    messageId: pending.messageId,
                    text: pending.text,
                    wrappedText: pending.wrappedText,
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

    public func updateBots(_ newBots: [BotProfile]) async {
        func retained(_ old: BotProfile) -> Bool {
            newBots.contains {
                $0.id == old.id && $0.threadId == old.threadId && $0.environmentId == old.environmentId &&
                    $0.routeId == old.routeId
            }
        }
        if let active = activeBotProfile(), !retained(active) {
            await stopSession(preserveDraft: true)
        }
        let previousById = Dictionary(uniqueKeysWithValues: bots.map { ($0.id, $0) })
        let previousThreadIds = Set(bots.map(\.threadId))
        let newThreadIds = Set(newBots.map(\.threadId))
        let removedThreadIds = previousThreadIds.subtracting(newThreadIds)

        self.bots = newBots
        for old in previousById.values where !retained(old) {
            voiceTasks.removeValue(forKey: old.id)?.cancel()
            voiceWake.removeValue(forKey: old.id)?.cancel()
            botStates.removeValue(forKey: old.id)
            savedDrafts[old.id] = nil
            savedRequestIDs[old.id] = nil
            subscribedThreads.remove(old.threadId)
        }
        for bot in newBots where botStates[bot.id] == nil {
            let state = Self.loadState(bot, from: draftStore)
            savedDrafts[bot.id] = state?.draft.fullText
            savedRequestIDs[bot.id] = state?.draftRequestID
            botStates[bot.id] = state ?? PerBotState()
            if bot.id == activeBotId { refreshHistory() }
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

        resumeVoiceOutbox()
        resumePhotos()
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
        refreshHistory()
        let stream = await transport.makeEventStream()
        guard hasStartedT3Observer else { return }
        resumeVoiceOutbox()
        resumePhotos()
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
        stopVoiceOutbox()
        stopPhotos()
        cancelHistory()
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
        stopVoiceOutbox()
        stopPhotos()
        cancelHistory()
        hasStartedT3Observer = false
        t3EventTask?.cancel()
        t3EventTask = nil
        subscribedThreads.removeAll()
        cancelT3ReconnectTask()
        await stopSession(preserveDraft: true)
    }

    // MARK: - Primary User Controls (Canonical State Table)

    /// Bottom ~45% orb tap handler matching the canonical state table.
    public func clearVisibleDraft(botID: String) async {
        guard let bot = activeBotProfile(), bot.id == botID, let state = botStates[botID],
              !state.draft.isEmpty, !state.isCommittingOrDispatching,
              state.pendingDispatch?.inFlight != true else { return }
        if activeScribe != nil {
            await discardCurrentDictation()
        } else {
            guard !isCurrentlySpeaking else { return }
            await discardPausedDraftWithUndo(for: bot)
        }
    }

    public func discardCurrentDictation() async {
        guard let bot = activeBotProfile(), phase.isListeningLike, activeScribe != nil,
              let state = botStates[bot.id], state.pendingDispatch == nil,
              !state.isCommittingOrDispatching else { return }
        speechEpoch &+= 1
        cancelGatekeeper()
        cancelGraceTimer()
        cancelPauseEvaluationTimer()
        cancelPatientHoldingTimer()
        cancelOnset()
        clearAfterBargeIn()
        followUpStarted = false
        botStates[bot.id]?.draft.clear()
        botStates[bot.id]?.mixedSpeech = false
        rotateRecognizer()
        statusBanner = "Dictation discarded. Listening."
        if let run = state.primaryActiveRun {
            restorePhaseForActiveRun(run, bot: bot)
        } else {
            phase = .listening(hasDraft: false)
            scheduleIdleCutoff(for: bot)
            publishState()
        }
        playPendingIfReady(for: bot)
        await audioCues.playEarcon(.ready)
    }

    public func startPlayMode() async {
        guard !isPlayMode, let bot = activeBotProfile(), activeScribe == nil else { return }
        isPlayMode = true
        audioSuspendedByDisconnect = false
        activeError = nil
        statusBanner = nil
        restoreStoppedReplies(for: bot)
        if !isCurrentlySpeaking { restorePlayPhase(bot) }
        publishState()
        playPendingIfReady(for: bot)
        await startObservingTransport()
    }

    private func restoreStoppedReplies(for bot: BotProfile) {
        guard let parked = botStates[bot.id]?.stoppedReplies, !parked.isEmpty else { return }
        botStates[bot.id]?.stoppedReplies.removeAll()
        pendingUpdates.insert(contentsOf: parked, at: 0)
    }

    private func restorePlayPhase(_ bot: BotProfile) {
        phase = .idle
        if foreground, let run = botStates[bot.id]?.primaryActiveRun {
            restorePhaseForActiveRun(run, bot: bot)
        }
    }

    public func setForeground(_ active: Bool) async {
        guard foreground != active else { return }
        foreground = active
        VoiceDiagnostics.record("foreground", active ? "on" : "off")
        if active {
            resumePhotos(reconnected: true)
            resumeVoiceOutbox(reconnected: true)
        }
        if active || !needsQuestionStream { refreshHistory() }
        if active { publishState() }
        guard let bot = activeBotProfile() else { return }
        if active {
            if isPlayMode, !isCurrentlySpeaking { restorePlayPhase(bot); publishState() }
            return
        }
        guard isPlayMode || micOffReplay else { return }
        pendingUpdates.removeAll()
        botStates[bot.id]?.bufferedIDs.removeAll()
        botStates[bot.id]?.pendingRepliesToSpeak.removeAll()
        cancelSlowWaitTimer()
        if isCurrentlySpeaking { phase = .idle }
        publishState()
        await cancelSpeakingPlayback()
        if !foreground, activeScribe == nil { await audioIO.deactivateSession() }
    }

    private var canTurnMicOn: Bool {
        guard isPlayMode, activeScribe == nil, !audioSuspendedByDisconnect else { return false }
        switch phase {
        case .idle, .working, .queued, .waitingForApproval: return true
        default: return false
        }
    }

    public func turnMicOn() async {
        // If playback started during the tap, never reinterpret it as an interrupt.
        guard canTurnMicOn, let bot = activeBotProfile() else { return }
        VoiceDiagnostics.record("mic.on", bot.id)
        await resumeCaptureAndReplies(for: bot)
    }

    public func sendAndStop(awaitingOnly: Bool = false) async {
        await sendAndStop(awaitingOnly: awaitingOnly, parkDraft: false)
    }

    private func sendAndStop(awaitingOnly: Bool, parkDraft: Bool) async {
        guard let bot = activeBotProfile(), activeScribe != nil, !isCurrentlySpeaking,
              let state = botStates[bot.id], !finalizing else { return }
        if !parkDraft, !state.visibleDraft.isEmpty {
            guard state.pendingDispatch == nil, !state.isCommittingOrDispatching else { return }
            guard !awaitingOnly else {
                statusBanner = "Unsent dictation. Say “Send and stop listening” to send it."
                publishState()
                await audioCues.playEarcon(.error)
                return
            }
            await dispatchActiveDraft(enterPlay: true)
        } else {
            isPlayMode = true
            cancelIdleCutoffTimer()
            cancelPatientHoldingTimer()
            cancelPauseEvaluationTimer()
            statusBanner = "Mic off."
            pendingUpdates += state.pendingRepliesToSpeak.filter { reply in !pendingUpdates.contains { $0.id == reply.id } }
            botStates[bot.id]?.pendingRepliesToSpeak.removeAll()
            if let pending = state.pendingDispatch, pending.inFlight {
                phase = .working(runId: pending.messageId, startedAt: pending.displayDate)
            } else {
                restorePlayPhase(bot)
            }
            await stopListeningPipeline(preserveProvisional: parkDraft)
            guard isPlayMode else { return }
            publishState()
            if canPlay { await audioCues.playEarcon(.micOff) }
            guard isPlayMode, activeBotId == bot.id else { return }
            playPendingIfReady(for: bot)
            if isPlayMode, !isCurrentlySpeaking { await audioIO.deactivateSession() }
        }
    }

    public func tapOrb() async {
        VoiceDiagnostics.record("tapOrb", activeBotId ?? "")
        await startObservingTransport()
        guard let bot = activeBotProfile() else { return }
        openInT3ThreadId = nil
        audioSuspendedByDisconnect = false

        guard !finalizing else { return }
        if canSendCandidate {
            revealCandidate(bot, manual: true)
            await dispatchActiveDraft()
            return
        }

        switch phase {
        case .idle:
            await startSessionListening(for: bot)

        case .listening(let hasDraft):
            if botStates[bot.id]?.isCommittingOrDispatching == true { return }
            if hasDraft || !(botStates[bot.id]?.visibleDraft.isEmpty ?? true) {
                await dispatchActiveDraft()
            }

        case .holding:
            await dispatchActiveDraft()

        case .grace:
            cancelGraceTimer()
            await dispatchActiveDraft()

        case .working, .queued:
            if canTurnMicOn { await turnMicOn(); return }
            await beginListening(for: bot, playReadyEarcon: true)

        case .waitingForApproval:
            // Tap while waitingForApproval -> Open in T3
            openInT3ThreadId = bot.threadId
            publishState()

        case .speaking:
            // Tap while speaking -> Interrupt -> Listening
            await interruptSpeakingAndListen(for: bot)

        case .paused(_, let undoDeadline):
            // Expiry can beat the timer callback. A tap after the deadline must resume immediately.
            if let undoDeadline, clock.now < undoDeadline, botStates[bot.id]?.undoDiscardedDraft != nil {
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
        VoiceDiagnostics.record("longPressOrb", activeBotId ?? "")
        guard let bot = activeBotProfile() else { return }
        openInT3ThreadId = nil

        switch phase {
        case .listening, .holding:
            await pauseKeepingDraft(for: bot)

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
        VoiceDiagnostics.record("pressActionButton", activeBotId ?? "")
        let beforeObservation = sessionGeneration
        await startObservingTransport()
        guard beforeObservation == sessionGeneration else { return }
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
            if botStates[bot.id]?.isCommittingOrDispatching == true { return }
            if hasDraft || !(botStates[bot.id]?.visibleDraft.isEmpty ?? true) {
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

        case .working, .queued, .waitingForApproval:
            await beginListening(for: bot, playReadyEarcon: true)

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
        VoiceDiagnostics.record("activateFromPublicURL")
        let beforeObservation = sessionGeneration
        await startObservingTransport()
        guard beforeObservation == sessionGeneration else { return }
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
            let hasDraft = !(botStates[bot.id]?.visibleDraft.isEmpty ?? true)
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
            await beginListening(for: bot, playReadyEarcon: true)

        case .working, .queued, .waitingForApproval:
            break
        }
    }

    /// Restores a draft discarded within the 5-second undo window.
    public func undoDiscard() async {
        VoiceDiagnostics.record("undoDiscard", activeBotId ?? "")
        guard let bot = activeBotProfile(),
              var state = botStates[bot.id],
              let stashed = state.undoDiscardedDraft,
              let deadline = state.undoDiscardDeadline,
              clock.now < deadline else {
            return
        }
        cancelUndoDiscardTimer()
        state.draft.replace(with: stashed)
        state.draftRequestID = state.undoRequestID
        state.undoDiscardedDraft = nil
        state.undoDiscardDeadline = nil
        botStates[bot.id] = state

        phase = .paused(hasDraft: !state.draft.isEmpty, undoDiscardDeadline: nil)
        statusBanner = nil
        publishState()
    }

    /// Switches active bot, parking the old bot's draft on its pill and speaking any queued reply
    /// on the destination bot when a session is active.
    /// Committed selection clears the destination dot, independent of playback.
    public func selectBot(id: String) async {
        VoiceDiagnostics.record("selectBot", id)
        guard id != activeBotId,
              let destinationBot = bots.first(where: { $0.id == id }) else {
            return
        }

        finishInterruptedSend()
        if isPlayMode || micOffReplay {
            let keepPlaying = isPlayMode
            sessionGeneration &+= 1
            isPlayMode = keepPlaying
            let generation = sessionGeneration
            cancelSlowWaitTimer()
            activeBotId = id
            activeError = nil
            statusBanner = nil
            botStates[id]?.pendingRepliesToSpeak.removeAll()
            if keepPlaying { restorePlayPhase(destinationBot) } else { phase = .idle }
            publishState()
            await cancelSpeakingPlayback()
            guard sessionGeneration == generation, !isCurrentlySpeaking else { return }
            await audioIO.deactivateSession()
            return
        }

        let wasSessionActive = phase.isSessionActive
        let wasListeningLike = phase.isListeningLike

        // An idle switch touches no audio resources.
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
        guard sessionGeneration == expectedSessionGen else { return }
        await cancelSpeakingPlayback()
        guard sessionGeneration == expectedSessionGen else { return }

        cancelSlowWaitTimer()
        cancelGraceTimer()
        cancelPatientHoldingTimer()
        cancelIdleCutoffTimer()
        openInT3ThreadId = nil

        let remainPaused = audioSuspendedByDisconnect || isPausedPhase
        activeBotId = destinationBot.id
        activeError = nil
        statusBanner = nil
        let hasDraft = !(botStates[destinationBot.id]?.visibleDraft.isEmpty ?? true)
        phase = remainPaused ? .paused(hasDraft: hasDraft, undoDiscardDeadline: nil) : .listening(hasDraft: hasDraft)
        publishState()

        if await transport.isConnected {
            await ensureSubscribed(threadId: destinationBot.threadId)
        }

        guard sessionGeneration == expectedSessionGen,
              activeBotId == destinationBot.id else {
            return
        }

        // If audio is suspended due to headset/earbud disconnect, never auto-announce or speak on bot switch!
        if audioSuspendedByDisconnect || isPausedPhase {
            let hasDraft = !(botStates[destinationBot.id]?.visibleDraft.isEmpty ?? true)
            phase = .paused(hasDraft: hasDraft, undoDiscardDeadline: nil)
            publishState()
            await audioIO.deactivateSession()
            return
        }

        // Announce bot name BEFORE consuming any queued reply, then recheck ownership & suspension!
        await announceBotName(destinationBot, expectedSessionGen: expectedSessionGen)

        guard sessionGeneration == expectedSessionGen,
              !audioSuspendedByDisconnect,
              activeBotId == destinationBot.id else {
            return
        }

        if wasListeningLike || botStates[destinationBot.id]?.draft.isEmpty == true {
            phase = .listening(hasDraft: !(botStates[destinationBot.id]?.visibleDraft.isEmpty ?? true))
            await resumeCaptureAndReplies(for: destinationBot)
        } else {
            phase = .paused(hasDraft: !(botStates[destinationBot.id]?.visibleDraft.isEmpty ?? true), undoDiscardDeadline: nil)
            publishState()
            await audioIO.deactivateSession()
        }
    }

    /// Reserve the cursor before the first suspension. A newer flick replaces
    /// this batch even in Play, where the session generation stays unchanged.
    public func replayTurn(id turnId: String) async {
        VoiceDiagnostics.record("replayTurn", turnId)
        guard foreground, let bot = activeBotProfile(), var state = botStates[bot.id] else { return }
        let playable = state.turns.filter { $0.role == .assistant && $0.hasSpeech }
        guard let index = playable.firstIndex(where: { $0.id == turnId }) else { return }
        let batch = ReplayBatch(
            autoListen: replayBatch?.autoListen ?? (!isPlayMode && phase.isSessionActive && !isPausedPhase && !micOffReplay),
            returnToPause: replayBatch?.returnToPause ?? isPausedPhase,
            remaining: playable[index...].map(\.id)[...]
        )
        audioSuspendedByDisconnect = false
        clearAfterBargeIn()
        if !isPlayMode { sessionGeneration &+= 1 }
        replayBatch = batch
        micOffReplay = !batch.autoListen
        // Navigation replaces the selected chat's backlog. Only arrivals after
        // this point belong in the automatic queue, after the explicit suffix.
        pendingUpdates.removeAll()
        state.pendingRepliesToSpeak.removeAll()
        state.stoppedReplies.removeAll()
        let known = playable.compactMap(\.canonicalMessageId)
        state.spokenHistoryIDs.formUnion(state.bufferedIDs.intersection(known))
        state.handledIDs.formUnion(known)
        state.bufferedIDs.subtract(known)
        state.replayCursorID = turnId
        botStates[bot.id] = state
        finishInterruptedSend()
        speakingTask?.cancel()
        cancelGatekeeper()
        cancelPostSpeechTask()
        cancelSlowWaitTimer()
        cancelGraceTimer()
        cancelPatientHoldingTimer()
        cancelIdleCutoffTimer()
        playbackToken = nil
        playingTurnID = nil
        phase = .speaking(replyId: turnId)
        publishState()

        await stopListeningPipeline(preserveProvisional: true)
        guard replayBatch?.id == batch.id else { return }
        await cancelSpeakingPlayback(navigating: true)
        guard replayBatch?.id == batch.id, activeBotId == bot.id else { return }
        // The selected turn was playable when tapped. Later items resolve
        // against the latest snapshot so edits and removals are respected.
        advanceReplay(for: bot, selected: playable[index])
    }

    @discardableResult
    private func advanceReplay(for bot: BotProfile, selected: VoiceTurn? = nil) -> Bool {
        guard var batch = replayBatch else { return false }
        while let id = batch.remaining.popFirst() {
            guard let turn = selected ?? botStates[bot.id]?.turns.first(where: { $0.id == id }),
                  turn.role == .assistant, turn.hasSpeech else { continue }
            replayBatch = batch
            botStates[bot.id]?.replayCursorID = id
            startSpeaking(turn: turn, bot: bot, autoListenAfter: batch.autoListen,
                          returnToPausedAfter: batch.returnToPause, replay: true)
            return true
        }
        replayBatch = nil
        botStates[bot.id]?.replayCursorID = nil
        return false
    }

    public func skipAllReplies(botID: String) async {
        guard let bot = activeBotProfile(), bot.id == botID, var state = botStates[botID] else { return }
        state.pendingRepliesToSpeak.removeAll()
        state.stoppedReplies.removeAll()
        state.spokenHistoryIDs.formUnion(state.bufferedIDs)
        state.handledIDs.formUnion(state.bufferedIDs)
        state.bufferedIDs.removeAll()
        state.replayCursorID = nil
        botStates[botID] = state
        pendingUpdates.removeAll()
        guard isCurrentlySpeaking, deliveryTurn?.queueKind != .question, urgentAlertReturnTarget == nil else {
            publishState()
            return
        }
        let generation = sessionGeneration
        let listen = replayBatch?.autoListen ?? (!isPlayMode && !micOffReplay)
        let paused = replayBatch?.returnToPause == true
        cancelPostSpeechTask()
        await cancelSpeakingPlayback()
        guard generation == sessionGeneration, activeBotId == botID, speakingTask == nil else { return }
        if listen {
            if activeScribe != nil {
                phase = .listening(hasDraft: !state.visibleDraft.isEmpty)
                if state.visibleDraft.isEmpty, let run = state.primaryActiveRun {
                    restorePhaseForActiveRun(run, bot: bot)
                } else { scheduleIdleCutoff(for: bot) }
                publishState()
                playPendingIfReady(for: bot)
            } else { await resumeCaptureAndReplies(for: bot) }
        } else {
            if isPlayMode { restorePlayPhase(bot) }
            else { phase = paused ? .paused(hasDraft: !state.visibleDraft.isEmpty, undoDiscardDeadline: nil) : .idle }
            publishState()
            if !playPendingIfReady(for: bot) { await audioIO.deactivateSession() }
        }
    }

    /// Stops all active audio and returns to `.idle`, deactivating the audio session.
    public func stopSession(preserveDraft: Bool = true, signalStop: Bool = false) async {
        VoiceDiagnostics.record("stopSession", activeBotId ?? "")
        if preserveDraft { finishInterruptedSend() } else { finalizingVoice = nil }
        // Park before sessionGeneration invalidates the live queue. A reply
        // already audible has been consumed, but preparation is still unheard.
        if preserveDraft, let id = activeBotId, var state = botStates[id] {
            var seen = Set(state.stoppedReplies.map(\.id))
            var queue = pendingUpdates
            if !playbackStarted, let turn = deliveryTurn { queue.insert(turn, at: 0) }
            queue += state.pendingRepliesToSpeak
            if let batch = replayBatch {
                queue = batch.remaining.compactMap { key in state.turns.first { $0.id == key } } + queue
            }
            state.stoppedReplies += queue.filter {
                $0.botId == id && $0.queueKind != .disposable && $0.queueKind != .question && seen.insert($0.id).inserted
            }
            botStates[id] = state
        }
        sessionGeneration &+= 1
        let expected = sessionGeneration
        speechEpoch &+= 1
        activeBargeInToken = nil
        audioSuspendedByDisconnect = false
        clearAfterBargeIn()
        cancelGatekeeper()
        cancelPostSpeechTask()
        cancelScribeRecoveryTask()
        cancelT3ReconnectTask()
        cancelSlowWaitTimer()
        cancelGraceTimer()
        cancelPatientHoldingTimer()
        cancelIdleCutoffTimer()
        cancelUndoDiscardTimer()
        openInT3ThreadId = nil

        if !preserveDraft, let botId = activeBotId {
            botStates[botId]?.draft.clear()
            botStates[botId]?.caption.reset()
            botStates[botId]?.mixedSpeech = false
            botStates[botId]?.pendingDispatch = nil
        }

        for id in botStates.keys {
            if !preserveDraft || id == activeBotId { botStates[id]?.pendingRepliesToSpeak.removeAll() }
            if !preserveDraft { botStates[id]?.stoppedReplies.removeAll() }
        }
        phase = .idle
        statusBanner = nil
        await stopListeningPipeline(preserveProvisional: preserveDraft)
        guard sessionGeneration == expected else { return }
        await cancelSpeakingPlayback()
        guard sessionGeneration == expected else { return }
        publishState()
        if signalStop {
            await audioCues.playEarcon(.sessionStopped)
            guard sessionGeneration == expected else { return }
        }
        await audioIO.deactivateSession()
    }

    /// Returns whether hands-free voice barge-in is currently enabled.
    public func isBargeInEnabled() -> Bool {
        bargeInEnabled
    }

    /// Enables or disables hands-free voice barge-in. Physical/remote interrupts always remain active.
    public func setBargeInEnabled(_ enabled: Bool) async {
        VoiceDiagnostics.record("setBargeInEnabled", String(enabled))
        guard bargeInEnabled != enabled else { return }
        bargeInEnabled = enabled

        if case .speaking = phase, replyTiming != nil || activeBargeInToken != nil, let bot = activeBotProfile() {
            if enabled && !isPlayMode && !micOffReplay {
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
                cancelIntentProbe()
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
        guard bargeInEnabled, !isPlayMode, !micOffReplay, replyTiming != nil || activeBargeInToken != nil,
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

        if let classifier = playbackClassifier,
           case .speaking(let replyID) = phase {
            guard intentTask == nil else { return }
            let id = speechGeneration
            let session = sessionGeneration
            let played = audioIO.needsEchoProtection
                ? audioIO.renderedSpeechSeconds().flatMap { replyTiming?.playedExcerpt(at: $0) } : nil
            let task = Task { [weak self, audioIO, scribeFactory] in
                let decision = await PlaybackIntentProbe.decide(pcm: bufferedPCM, audio: audioIO,
                    factory: scribeFactory, classifier: classifier, played: played)
                guard !Task.isCancelled else { return }
                VoiceDiagnostics.record("interruption.intent", "\(replyID) \(decision)")
                await self?.resolveInterruption(decision, replyID: replyID, bot: bot, pcm: bufferedPCM,
                                                generation: id, session: session)
            }
            intentTask = task
            await task.value
            return
        }
        await acceptInterruption(bot: bot, bufferedPCM: bufferedPCM)
    }

    private func cancelIntentProbe() {
        intentTask?.cancel()
        intentTask = nil
    }

    private func resolveInterruption(_ decision: PlaybackIntent, replyID: String, bot: BotProfile,
                                     pcm: [Data], generation: UInt64, session: UInt64) async {
        guard !Task.isCancelled, generation == speechGeneration, session == sessionGeneration,
              bargeInEnabled, !audioSuspendedByDisconnect, activeBotId == bot.id,
              case .speaking(let current) = phase, current == replyID else { return }
        intentTask = nil
        switch decision {
        case .interrupt:
            await acceptInterruption(bot: bot, bufferedPCM: pcm)
        case .repeatReply, .previousReply:
            if let id = decision == .previousReply ? currentState().previousID : botStates[bot.id]?.turns.replyID(previous: false) {
                await replayTurn(id: id)
            } else {
                await resolveInterruption(.keepSpeaking, replyID: replyID, bot: bot, pcm: pcm, generation: generation, session: session)
            }
        case .keepSpeaking, .uncertain:
            // No draft, interruption note, or new bot turn for a backchannel.
            let token = BargeInMonitoringToken(sessionGeneration: session,
                speechGeneration: generation, botId: bot.id)
            activeBargeInToken = token
            await audioIO.startBargeInMonitoring(enabled: true) { [weak self] next in
                Task { await self?.handleBargeInSpeechConfirmed(bufferedPCM: next, token: token) }
            }
        }
    }

    private func skipInterruptedUpdate() {
        guard let turn = deliveryTurn, turn.queueKind == .acceptedUpdate else { return }
        pendingUpdates.removeAll { $0.id == turn.id }
    }

    private func acceptInterruption(bot: BotProfile, bufferedPCM: [Data]) async {
        skipInterruptedUpdate()
        let expectedSessionGen = sessionGeneration
        activeBargeInToken = nil
        afterBargeIn = true
        afterBargeInBotId = bot.id
        let hasDraft = !(botStates[bot.id]?.visibleDraft.isEmpty ?? true)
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

    /// A headset press follows the same draft and handoff rules as Mic off.
    public func toggleHeadsetMic() async {
        if finalizing { await turnMicOff(); return }
        guard !audioSuspendedByDisconnect, !isPausedPhase, !isOfflinePhase,
              !finalizing, urgentAlertReturnTarget == nil, let bot = activeBotProfile(),
              !micOffReplay, botStates[bot.id]?.isCommittingOrDispatching != true else { return }
        if isPlayMode {
            guard foreground else { return }
            if isCurrentlySpeaking { await interruptSpeakingAndListen(for: bot) }
            else { await turnMicOn() }
            return
        }
        if isCurrentlySpeaking {
            isPlayMode = true
            activeBargeInToken = nil
            cancelIntentProbe()
            publishState()
            await audioIO.stopBargeInMonitoring()
            if canPlay { await audioCues.playEarcon(.micOff) }
            return
        }
        await turnMicOff()
    }

    public func turnMicOff() async {
        guard activeScribe != nil, !isCurrentlySpeaking, !isPlayMode else { return }
        if finalizing {
            if let id = activeBotId, botStates[id]?.isCommittingOrDispatching == true {
                muteDuringSend = scribeGeneration
            }
            return
        }
        cancelGatekeeper()
        cancelGraceTimer()
        speechEpoch &+= 1
        guard let bot = activeBotProfile(), let state = botStates[bot.id],
              !state.draft.isEmpty, state.pendingDispatch == nil, !state.isCommittingOrDispatching else {
            await sendAndStop(awaitingOnly: true, parkDraft: true)
            return
        }

        // Close the audio boundary now, then check the final words. In particular
        // Scribe can append or retract "go ahead" in its last commit.
        let session = sessionGeneration
        let approved = phase == .grace ? state.draft.fullText : nil
        cancelIdleCutoffTimer()
        cancelPatientHoldingTimer()
        await finishTurn(enterPlay: true)
        guard session == sessionGeneration, activeBotId == bot.id, isPlayMode,
              let final = botStates[bot.id] else { return }
        let text = final.draft.fullText
        let handoff = !afterBargeIn && echoCandidate == nil && !final.mixedSpeech &&
            !text.hasSuffix("?") && TurnEndRules.evaluate(draft: text, policy: .forTurnPolicy(bot.turnPolicy)) == .send
        if approved == text || handoff {
            await dispatchActiveDraft(enterPlay: true, alreadyCommitted: true)
            return
        }
        pendingUpdates += final.pendingRepliesToSpeak.filter { reply in !pendingUpdates.contains { $0.id == reply.id } }
        botStates[bot.id]?.pendingRepliesToSpeak.removeAll()
        restorePlayPhase(bot)
        statusBanner = "Mic off."
        publishState()
        if canPlay { await audioCues.playEarcon(.micOff) }
        guard session == sessionGeneration, activeBotId == bot.id, isPlayMode else { return }
        if !playPendingIfReady(for: bot), !isCurrentlySpeaking { await audioIO.deactivateSession() }
    }

    /// Handles non-headset remote play-pause interrupts.
    /// - While `.speaking`: interrupts playback and opens mic (identical to Action Button / tap interrupt).
    /// - While `.listening(hasDraft: true)` / `.holding` / `.grace`: sends draft.
    /// - While `.idle`: starts listening.
    /// Rejects delayed remote callbacks when audio was suspended by route disconnect.
    public func handleRemotePlayPauseInterrupt() async {
        VoiceDiagnostics.record("handleRemotePlayPauseInterrupt")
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
            if botStates[bot.id]?.isCommittingOrDispatching == true { return }
            if hasDraft || !(botStates[bot.id]?.visibleDraft.isEmpty ?? true) {
                await dispatchActiveDraft()
            } else {
                await stopSession(preserveDraft: true, signalStop: true)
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
        VoiceDiagnostics.record("handleAudioRouteDisconnected")
        finishInterruptedSend()
        // A route failure can occur between accepting an update and scheduling
        // its first PCM buffer. Only explicit resume in this same chat may play it.
        let waiting = pendingUpdates.filter { $0.queueKind == .acceptedUpdate }
        sessionGeneration &+= 1
        pendingUpdates = waiting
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

        let expected = sessionGeneration
        if let bot = activeBotProfile(), phase.isSessionActive, !isPausedPhase, !isOfflinePhase {
            let hasDraft = !(botStates[bot.id]?.visibleDraft.isEmpty ?? true)
            phase = .paused(hasDraft: hasDraft, undoDiscardDeadline: nil)
            statusBanner = nil
        }
        await stopListeningPipeline(preserveProvisional: true)
        guard expected == sessionGeneration, audioSuspendedByDisconnect else { return }
        await cancelSpeakingPlayback()
        guard expected == sessionGeneration, audioSuspendedByDisconnect else { return }
        publishState()
        await audioIO.deactivateSession()
    }

    /// Notifies the engine of local speech onset (for barge-in or cancelling in-flight gatekeeper / grace sends).
    private func captureOnset(_ capture: CaptureRoute) async {
        guard route === capture, activeScribe != nil else { return }
        await handleLocalSpeechOnset()
    }

    private func cancelOnset() {
        onsetTask?.cancel()
        onsetTask = nil
    }

    private func reserveListening(for bot: BotProfile) {
        deferredForSound = false
        cancelOnset()
        discardProgress { _ in true }
        cancelPreparation()
        followUpStarted = true
        cancelSlowWaitTimer()
        phase = .listening(hasDraft: !(botStates[bot.id]?.visibleDraft.isEmpty ?? true))
        scheduleIdleCutoff(for: bot)
        publishState()
    }

    private func rememberEchoRisk(for bot: BotProfile) {
        guard audioIO.needsEchoProtection, echoCandidate == nil, let recent = recentPlayback, recent.botID == bot.id,
              clock.now.timeIntervalSince(recent.ended) <= 5 else { return }
        echoCandidate = recent.excerpt
        echoEligible = botStates[bot.id]?.draft.isEmpty == true
    }

    public func handleLocalSpeechOnset() async {
        guard let bot = activeBotProfile(), activeScribe != nil, !finalizing else { return }
        // A rising level may be the first syllable or just road noise. Buy one
        // recognition window per unchanged draft. Only new words renew it.
        if phase.isListeningLike, botStates[bot.id]?.visibleDraft.isEmpty == false {
            guard !deferredForSound,
                  pauseEvaluationTask != nil || gatekeeperTask != nil || graceTask != nil else { return }
            deferredForSound = true
            VoiceDiagnostics.record("pause.soundDeferral", bot.id)
            speechEpoch &+= 1
            cancelGatekeeper()
            cancelGraceTimer()
            phase = .listening(hasDraft: true)
            schedulePauseEvaluationTimer(for: bot)
            publishState()
            return
        }
        speechEpoch &+= 1
        cancelGatekeeper()
        cancelGraceTimer()
        rememberEchoRisk(for: bot)
        if case .holding = phase { schedulePatientHoldingTimerIfNeeded(for: bot) }
        if phase.isListeningLike {
            phase = .listening(hasDraft: !(botStates[bot.id]?.visibleDraft.isEmpty ?? true))
            scheduleIdleCutoff(for: bot)
            publishState()
        }
        // A bump, breath or beep must never permanently suppress a reply.
        guard !followUpStarted, onsetTask == nil else { return }
        discardProgress { _ in true }
        let capture = route
        cancelQuestionTimer()
        onsetTask = Task { [weak self, clock] in
            do { try await clock.sleep(for: 0.9) } catch { return }
            await self?.expireOnset(bot: bot, capture: capture)
        }
    }

    private func expireOnset(bot: BotProfile, capture: CaptureRoute) {
        guard !Task.isCancelled, route === capture, activeBotId == bot.id else { return }
        onsetTask = nil
        updateQuestionTimer()
        if botStates[bot.id]?.visibleDraft.isEmpty == true {
            // A short acoustic hold can expire before Scribe returns the first words.
            // Keep the original risk window available for that later transcript.
            echoCandidate = nil
            playPendingIfReady(for: bot)
        }
    }

    /// Evaluates the configured `TurnEndGatekeeper` against the current draft tail.
    /// Cancelled immediately on speech onset, transcript arrival, bot switch, or stop.
    public func evaluateGatekeeperOnPause() async {
        cancelPauseEvaluationTimer()
        guard let bot = activeBotProfile(),
              phase.isListeningLike,
              let state = botStates[bot.id],
              !state.isCommittingOrDispatching,
              !state.draft.isEmpty else {
            return
        }

        cancelGatekeeper()

        let botId = bot.id
        let policy = bot.turnPolicy
        let snapshot = state.draft.snapshot()
        let lastSentence = echoCandidate
        let bargeInFlag = afterBargeIn && (afterBargeInBotId == botId)
        let capturedSessionGen = sessionGeneration
        let capturedSpeechEpoch = speechEpoch

        // Resolve before consuming the command. Releasing the held queue first
        // would start an unrelated reply (and a second pre-speech beep).
        let segment = state.draft.provisionalText.isEmpty ? state.draft.committedSegments.last ?? "" : state.draft.provisionalText
        var resolved = VoiceCommand.draftControl(segment, bots: bots)
        if resolved == nil, !hasExplicitHandoff(state), VoiceCommand.parse(segment, bots: bots) == nil,
           state.pendingDispatch == nil, !state.mixedSpeech,
           let (sentence, kept) = VoiceCommand.controlSentence(segment),
           let classifier = gatekeeper as? any VoiceControlClassifier {
            let action = await classifier.voiceControl(sentence, bots: bots)
            // Never act on a stale transcript, including after a switch away and back.
            guard !Task.isCancelled, activeBotId == botId, sessionGeneration == capturedSessionGen,
                  speechEpoch == capturedSpeechEpoch, phase.isListeningLike, !finalizing,
                  botStates[botId]?.draft.revision == snapshot.revision,
                  botStates[botId]?.isCommittingOrDispatching == false else { return }
            // Switching preserves prior sentences. Erasing them requires a standalone
            // segment or the explicit "voice command" prefix, even at a high score.
            if let action, action != .discardDictation || kept.isEmpty ||
                sentence.lowercased().hasPrefix("voice command ") ||
                sentence.lowercased().hasPrefix("голосовая команда ") {
                resolved = (action, kept)
            }
        }
        if let control = resolved {
            guard state.pendingDispatch == nil, !state.mixedSpeech,
                  !Self.matchesPlayedWords(Self.words(segment), in: lastSentence.map(Self.words) ?? []) else { return }
            guard state.draft.provisionalText.isEmpty else {
                await activeScribe?.commit()
                return
            }
            guard commandRevision == snapshot.revision else { return }
            commandRevision = nil
            VoiceDiagnostics.record("command", String(describing: control.command))
            if control.command == .discardDictation {
                await discardCurrentDictation()
                return
            }
            var kept = Array(state.draft.committedSegments.dropLast())
            if !control.kept.isEmpty { kept.append(control.kept) }
            botStates[bot.id]?.draft.replace(with: kept.joined(separator: " "))
            botStates[bot.id]?.caption.reset()
            followUpStarted = !kept.isEmpty
            phase = .listening(hasDraft: !kept.isEmpty)
            publishState()
            if case .agent(let id) = control.command {
                await selectBot(id: id)
            } else {
                await onCommand?(.help)
            }
            return
        }
        let local = VoiceCommand.parse(segment)
        if local == .sendAndStop || local == .stopAfterReply {
            guard state.pendingDispatch == nil, !state.mixedSpeech,
                  !Self.matchesPlayedWords(Self.words(segment), in: lastSentence.map(Self.words) ?? []) else { return }
            guard state.draft.provisionalText.isEmpty else {
                await activeScribe?.commit()
                return
            }
            guard commandRevision == snapshot.revision else { return }
            commandRevision = nil
            let kept = state.draft.committedSegments.dropLast().joined(separator: " ")
            botStates[bot.id]?.draft.replace(with: kept)
            botStates[bot.id]?.caption.reset()
            followUpStarted = !kept.isEmpty
            phase = .listening(hasDraft: !kept.isEmpty)
            if local == .stopAfterReply && !kept.isEmpty {
                statusBanner = "Unsent dictation. Say “Send and stop listening” to send it."
                publishState()
                await audioCues.playEarcon(.error)
                return
            }
            if kept.isEmpty {
                await sendAndStop()
            } else {
                // The command already closed the segment. Never append another
                // commit (or audio after the command) to the outgoing text.
                await dispatchActiveDraft(enterPlay: true, alreadyCommitted: true)
            }
            return
        }
        if local == .replay || local == .previous {
            guard state.pendingDispatch == nil, !state.mixedSpeech,
                  !Self.matchesPlayedWords(Self.words(segment), in: lastSentence.map(Self.words) ?? []) else { return }
            VoiceDiagnostics.record("command", local == .previous ? "previous" : "replay")
            var kept = state.draft.committedSegments
            if state.draft.provisionalText.isEmpty { kept.removeLast() }
            botStates[bot.id]?.draft.replace(with: kept.joined(separator: " "))
            botStates[bot.id]?.caption.reset()
            followUpStarted = !kept.isEmpty
            if let id = local == .previous ? currentState().previousID : state.turns.replyID(previous: false) {
                await replayTurn(id: id)
            } else {
                phase = .listening(hasDraft: !kept.isEmpty)
                publishState()
                playPendingIfReady(for: bot)
            }
            return
        }
        if let command = VoiceCommand.parse(state.draft.fullText, bots: bots) {
            guard state.pendingDispatch == nil, !state.mixedSpeech,
                  !Self.matchesPlayedWords(Self.words(state.draft.fullText), in: lastSentence.map(Self.words) ?? []) else { return }
            // Scribe uses manual commits. Only a subsequent final result can act.
            if !state.draft.provisionalText.isEmpty {
                await activeScribe?.commit()
                return
            }
            guard state.draft.committedSegments.count == 1, commandRevision == snapshot.revision else { return }
            commandRevision = nil
            VoiceDiagnostics.record("command", String(describing: command))
            if command == .stop {
                await stopSession(preserveDraft: false, signalStop: true)
                return
            }
            consumePlaybackSegment(for: bot)
            switch command {
            case .pause: await pauseKeepingDraft(for: bot)
            case .agent(let id): _ = await startListeningForBot(id: id)
            default: await onCommand?(command)
            }
            return
        }

        let task = Task { [weak self] in
            guard let self else { return }
            let evaluationStart = ContinuousClock.now
            let outcome = await self.gatekeeper.evaluate(
                draftTail: snapshot.text,
                botLastSentence: lastSentence,
                policy: policy,
                afterBargeIn: bargeInFlag
            )
            guard !Task.isCancelled else { return }
            VoiceDiagnostics.record("gate", "\(outcome.rawValue) \(evaluationStart.duration(to: .now))")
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
        // Ignore stale responses even when the user repeats the same words.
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

        gatekeeperTask = nil
        let draft = latestState.draft.fullText
        let normalized = Self.words(draft)
        let played = echoCandidate.map(Self.words) ?? []
        let containsOnlyPlayedWords = normalized.count >= 2 && Self.matchesPlayedWords(normalized, in: played)
        // Only a literal user command can end the session. Acknowledgments and model
        // predictions have no authority to close capture.
        let phrase = normalized.joined(separator: " ")
        let interrupted = afterBargeIn && afterBargeInBotId == botId
        if PlaybackIntentProbe.asksToRepeat(phrase), !PlaybackIntentProbe.isQuoted(draft), latestState.pendingDispatch == nil,
           outcome != .echoOnly, !Self.matchesPlayedWords(normalized, in: played),
           let last = latestState.turns.last(where: { $0.role == .assistant && $0.hasSpeech }) {
            botStates[bot.id]?.draft.clear()
            botStates[bot.id]?.caption.reset()
            botStates[bot.id]?.mixedSpeech = false
            followUpStarted = false
            await replayTurn(id: last.id)
            return
        }
        if interrupted, !containsOnlyPlayedWords,
           ["stop talking", "be quiet", "quiet", "замолчи", "хватит"].contains(phrase)
            || (outcome == .stopOnly && TurnEndRules.match(draft: draft, afterBargeIn: true,
                policy: .forTurnPolicy(bot.turnPolicy))?.outcome == .stopOnly) {
            consumePlaybackSegment(for: bot)
            return
        }

        switch outcome {
        case .echoOnly:
            // Require independent evidence from playback and the classifier.
            guard echoEligible, containsOnlyPlayedWords, normalized.count >= 2 else {
                if echoCandidate != nil { botStates[botId]?.mixedSpeech = true }
                return
            }
            consumePlaybackSegment(for: bot)
        case .wait, .stopOnly:
            // Give a subsequent standalone command its own Scribe segment.
            if !latestState.draft.provisionalText.isEmpty { await activeScribe?.commit() }
        case .mixedWait:
            botStates[botId]?.mixedSpeech = true
        case .send, .mixedSend:
            // Do not auto-send a possible repetition of a playback fragment.
            if containsOnlyPlayedWords && normalized.count >= 2 { return }
            if outcome == .mixedSend { botStates[botId]?.mixedSpeech = true }
            scheduleSendGrace(expectedRevision: expectedRevision, for: bot)
        }
    }

    private func consumePlaybackSegment(for bot: BotProfile) {
        guard let state = botStates[bot.id], state.pendingDispatch == nil,
              state.draft.committedSegments.count + (state.draft.provisionalText.isEmpty ? 0 : 1) == 1 else { return }
        botStates[bot.id]?.draft.clear()
        botStates[bot.id]?.caption.reset()
        botStates[bot.id]?.mixedSpeech = false
        clearAfterBargeIn()
        followUpStarted = false
        rotateRecognizer()
        phase = .listening(hasDraft: false)
        cancelPatientHoldingTimer()
        scheduleIdleCutoff(for: bot)
        publishState()
        playPendingIfReady(for: bot)
    }

    // Match a contiguous excerpt, never an overlap ratio. Allow one spelling edit
    // on one long word only with at least two other exact anchors ("Andre"/"Andrey").
    private static func matchesPlayedWords(_ transcript: [String], in played: [String]) -> Bool {
        guard !transcript.isEmpty, played.count >= transcript.count else { return false }
        return (0...(played.count - transcript.count)).contains { start in
            var allowedTypo = transcript.count >= 3
            for (offset, word) in transcript.enumerated() {
                let other = played[start + offset]
                if word == other { continue }
                guard allowedTypo, min(word.count, other.count) >= 5,
                      abs(word.count - other.count) <= 1 else { return false }
                let prefix = zip(word, other).prefix { $0 == $1 }.count
                let a = word.dropFirst(prefix)
                let b = other.dropFirst(prefix)
                guard a.dropFirst(a.count >= b.count ? 1 : 0) == b.dropFirst(b.count >= a.count ? 1 : 0)
                else { return false }
                allowedTypo = false
            }
            return true
        }
    }

    private static func words(_ text: String) -> [String] {
        text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    // MARK: - Session Start, Preflight & Listening Pipeline

    private func startSessionListening(for bot: BotProfile) async {
        sessionGeneration &+= 1
        restoreStoppedReplies(for: bot)
        clearAfterBargeIn()
        audioSuspendedByDisconnect = false
        activeError = nil
        statusBanner = nil

        let connected = await ensureConnectedWithPreflight(for: bot, pendingSend: false)
        guard connected else { return }

        await resumeCaptureAndReplies(for: bot)
    }

    private func resumeCaptureAndReplies(for bot: BotProfile) async {
        let generation = sessionGeneration
        await beginListening(for: bot, playReadyEarcon: true)
        guard generation == sessionGeneration, activeBotId == bot.id, activeScribe != nil,
              phase.isListeningLike, botStates[bot.id]?.visibleDraft.isEmpty == true, !followUpStarted else { return }
        if let primary = botStates[bot.id]?.primaryActiveRun {
            cancelIdleCutoffTimer()
            restorePhaseForActiveRun(primary, bot: bot)
        }
        playPendingIfReady(for: bot)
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

        await resumeCaptureAndReplies(for: bot)
    }

    private func retryFromOffline(for bot: BotProfile) async {
        cancelT3ReconnectTask()
        let hasPendingDispatch = botStates[bot.id]?.pendingDispatch != nil
        let connected = await ensureConnectedWithPreflight(for: bot, pendingSend: hasPendingDispatch)
        guard connected else { return }

        statusBanner = nil
        activeError = nil

        await resumeCaptureAndReplies(for: bot)
        if hasPendingDispatch, activeBotId == bot.id, activeScribe != nil {
            await dispatchActiveDraft()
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
        finishInterruptedSend()
        let expected = sessionGeneration
        clearAfterBargeIn()
        cancelGatekeeper()
        cancelPostSpeechTask()
        await stopListeningPipeline(preserveProvisional: true)
        guard sessionGeneration == expected else { return }
        await cancelSpeakingPlayback()
        guard sessionGeneration == expected else { return }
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

        let hasDraft = !(botStates[bot.id]?.visibleDraft.isEmpty ?? true)
        phase = .offline(reason: reason, hasDraft: hasDraft)
        statusBanner = (reason == .hostAsleep) ? "Agent request failed" : "Offline"
        publishState()

        guard !isPlayMode || foreground else { return }
        await audioCues.playEarcon(.error)
        guard sessionGeneration == expected, isOfflinePhase, activeScribe == nil else { return }
        let failure = reason == .hostAsleep ? "Agent request failed" : "Offline"
        let line = hasDraft ? failure + ", holding your message" : failure
        await audioCues.speakNarrator(line)
        guard sessionGeneration == expected, isOfflinePhase, activeScribe == nil else { return }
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
        isPlayMode = false
        deferredForSound = false
        if isPausedPhase || isOfflinePhase {
            await audioCues.stopNarrator()
            guard expectedSessionGen == sessionGeneration, activeBotId == bot.id else { return }
        }
        if activeScribe != nil, !isCurrentlySpeaking {
            reserveListening(for: bot)
            if playReadyEarcon { await audioCues.playEarcon(.ready) }
            return
        }
        if speakingTask != nil {
            await cancelSpeakingPlayback(preserveBargeInHandoff: preserveBargeInHandoff)
        }
        guard sessionGeneration == expectedSessionGen,
              !audioSuspendedByDisconnect,
              activeBotId == bot.id else {
            await audioIO.stopBargeInMonitoring()
            return
        }

        cancelScribeRecoveryTask()
        cancelGraceTimer()
        cancelGatekeeper()
        cancelUndoDiscardTimer()
        activeError = nil
        statusBanner = nil
        scribeReconnectAttempts = 0

        let hasDraft = !(botStates[bot.id]?.visibleDraft.isEmpty ?? true)
        phase = .listening(hasDraft: hasDraft)
        publishState()

        let opened = await openScribeAndCapture(
            for: bot,
            expectedSessionGen: expectedSessionGen,
            preRollPCM: preRollPCM
        )
        guard opened else { return }
        publishState()
        if playReadyEarcon { await audioCues.playEarcon(.ready) }
        guard sessionGeneration == expectedSessionGen, activeBotId == bot.id, phase.isListeningLike else { return }
        scheduleIdleCutoff(for: bot)
        schedulePatientHoldingTimerIfNeeded(for: bot)
    }

    /// Starts a fresh Scribe session + microphone capture without touching `DraftBuffer`.
    /// Uses a single FIFO `AsyncStream<Data>` so pre-roll, barge-in handoff chunks, and live capture
    /// chunks reach Scribe in order. A stalled consumer triggers bounded overflow recovery.
    @discardableResult
    private func openScribeAndCapture(
        for bot: BotProfile,
        expectedSessionGen: UInt64? = nil,
        preRollPCM: [Data] = []
    ) async -> Bool {
        let targetSessionGen = expectedSessionGen ?? sessionGeneration
        resetCandidate()
        if let parkedCandidate, parkedCandidate.generation == targetSessionGen, parkedCandidate.bot == bot.id {
            candidate = parkedCandidate.draft
        }
        parkedCandidate = nil
        scribeGeneration &+= 1
        let myGen = scribeGeneration
        let scribe = scribeFactory.makeSession()
        activeScribe = scribe

        let events = await scribe.makeEventStream()
        guard scribeGeneration == myGen, sessionGeneration == targetSessionGen else { return false }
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
            let capture = CaptureRoute()
            route = capture
            capture.route(to: pcmContinuation)
            // Buffer speech immediately, including the handoff and the WebSocket handshake.
            try await audioIO.startCapture(
                onPCM16k: { [weak self] pcm in
                    if !capture.send(pcm) {
                        Task { await self?.captureOverflow(capture) }
                    }
                },
                onLocalSpeechOnset: { [weak self] in
                    Task { await self?.captureOnset(capture) }
                }
            )
            guard scribeGeneration == myGen, sessionGeneration == targetSessionGen else { return false }
            try await scribe.start()
            let forwarding = Task {
                for await chunk in pcmStream {
                    if Task.isCancelled { break }
                    await scribe.sendAudio(chunk)
                }
            }
            guard scribeGeneration == myGen,
                  sessionGeneration == targetSessionGen,
                  !audioSuspendedByDisconnect,
                  phase.isSessionActive, !isPausedPhase,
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
            pcmForwardingTask = forwarding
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
        let expected = sessionGeneration
        clearAfterBargeIn()
        cancelSlowWaitTimer()
        activeError = errorMessage
        cancelIdleCutoffTimer()
        cancelPatientHoldingTimer()
        cancelGraceTimer()
        cancelGatekeeper()
        await stopListeningPipeline(preserveProvisional: true)
        guard expected == sessionGeneration, activeBotId == bot.id else { return }
        let draftExists = !(botStates[bot.id]?.visibleDraft.isEmpty ?? true)
        phase = .paused(hasDraft: draftExists, undoDiscardDeadline: nil)
        publishState()
        await audioCues.playEarcon(.error)
        guard sessionGeneration == expected, isPausedPhase else { return }
        await audioIO.deactivateSession()
    }

    /// Routes new audio to the next turn, drains queued PCM into Scribe, sends a final `scribe.commit()` and awaits
    /// `.committed` all under ONE shared end-to-end bounded deadline (`config.finalCommitTimeout`)
    /// so stalled Scribe writes can never wedge dispatch indefinitely.
    private func finishTurn(enterPlay: Bool = false) async {
        guard activeScribe != nil else { return }
        let finishing = scribeGeneration
        finalizingGeneration = finishing
        defer { if finalizingGeneration == finishing { finalizingGeneration = nil } }
        let (next, output) = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingNewest(64))
        route.route(to: output)
        let myScribeGen = scribeGeneration
        let mySessionGen = sessionGeneration
        let capturedScribe = activeScribe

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

        let requestedMute = muteDuringSend == finishing && !enterPlay
        if enterPlay || requestedMute, let id = activeBotId, botStates[id]?.draft.isEmpty == false {
            isPlayMode = true
            await stopListeningPipeline(preserveProvisional: true)
            if requestedMute, canPlay { await audioCues.playEarcon(.micOff) }
            return
        }

        // A server auto-commit is indistinguishable from a manual acknowledgment.
        // Fence the old socket even if a commit arrived before the deadline.
        replaceRecognizer(stream: next, output: output)
    }

    private func captureOverflow(_ capture: CaptureRoute) async {
        guard route === capture else { return }
        activeError = "Speech recognition fell behind. Some audio was lost."
        publishState()
        if !finalizing { await handleScribeEvent(.disconnected(activeError), generation: scribeGeneration) }
    }

    private func rotateRecognizer(retryDelay: TimeInterval = 0) {
        commandRevision = nil
        let (stream, output) = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingNewest(64))
        route.route(to: output)
        replaceRecognizer(stream: stream, output: output, retryDelay: retryDelay)
    }

    private func replaceRecognizer(stream: AsyncStream<Data>, output: AsyncStream<Data>.Continuation, retryDelay: TimeInterval = 0) {
        resetCandidate()
        scribeGeneration &+= 1
        let generation = scribeGeneration
        scribeEventTask?.cancel()
        pcmForwardingContinuation?.finish()
        pcmForwardingTask?.cancel()
        if let previous = activeScribe { Task { await previous.stop() } }
        if let id = activeBotId { botStates[id]?.caption.reset() }
        let replacement = scribeFactory.makeSession()
        activeScribe = replacement
        pcmForwardingContinuation = output
        scribeEventTask = Task { [weak self, clock] in
            if retryDelay > 0 {
                do { try await clock.sleep(for: retryDelay) } catch { return }
            }
            let events = await replacement.makeEventStream()
            guard !Task.isCancelled else { return }
            await self?.startForwarder(replacement, stream: stream, generation: generation)
            for await event in events {
                if Task.isCancelled { return }
                await self?.handleScribeEvent(event, generation: generation)
            }
        }
    }

    private func startForwarder(_ scribe: any ScribeSessionProtocol, stream: AsyncStream<Data>, generation: UInt64) {
        guard generation == scribeGeneration else { return }
        pcmForwardingTask = Task { [weak self] in
            do {
                try await scribe.start()
                for await chunk in stream {
                    if Task.isCancelled { return }
                    await scribe.sendAudio(chunk)
                }
            } catch {
                guard !Task.isCancelled else { return }
                await self?.handleScribeEvent(.disconnected(error.localizedDescription), generation: generation)
            }
        }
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
        let generation = scribeGeneration
        let timeoutTask = Task { [weak self] in
            guard let self else { return }
            do { try await self.clock.sleep(for: timeout) } catch { return }
            await self.resumePendingCommitWaiter(generation: generation)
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

    private func resumePendingCommitWaiter(generation: UInt64? = nil) {
        guard generation == nil || generation == scribeGeneration else { return }
        if let waiter = pendingCommitWaiter {
            pendingCommitWaiter = nil
            waiter.resume()
        }
    }

    private func stopListeningPipeline(preserveProvisional: Bool) async {
        commandRevision = nil
        route.route(to: nil)
        route = CaptureRoute()
        followUpStarted = false
        cancelOnset()
        cancelPreparation()
        resetCandidate()
        scribeGeneration &+= 1
        resumePendingCommitWaiter()
        scribeEventTask?.cancel()
        scribeEventTask = nil
        pcmForwardingContinuation?.finish()
        pcmForwardingContinuation = nil
        pcmForwardingTask?.cancel()
        pcmForwardingTask = nil
        let scribe = activeScribe
        activeScribe = nil
        if preserveProvisional, let botId = activeBotId {
            botStates[botId]?.draft.preserveProvisionalOnDisconnect()
            botStates[botId]?.caption.reset()
        }
        if let scribe { Task { await scribe.stop() } }
        await audioIO.stopCapture()
    }

    private func pauseKeepingDraft(for bot: BotProfile, idleCutoff: Bool = false) async {
        finishInterruptedSend()
        let expectedSessionGen = sessionGeneration
        speechEpoch &+= 1
        clearAfterBargeIn()
        cancelGatekeeper()
        await stopListeningPipeline(preserveProvisional: true)
        guard sessionGeneration == expectedSessionGen, !idleCutoff || !isPlayMode,
              activeBotId == bot.id else {
            return
        }
        cancelIdleCutoffTimer()
        cancelPatientHoldingTimer()
        cancelGraceTimer()

        let hasDraft = !(botStates[bot.id]?.visibleDraft.isEmpty ?? true)
        phase = .paused(hasDraft: hasDraft, undoDiscardDeadline: nil)
        statusBanner = nil
        publishState()

        // Only announce an automatic timeout. A deliberate pause stays silent.
        if idleCutoff { await audioCues.speakNarrator("Mic off") }

        // Recheck session ownership after `"Mic off"` so Stop / bot switch / resume during narrator
        // playback NEVER pops a queued reply, starts TTS, or deactivates a newly started audio session.
        guard sessionGeneration == expectedSessionGen,
              !audioSuspendedByDisconnect,
              activeBotId == bot.id,
              case .paused = phase else {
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
        state.caption.reset()
        state.mixedSpeech = false
        state.undoDiscardedDraft = stashed
        state.undoRequestID = state.draftRequestID
        state.undoDiscardDeadline = deadline
        state.pendingDispatch = nil
        botStates[bot.id] = state

        phase = .paused(hasDraft: false, undoDiscardDeadline: deadline)
        statusBanner = "Draft discarded · Tap to undo"
        publishState()

        cancelUndoDiscardTimer()
        let botId = bot.id
        undoDiscardTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.clock.sleep(for: max(0, deadline.timeIntervalSince(self.clock.now)))
                await self.expireUndoDiscardWindow(for: botId, expectedDeadline: deadline)
            } catch {
                // Cancelled by undo or resume.
            }
        }
    }

    private func expireUndoDiscardWindow(for botId: String, expectedDeadline: Date) {
        guard !Task.isCancelled else { return }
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

    // Keep unconfirmed speech out of UI, persistence, command execution and send timers.
    private var candidate = DraftBuffer()
    private var candidateTask: Task<Void, Never>?
    private var candidateEpoch: UInt64 = 0
    private var canSendCandidate: Bool {
        guard let id = activeBotId, let state = botStates[id] else { return false }
        return activeScribe != nil && (!isCurrentlySpeaking || preparingReply != nil) && !finalizing && !candidate.isEmpty &&
            state.draft.isEmpty && !state.isCommittingOrDispatching && state.pendingDispatch == nil
    }
    private var candidateFailure = false
    private var candidateHold: Task<Void, Never>?
    private var parkedCandidate: (generation: UInt64, bot: String, draft: DraftBuffer)?

    // A hidden transcript may become real dictation. Give the classifier a
    // bounded head start without dropping progress or blocking a final forever.
    private func holdCandidate(for bot: BotProfile) {
        discardProgress { _ in true }
        candidateHold?.cancel()
        cancelQuestionTimer()
        candidateHold = Task { [weak self, clock] in
            do { try await clock.sleep(for: 2) } catch { return }
            await self?.releaseCandidateHold(for: bot)
        }
    }

    private func releaseCandidateHold(for bot: BotProfile) {
        guard !Task.isCancelled, bot.id == activeBotId else { return }
        candidateHold?.cancel()
        candidateHold = nil
        updateQuestionTimer()
        playPendingIfReady(for: bot)
    }

    private func resetCandidate() {
        candidateHold?.cancel()
        candidateHold = nil
        candidateEpoch &+= 1
        candidateTask?.cancel()
        candidateTask = nil
        candidate.clear()
        if candidateFailure && activeError == Self.intentError { activeError = nil }
        candidateFailure = false
    }

    private static let intentError = "Couldn’t check speech. Tap to send."

    // A short reply with an explicit radio handoff is stronger evidence than
    // a generic backchannel score. Require a recently played question on this bot.
    private var replyPlayedAt: [String: Date] = [:]

    private func recentReply(for bot: BotProfile) -> String? {
        guard let played = replyPlayedAt[bot.id], clock.now.timeIntervalSince(played) < 90 else { return nil }
        return botStates[bot.id]?.lastBotSentence
    }

    private func isRadioAnswer(_ text: String, to bot: BotProfile) -> Bool {
        guard let question = recentReply(for: bot), question.hasSuffix("?"),
              !text.contains(where: { "«»“”\"‘’'".contains($0) }),
              !Self.matchesPlayedWords(Self.words(text), in: Self.words(question)) else { return false }
        var words = Self.words(text)
        guard let last = words.popLast(), ["over", "прием", "приём"].contains(last) else { return false }
        if words.first == "oh" || words.first == "о" { words.removeFirst() }
        return ["yes", "no", "absolutely", "yes absolutely", "no absolutely not",
                "definitely", "yes definitely", "да", "нет", "конечно", "да конечно", "да абсолютно"]
            .contains(words.joined(separator: " "))
    }

    private func checkCandidate(_ classifier: any DictationClassifier, bot: BotProfile) {
        guard candidateTask == nil, !candidate.isEmpty else { return }
        let text = candidate.fullText
        let epoch = candidateEpoch
        let reply = recentReply(for: bot)
        let controls = gatekeeper as? any VoiceControlClassifier
        let profiles = bots
        candidateTask = Task { [weak self] in
            var result = try? await classifier.dictationIntent(text, recentReply: reply)
            // A mistranscribed standalone control may otherwise stay hidden forever.
            // This only reveals text. Execution requires a pause and a committed segment.
            if result == .uncertain, let controls, !Task.isCancelled,
               await controls.voiceControl(text, bots: profiles) != nil {
                result = .directed
            }
            guard !Task.isCancelled else { return }
            await self?.finishCandidate(result, checked: text, epoch: epoch, bot: bot, classifier: classifier)
        }
    }

    private func finishCandidate(_ result: DictationIntent?, checked: String, epoch: UInt64,
                                 bot: BotProfile, classifier: any DictationClassifier) {
        guard candidateEpoch == epoch else { return }
        candidateTask = nil
        guard activeBotId == bot.id, activeScribe != nil, !finalizing, !isPausedPhase,
              botStates[bot.id]?.draft.isEmpty == true else { resetCandidate(); return }
        VoiceDiagnostics.record("dictation.intent", result.map { String(describing: $0) } ?? "unavailable")
        // Accept an extension of confirmed words, never a Scribe rewrite of them.
        // Short freeform answers can sound like backchannels. Explicitly
        // classified background speech still stays out of the draft.
        let possibleAnswer = result == .uncertain && botStates[bot.id]?.presentedQuestion != nil
        if (result == .directed || possibleAnswer) && (candidate.fullText == checked || candidate.fullText.hasPrefix(checked + " ")) {
            revealCandidate(bot, manual: false)
        } else if candidate.fullText != checked {
            checkCandidate(classifier, bot: bot)
        } else if result == nil {
            candidateFailure = true
            activeError = Self.intentError
            publishState()
        } else if result == .background {
            releaseCandidateHold(for: bot)
        }
    }

    private func revealCandidate(_ bot: BotProfile, manual: Bool) {
        let accepted = candidate
        resetCandidate()
        rememberEchoRisk(for: bot)
        for segment in accepted.committedSegments { botStates[bot.id]?.draft.applyCommitted(segment) }
        if !accepted.provisionalText.isEmpty {
            botStates[bot.id]?.caption.update(accepted.provisionalText)
            botStates[bot.id]?.draft.applyPartial(accepted.provisionalText)
        }
        commandRevision = !manual && accepted.provisionalText.isEmpty ? botStates[bot.id]?.draft.revision : nil
        speechEpoch &+= 1
        cancelGatekeeper()
        cancelGraceTimer()
        reserveListening(for: bot)
        if !manual {
            schedulePatientHoldingTimerIfNeeded(for: bot)
            schedulePauseEvaluationTimer(for: bot)
        }
    }

    // MARK: - Scribe Events (Draft-Safe + Bounded Reconnect!)

    private func handleScribeEvent(_ event: ScribeEvent, generation: UInt64) async {
        switch event {
        case .partial(let text): VoiceDiagnostics.record("partial", "\(generation) \(text)")
        case .committed(let text): VoiceDiagnostics.record("committed", "\(generation) \(text)")
        case .disconnected: VoiceDiagnostics.record("scribe.disconnect")
        case .connected: VoiceDiagnostics.record("scribe.connected", String(generation))
        default: break
        }
        guard generation == scribeGeneration,
              let bot = activeBotProfile(),
              activeScribe != nil, phase.isSessionActive, !isPausedPhase else {
            return
        }

        switch event {
        case .connected:
            scribeReconnectAttempts = 0

        case .partial(let text), .committed(let text):
            if !finalizing, !afterBargeIn, let classifier = playbackClassifier as? any DictationClassifier,
               botStates[bot.id]?.draft.isEmpty == true {
                if case .committed = event {
                    scribeCommitSequence &+= 1
                    resumePendingCommitWaiter()
                    guard candidate.applyCommitted(text) else { return }
                } else if !candidate.applyPartial(text) { return }
                // Clear a check failure when the transcript changes.
                if candidateFailure {
                    candidateFailure = false
                    if activeError == Self.intentError { activeError = nil }
                    publishState()
                }
                if candidate.isEmpty { resetCandidate(); publishState(); playPendingIfReady(for: bot); return }
                holdCandidate(for: bot)
                publishState()
                if isRadioAnswer(candidate.fullText, to: bot) {
                    revealCandidate(bot, manual: false)
                } else if case .committed = event, VoiceCommand.parse(candidate.fullText, bots: bots) != nil ||
                    VoiceCommand.draftControl(candidate.fullText, bots: bots) != nil {
                    revealCandidate(bot, manual: false)
                } else {
                    checkCandidate(classifier, bot: bot)
                }
                return
            }
            // Scribe partials have no confidence score. Ignore only an isolated
            // provisional backchannel while waiting. Any expansion or final wins.
            if !finalizing, case .partial = event, let state = botStates[bot.id],
               state.presentedQuestion == nil, state.draft.isEmpty, state.pendingDispatch == nil, state.isBusy || preparingReply != nil,
               ["yes", "okay", "ok", "да", "ага", "окей"].contains(PlaybackIntentProbe.normalize(text)) {
                return
            }
            let oldPreview = botStates[bot.id].map { $0.caption.display($0.visibleDraft) }
            if !finalizing, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                rememberEchoRisk(for: bot)
            }
            let changed: Bool
            if case .committed = event {
                scribeCommitSequence &+= 1
                changed = botStates[bot.id]?.draft.applyCommitted(text) ?? false
                if changed { botStates[bot.id]?.caption.reset() }
                resumePendingCommitWaiter()
            } else {
                botStates[bot.id]?.caption.update(text)
                changed = botStates[bot.id]?.draft.applyPartial(text) ?? false
            }
            guard changed else {
                if let state = botStates[bot.id], oldPreview != state.caption.display(state.visibleDraft) { publishState() }
                return
            }
            commandRevision = nil
            if !finalizing, case .committed = event {
                commandRevision = botStates[bot.id]?.draft.revision
            }
            if !finalizing {
                speechEpoch &+= 1
                cancelGatekeeper()
                cancelGraceTimer()
                let hasDraft = !(botStates[bot.id]?.visibleDraft.isEmpty ?? true)
                if hasDraft {
                    reserveListening(for: bot)
                    schedulePatientHoldingTimerIfNeeded(for: bot)
                    schedulePauseEvaluationTimer(for: bot)
                } else {
                    followUpStarted = false
                    echoCandidate = nil
                    echoEligible = false
                    botStates[bot.id]?.mixedSpeech = false
                    if let pending = botStates[bot.id]?.pendingDispatch, pending.inFlight {
                        cancelIdleCutoffTimer()
                        phase = .listening(hasDraft: false)
                        startSlowWaitCues(for: bot, runKey: pending.messageId)
                    } else if let run = botStates[bot.id]?.primaryActiveRun {
                        cancelIdleCutoffTimer()
                        restorePhaseForActiveRun(run, bot: bot)
                    } else {
                        phase = .listening(hasDraft: false)
                        scheduleIdleCutoff(for: bot)
                    }
                    playPendingIfReady(for: bot)
                }
            }
            publishState()

        case .turnProbability(let probability):
            lastTurnProbability = probability

        case .disconnected(let reason):
            if reason == ScribeLiveSession.handshakeOverflow { activeError = reason }
            // Socket drop NEVER wipes or dispatches the draft!
            scribeCommitSequence &+= 1
            resumePendingCommitWaiter()
            botStates[bot.id]?.draft.preserveProvisionalOnDisconnect()
            botStates[bot.id]?.caption.reset()

            // If we're already committing/sending, let the dispatch flow finish cleanly.
            guard !finalizing else {
                publishState()
                return
            }

            // Immediately cancel any in-flight gatekeeper evaluation or send grace timer so a
            // Scribe disconnect during `.grace` NEVER dispatches an unfinished draft.
            speechEpoch &+= 1
            cancelGatekeeper()
            cancelGraceTimer()
            if case .grace = phase {
                let hasDraft = !(botStates[bot.id]?.visibleDraft.isEmpty ?? true)
                phase = .listening(hasDraft: hasDraft)
            }
            publishState()

            if (botStates[bot.id]?.primaryActiveRun != nil || preparingReply != nil),
               botStates[bot.id]?.visibleDraft.isEmpty == true, scribeReconnectAttempts > 0 {
                // The run and mic outlive a transient speech socket outage.
                // Buffer input on the new route while waiting to connect.
                scribeReconnectAttempts = min(scribeReconnectAttempts + 1, 4)
                rotateRecognizer(retryDelay: Double(1 << (scribeReconnectAttempts - 2)))
                publishState()
            } else if scribeReconnectAttempts < config.maxScribeReconnectAttempts {
                scribeReconnectAttempts += 1
                rotateRecognizer()
                publishState()
            } else {
                cancelScribeRecoveryTask()
                scribeRecoveryTask = Task { [weak self] in
                    guard let self, await self.scribeGeneration == generation, !Task.isCancelled else { return }
                    await self.failListeningIntoPaused(for: bot, errorMessage: reason ?? "Speech recognition disconnected.")
                }
            }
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

        let deadline = clock.now.addingTimeInterval(config.sendGraceDuration)
        let botId = bot.id
        graceTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.clock.sleep(for: max(0, deadline.timeIntervalSince(self.clock.now)))
                await self.handleGraceTimerFired(botId: botId, expectedRevision: expectedRevision)
            } catch {
                // Cancelled by speech onset or immediate tap.
            }
        }
    }

    private func handleGraceTimerFired(botId: String, expectedRevision: UInt64) async {
        // Clear self-reference BEFORE dispatching so `cancelGraceTimer()` never self-cancels this task!
        guard !Task.isCancelled else { return }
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

    // Only the store owns the bytes. A single worker dispatches the first
    // unacknowledged photo in each chat, even when that chat isn't selected.
    private let photoOutbox: PhotoOutbox
    private let photoScope: String?
    private let reportPhotoError: @MainActor @Sendable (String) -> Void
    private var photoTask: Task<Void, Never>?
    private var photoWake: Task<Void, Never>?
    private var photoAuthPaused = false
    private var deliveryPathMonitor: NWPathMonitor?
    private var deliveryPathGeneration = 0
    private var pathWasDown = false
    private var photoRevision = 0
    private var photoEdits = Set<String>()
    private var reviewedPhotos = Set<String>()
    private var photoAttempts = [String: Int]()
    private var photoBackoff = [String: Date]()

    public func sendPhoto(jpeg: Data, botID: String, routeID: String?) async throws {
        guard let photoScope, transport is any PhotoMessageTransport, hasStartedT3Observer,
              let routeID, !routeID.isEmpty, bots.contains(where: { $0.id == botID && $0.routeId == routeID })
        else { throw PhotoSendError.unavailable }
        let item = try await photoOutbox.enqueue(scope: photoScope, botID: botID, threadID: routeID,
                                                 jpeg: jpeg, createdAt: clock.now)
        guard hasStartedT3Observer else { return }
        if botStates[botID]?.photos.contains(where: { $0.messageID == item.messageID }) == false,
           botStates[botID]?.acceptedUserMessageIds.contains(item.messageID) == false {
            botStates[botID]?.photos.append(item)
            publishState()
        }
        resumePhotos()
    }

    public func photoJPEG(id: String) async -> Data? {
        guard let bot = activeBotProfile(), let state = botStates[bot.id],
              let item = state.photos.first(where: { $0.messageID == id }),
              item.scope == photoScope, item.threadID == bot.routeId, !state.sentPhotos.contains(id)
        else { return nil }
        let bytes = try? await photoOutbox.jpeg(for: item)
        guard activeBotProfile() == bot, botStates[bot.id]?.photos.contains(item) == true,
              botStates[bot.id]?.sentPhotos.contains(id) == false else { return nil }
        return bytes
    }

    private func reportUpload(_ fraction: Double, botID: String, attempt: UUID) {
        guard let state = botStates[botID], state.uploadAttempt == attempt, fraction.isFinite,
              fraction > state.uploadedFraction else { return }
        botStates[botID]?.uploadedFraction = min(0.95, fraction)
        if botID == activeBotId { publishState() }
    }

    public func retryPhoto(id: String) async { await editPhoto(id, discard: false) }
    public func discardPhoto(id: String) async { await editPhoto(id, discard: true) }

    private func editPhoto(_ id: String, discard: Bool) async {
        guard let bot = activeBotProfile(), let state = botStates[bot.id],
              let item = state.photos.first(where: { $0.messageID == id }),
              state.sendingPhoto != id, !state.acceptedUserMessageIds.contains(id),
              discard || item.failed, photoEdits.insert(id).inserted else { return }
        photoRevision += 1
        defer { photoEdits.remove(id); resumePhotos() }
        do {
            if discard {
                try await photoOutbox.remove(item)
                botStates[bot.id]?.photos.removeAll { $0.messageID == id }
                publishState()
            } else {
                guard bot.routeId == item.threadID else {
                    await reportPhotoError("The recipient changed. Discard the photo and choose it again.")
                    return
                }
                try await photoOutbox.setFailed(false, for: item)
                reviewedPhotos.insert(id)
                photoAttempts[id] = nil
            }
        } catch { await reportPhotoError("Couldn’t update the saved photo. Try again.") }
    }

    // An offline phone can stay that way for hours. Wait for a path event
    // instead of consuming the retry budget while the network is down.
    private func watchDeliveryConnection() {
        guard deliveryPathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        deliveryPathMonitor = monitor
        let generation = deliveryPathGeneration
        monitor.pathUpdateHandler = { [weak self] path in
            Task { await self?.connectionChanged(generation: generation, available: path.status == .satisfied) }
        }
        monitor.start(queue: DispatchQueue(label: "mobile.delivery.connection"))
    }

    private func connectionChanged(generation: Int, available: Bool) {
        guard generation == deliveryPathGeneration else { return }
        guard available else { pathWasDown = true; return }
        let recovered = pathWasDown
        stopDeliveryConnectionWatch()
        if recovered { resumeVoiceOutbox(reconnected: true) }
        // Keep the jitter delay if a path exists but this server isn't reachable.
        resumePhotos()
    }

    private func stopDeliveryConnectionWatch() {
        pathWasDown = false
        deliveryPathGeneration &+= 1
        deliveryPathMonitor?.cancel()
        deliveryPathMonitor = nil
    }

    private func stopPhotos() {
        stopDeliveryConnectionWatch()
        photoTask?.cancel()
        photoTask = nil
        photoWake?.cancel()
        photoWake = nil
    }

    public func resumePhotos(reconnected: Bool = false) {
        guard hasStartedT3Observer, photoScope != nil else { return }
        if reconnected {
            stopDeliveryConnectionWatch()
            photoBackoff.removeAll()
        }
        photoRevision += 1
        photoWake?.cancel()
        photoWake = nil
        guard photoTask == nil else { return }
        photoTask = Task { [weak self] in await self?.drainPhotos() }
    }

    private func drainPhotos() async {
        defer { if !Task.isCancelled { photoTask = nil } }
        guard let photoScope, let sender = transport as? any PhotoMessageTransport else { return }
        do {
            while !Task.isCancelled {
                let revision = photoRevision
                let items = try await photoOutbox.items(scope: photoScope)
                guard !Task.isCancelled else { return }
                if revision != photoRevision { continue }
                for bot in bots {
                    botStates[bot.id]?.photos = items.filter { $0.botID == bot.id }
                }
                publishState()
                var seen = Set<String>()
                var wake: Date?
                var changed = false
                var waitingForPath = false
                for item in items where seen.insert(item.botID).inserted {
                    let id = item.messageID
                    guard !photoEdits.contains(id), let bot = bots.first(where: { $0.id == item.botID }) else { continue }
                    if botStates[bot.id]?.acceptedUserMessageIds.contains(id) == true {
                        try await photoOutbox.remove(item)
                    } else if item.failed {
                        continue
                    } else if bot.routeId != item.threadID ||
                                (clock.now.timeIntervalSince(item.createdAt) > 86400 && !reviewedPhotos.contains(id)) {
                        try await photoOutbox.setFailed(true, for: item)
                        await reportPhotoError("A saved photo needs review before sending.")
                    } else if photoAuthPaused {
                        continue
                    } else if deliveryPathMonitor != nil {
                        waitingForPath = true
                        continue
                    } else if let deadline = [photoBackoff[id], item.retryAfter].compactMap({ $0 }).max(), deadline > clock.now {
                        wake = min(wake ?? deadline, deadline)
                        continue
                    } else {
                        let attempt = UUID()
                        botStates[bot.id]?.uploadAttempt = attempt
                        botStates[bot.id]?.uploadedFraction = 0
                        botStates[bot.id]?.sendingPhoto = id
                        botStates[bot.id]?.phoneMessages.insert(id)
                        publishState()
                        defer {
                            if botStates[bot.id]?.sendingPhoto == id {
                                botStates[bot.id]?.uploadAttempt = nil
                                botStates[bot.id]?.sendingPhoto = nil
                                releaseBufferedHistory(for: bot)
                                publishState()
                            }
                        }
                        try await uploadPhoto(item, bot: bot, sender: sender, attempt: attempt)
                    }
                    changed = true
                    break
                }
                if changed { continue }
                if !waitingForPath, deliveryPathMonitor != nil,
                   !botStates.values.contains(where: { $0.outbox.contains { $0.failure == nil } }) {
                    stopDeliveryConnectionWatch()
                }
                if let wake {
                    let delay = wake.timeIntervalSince(clock.now)
                    photoWake = Task { [weak self, clock] in
                        do { try await clock.sleep(for: delay) } catch { return }
                        if !Task.isCancelled { await self?.resumePhotos() }
                    }
                }
                return
            }
        } catch {
            if !Task.isCancelled { await reportPhotoError("Couldn’t access saved photos. Reopen the app to retry.") }
        }
    }

    private func uploadPhoto(_ item: PhotoOutbox.Item, bot: BotProfile, sender: any PhotoMessageTransport, attempt: UUID) async throws {
        let id = item.messageID
        do {
            let jpeg = try await photoOutbox.jpeg(for: item)
            try Task.checkCancellation()
            guard bots.contains(where: { $0.id == bot.id && $0.routeId == item.threadID }),
                  !photoAuthPaused else { return }
            let receipt = try await sender.dispatchPhoto(threadId: bot.threadId, routeID: item.threadID,
                text: item.wrappedText, commandId: item.commandID, messageId: id, jpeg: jpeg) { [weak self] fraction in
                    Task { await self?.reportUpload(fraction, botID: bot.id, attempt: attempt) }
                }
            try Task.checkCancellation()
            if var current = botStates[bot.id], current.sendingPhoto == id {
                current.reconcileAcceptedUserMessage(id, botId: bot.id, at: clock.now, queue: &pendingUpdates)
                if let canonical = receipt.userMessageId { current.attachReceipt(canonical, to: id) }
                if let run = receipt.runId, !current.settledUserMessageIds.contains(id), !current.settledRunIDs.contains(run),
                   current.existingRun(runId: run, userMessageId: id) == nil {
                    current.upsertRun(.working(runId: run, userMessageId: id, startedAt: item.createdAt))
                }
                botStates[bot.id] = current
            }
        } catch {
            try Task.checkCancellation()
            if botStates[bot.id]?.acceptedUserMessageIds.contains(id) != true {
                try await handlePhotoFailure(error, item: item)
                return
            }
        }
        photoBackoff[id] = nil
        photoAttempts[id] = nil
        reviewedPhotos.remove(id)
        try await photoOutbox.remove(item)
    }

    private func handlePhotoFailure(_ error: Error, item: PhotoOutbox.Item) async throws {
        let http = error as? MessageHTTPFailure
        let code = (error as? URLError)?.code
        if http?.status == 401 || http?.status == 403 || code == .userAuthenticationRequired {
            photoAuthPaused = true
            await reportPhotoError("Reconnect your account to send saved photos.")
            return
        }
        let network: [URLError.Code] = [.notConnectedToInternet, .networkConnectionLost, .timedOut,
            .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed, .cannotParseResponse, .cancelled,
            .dataNotAllowed, .internationalRoamingOff, .callIsActive]
        let transient = http.map { $0.status == 408 || $0.status == 429 || (500...599).contains($0.status) }
            ?? (code.map(network.contains) ?? (error is DecodingError || error is CancellationError))
        let id = item.messageID
        let attempt = photoAttempts[id, default: 0]
        if let deadline = http?.retryAfter { try await photoOutbox.setRetryAfter(deadline, for: item) }
        if transient, attempt < (http?.rejected == true ? 2 : 5) {
            if code == .notConnectedToInternet { watchDeliveryConnection() }
            photoAttempts[id] = attempt + 1
            photoBackoff[id] = clock.now.addingTimeInterval(pow(2, Double(attempt)) * Double.random(in: 1...1.5))
        } else {
            try await photoOutbox.setFailed(true, for: item)
            await reportPhotoError("A photo couldn’t be delivered. Check its chat to retry or discard it.")
        }
    }

    // A send belongs to the destination, independently of the microphone session.
    // One outstanding request per chat preserves order across ambiguous failures.
    private var voiceTasks: [String: Task<Void, Never>] = [:]
    private var voiceWake: [String: Task<Void, Never>] = [:]
    private var voiceAttempts: [String: Int] = [:]
    private var voiceAuthPaused = false
    private var voiceCueSessions: [String: UInt64] = [:]

    private func voiceCue(_ sound: AudioEarcon, bot: BotProfile, generation: UInt64?, mute: Bool = false) {
        guard let generation else { return }
        Task { [weak self] in
            await self?.playVoiceCue(sound, bot: bot, generation: generation, mute: mute)
        }
    }

    private func playVoiceCue(_ sound: AudioEarcon, bot: BotProfile, generation: UInt64, mute: Bool) async {
        guard sessionGeneration == generation, activeBotId == bot.id, !audioSuspendedByDisconnect,
              !isPausedPhase, activeScribe != nil || (isPlayMode && foreground) else { return }
        await audioCues.playEarcon(sound)
        if mute, sessionGeneration == generation, isPlayMode, foreground { await audioCues.playEarcon(.micOff) }
    }


    public func retryVoiceMessage(id: String) {
        guard let bot = activeBotProfile(), let draftStore, !voiceAuthPaused,
              var state = botStates[bot.id], let index = state.outbox.firstIndex(where: { $0.messageId == id }),
              state.outbox[index].failure != nil, state.outbox[index].retryable == true,
              state.outbox[index].routeId == bot.routeId, !state.outbox[index].routeId.isEmpty else { return }
        state.outbox[index].failure = nil
        state.outbox[index].retryable = nil
        state.outbox[index].rejectionCount = nil
        do {
            try draftStore.saveOutbox(state.outbox, for: bot)
            state.outboxDirty = false
            botStates[bot.id] = state
            voiceWake.removeValue(forKey: bot.id)?.cancel()
            resumeVoiceOutbox()
        } catch {
            activeError = "Couldn’t save the retry. Try again."
        }
        publishState()
    }

    private var finalizingVoice: (bot: BotProfile, messageID: String)?

    // Stop, pause and chat changes fence off the recognizer immediately. Freeze
    // the last available words before tearing it down, even inside final commit.
    private func finishInterruptedSend() {
        guard let intent = finalizingVoice, let draftStore else { return }
        finalizingVoice = nil
        guard let state = botStates[intent.bot.id], !state.draft.isEmpty else { return }
        let text = state.draft.fullText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let pending = reserveVoice(state, draftText: text, messageId: intent.messageID)
        enqueueVoice(pending, for: intent.bot, store: draftStore, interrupted: true)
    }

    private func enqueueVoice(_ pending: PendingDispatch, for bot: BotProfile, store: VoiceDraftStore,
                              interrupted: Bool = false) {
        guard var state = botStates[bot.id] else { return }
        let generation = interrupted ? nil : sessionGeneration
        guard let route = bot.routeId, !route.isEmpty, transport is any RoutedVoiceTransport else {
            voiceCue(.error, bot: bot, generation: generation)
            activeError = "Can’t verify this chat. Refresh the bot list before sending."
            publishState()
            return
        }
        let item = VoiceOutboxItem(commandId: pending.commandId, messageId: pending.messageId,
                                   text: pending.text, wrappedText: pending.wrappedText,
                                   routeId: route, createdAt: clock.now)
        state.outbox.append(item)
        do {
            guard savedDrafts[bot.id] != nil else { throw CocoaError(.fileReadUnknown) }
            try store.saveOutbox(state.outbox, for: bot, clearingDraft: true)
        } catch {
            voiceCue(.error, bot: bot, generation: generation)
            activeError = "Couldn’t save the message. Keep the app open and try sending again."
            publishState()
            return
        }
        savedDrafts[bot.id] = ""
        savedRequestIDs[bot.id] = nil
        state.outboxDirty = false
        state.draft.clear()
        state.draftRequestID = nil
        state.unheard = nil
        state.mixedSpeech = false
        state.caption.reset()
        botStates[bot.id] = state
        if !interrupted {
            linkRequest = (item.messageId, sessionGeneration)
            voiceCueSessions[item.messageId] = generation
            voiceCue(.sent, bot: bot, generation: generation, mute: isPlayMode)
        }
        replyPlayedAt[bot.id] = nil
        activeError = nil
        if !interrupted {
            statusBanner = isPlayMode ? "Mic off." : nil
            phase = isPlayMode ? .idle : .listening(hasDraft: false)
            if !isPlayMode { scheduleIdleCutoff(for: bot) }
        }
        voiceWake.removeValue(forKey: bot.id)?.cancel()
        VoiceDiagnostics.record("send", "\(bot.id) \(item.messageId) \(item.text)")
        publishState()
        resumeVoiceOutbox()
    }

    private func stopVoiceOutbox() {
        for task in voiceTasks.values { task.cancel() }
        for task in voiceWake.values { task.cancel() }
        voiceTasks.removeAll()
        voiceWake.removeAll()
    }

    private func resumeVoiceOutbox(reconnected: Bool = false) {
        guard hasStartedT3Observer, let sender = transport as? any RoutedVoiceTransport else { return }
        for bot in bots {
            if reconnected { voiceWake.removeValue(forKey: bot.id)?.cancel() }
            guard voiceTasks[bot.id] == nil, voiceWake[bot.id] == nil,
                  let item = botStates[bot.id]?.outbox.first(where: { $0.failure == nil }) else { continue }
            if let deadline = item.retryAfter, deadline > clock.now {
                wakeVoice(bot, at: deadline)
                continue
            }
            guard !voiceAuthPaused, !pathWasDown else { continue }
            voiceTasks[bot.id] = Task { [weak self] in
                await self?.sendVoice(item, for: bot, via: sender)
            }
        }
    }

    private func wakeVoice(_ bot: BotProfile, at deadline: Date) {
        voiceWake[bot.id] = Task { [weak self, clock] in
            do { try await clock.sleep(for: max(0, deadline.timeIntervalSince(clock.now))) } catch { return }
            await self?.retryVoice(bot)
        }
    }

    private func retryVoice(_ bot: BotProfile) {
        guard !Task.isCancelled else { return }
        voiceWake[bot.id] = nil
        resumeVoiceOutbox()
    }

    private func sendVoice(_ item: VoiceOutboxItem, for bot: BotProfile, via sender: any RoutedVoiceTransport) async {
        let id = item.messageId
        defer {
            if !Task.isCancelled {
                voiceTasks[bot.id] = nil
                if botStates[bot.id]?.sendingVoiceID == id { botStates[bot.id]?.sendingVoiceID = nil }
                if slowWaitRunKey == id, botStates[bot.id]?.primaryActiveRun?.userMessageId != id {
                    cancelSlowWaitTimer()
                }
                if botStates[bot.id]?.outbox.contains(where: { $0.messageId == id && $0.failure == nil }) != true {
                    voiceAttempts[id] = nil
                    voiceCueSessions[id] = nil
                }
                publishState()
                releaseBufferedHistory(for: bot)
                resumeVoiceOutbox()
            }
        }
        guard !Task.isCancelled, let index = botStates[bot.id]?.outbox.firstIndex(of: item) else { return }
        guard !item.routeId.isEmpty, bots.contains(where: { $0.id == bot.id && $0.routeId == item.routeId }) else {
            voiceCue(.error, bot: bot, generation: voiceCueSessions[id])
            botStates[bot.id]?.outbox[index].failure = "The chat destination changed."
            botStates[bot.id]?.outboxDirty = true
            return
        }
        botStates[bot.id]?.sendingVoiceID = id
        if voiceCueSessions[id] == sessionGeneration, activeBotId == bot.id, !followUpStarted,
           botStates[bot.id]?.draft.isEmpty == true, activeScribe != nil || isPlayMode {
            startSlowWaitCues(for: bot, runKey: id)
        }
        botStates[bot.id]?.phoneMessages.insert(id)
        publishState()
        do {
            let result = try await sender.dispatchVoice(item, threadId: bot.threadId)
            guard !Task.isCancelled, var state = botStates[bot.id],
                  state.outbox.contains(item) || state.acceptedUserMessageIds.contains(id) else { return }
            state.reconcileAcceptedUserMessage(id, botId: bot.id, at: item.createdAt,
                                               supersedesRuns: result.runId != nil, queue: &pendingUpdates)
            if let canonical = result.userMessageId { state.attachReceipt(canonical, to: id) }
            if let run = result.runId, !state.settledUserMessageIds.contains(id), !state.settledRunIDs.contains(run),
               state.existingRun(runId: run, userMessageId: id) == nil {
                state.upsertRun(.working(runId: run, userMessageId: id, startedAt: clock.now))
            }
            botStates[bot.id] = state
            if voiceCueSessions[id] == sessionGeneration, activeBotId == bot.id,
               activeScribe != nil || (isPlayMode && foreground),
               !audioSuspendedByDisconnect, !isPausedPhase, !isCurrentlySpeaking, !followUpStarted,
               state.draft.isEmpty, !state.isCommittingOrDispatching, let run = state.primaryActiveRun {
                restorePhaseForActiveRun(run, bot: bot)
            }
        } catch {
            guard !Task.isCancelled, let index = botStates[bot.id]?.outbox.firstIndex(of: item) else { return }
            let http = error as? MessageHTTPFailure
            VoiceDiagnostics.record("dispatch.error", "\(id) \(http?.status ?? (error as NSError).code)")
            let attempt = voiceAttempts[id, default: 0] + 1
            voiceAttempts[id] = attempt
            let rejected = http?.rejected == true ? min(3, (item.rejectionCount ?? 0) + 1) : 0
            if item.retryAfter != http?.retryAfter || rejected != (item.rejectionCount ?? 0) {
                botStates[bot.id]?.outbox[index].retryAfter = http?.retryAfter
                botStates[bot.id]?.outbox[index].rejectionCount = rejected
                botStates[bot.id]?.outboxDirty = true
            }
            if attempt == 1 || rejected >= 3 || http?.transient == false {
                voiceCue(.error, bot: bot, generation: voiceCueSessions[id])
            }
            if http?.status == 401 || http?.status == 403 || (error as? URLError)?.code == .userAuthenticationRequired {
                voiceAuthPaused = true
                activeError = "Reconnect your account to send saved messages."
                return
            }
            if rejected >= 3 {
                botStates[bot.id]?.outbox[index].failure = "Check the chat before sending a new copy."
                botStates[bot.id]?.outbox[index].retryable = true
                botStates[bot.id]?.outboxDirty = true
                return
            }
            if let http, !http.transient {
                botStates[bot.id]?.outbox[index].failure = http.status == 409
                    ? "The destination or message changed." : "Server rejected the message (HTTP \(http.status))."
                botStates[bot.id]?.outboxDirty = true
                return
            }
            if (error as? URLError)?.code == .notConnectedToInternet { watchDeliveryConnection() }
            let delay = min(60, pow(2.0, Double(min(attempt, 6))))
            wakeVoice(bot, at: max(clock.now.addingTimeInterval(delay), http?.retryAfter ?? .distantPast))
        }
    }

    private func reserveVoice(_ currentState: PerBotState, draftText: String, messageId: String) -> PendingDispatch {
        var context: [String] = []
        if let note = currentState.unheard {
            context.append(note)
        } else if currentState.isBusy || !currentState.pendingRepliesToSpeak.isEmpty {
            context.append("The user has not heard the previous answer.")
        }
        if currentState.mixedSpeech {
            context.append("The transcript may include speaker echo. Ignore echoed fragments of your previous answer.")
        }
        let prefix = context.isEmpty ? "" : "<voice_context>\(context.joined(separator: " "))</voice_context>\n"
        return PendingDispatch(
            commandId: "cmd-\(UUID().uuidString.lowercased())",
            messageId: messageId,
            text: draftText,
            wrappedText: VoicePromptBuilder.wrapUserMessage(prefix + draftText),
            expectedRevision: currentState.draft.revision,
            committedSegmentCount: currentState.draft.committedSegments.count,
            inFlight: true
        )
    }

    private func dispatchActiveDraft(enterPlay: Bool = false, alreadyCommitted: Bool = false) async {
        guard let bot = activeBotProfile() else { return }
        let dispatchSessionGeneration = sessionGeneration

        // Synchronous per-bot reservation guard BEFORE any `await`: prevents rapid double-taps!
        guard botStates[bot.id]?.isCommittingOrDispatching != true,
              botStates[bot.id]?.pendingDispatch?.inFlight != true else {
            return
        }
        guard let draft = botStates[bot.id]?.draft, !draft.isEmpty else { return }
        let answerID = botStates[bot.id]?.draftRequestID ?? botStates[bot.id]?.presentedQuestion?.requestId
        let retry = botStates[bot.id]?.pendingDispatch
        let messageId = retry?.messageId ?? "msg-\(UUID().uuidString.lowercased())"
        botStates[bot.id]?.dispatchingMessageID = messageId
        startSlowWaitCues(for: bot, runKey: messageId)
        if retry == nil, draftStore == nil || answerID != nil {
            // Audio playback must never delay the capture handoff or dispatch.
            Task { [audioCues] in
                await audioCues.playEarcon(.sent)
                if enterPlay { await audioCues.playEarcon(.micOff) }
            }
        }
        var reservationMessageId: String?
        var dispatchAccepted = false
        var acknowledgedRun = messageId
        var canonicalUser: String?
        defer {
            if botStates[bot.id]?.dispatchingMessageID == messageId {
                botStates[bot.id]?.dispatchingMessageID = nil
            }
            updateQuestionTimer()
            if !dispatchAccepted, slowWaitRunKey == messageId { cancelSlowWaitTimer() }
            if !dispatchAccepted,
               let msgId = reservationMessageId,
               botStates[bot.id]?.pendingDispatch?.messageId == msgId {
                botStates[bot.id]?.pendingDispatch?.inFlight = false
            }
            releaseBufferedHistory(for: bot)
            // A working event can confirm the send before a lost ACK or an
            // early terminal callback. Those paths bypass the normal ACK drain.
            if dispatchAccepted, sessionGeneration == dispatchSessionGeneration,
               pendingUpdates.contains(where: { $0.queueKind == .acceptedUpdate }) {
                playPendingIfReady(for: bot)
            }
        }

        speechEpoch &+= 1
        cancelGatekeeper()
        cancelIdleCutoffTimer()
        cancelPatientHoldingTimer()
        cancelGraceTimer()

        followUpStarted = false
        cancelOnset()
        cancelPreparation()
        clearAfterBargeIn()
        cancelPauseEvaluationTimer()
        if draftStore != nil, answerID == nil { finalizingVoice = (bot, messageId) }
        if alreadyCommitted {
            isPlayMode = true
            if activeScribe != nil { await stopListeningPipeline(preserveProvisional: false) }
        } else if botStates[bot.id]?.pendingDispatch == nil {
            let finalizationStart = ContinuousClock.now
            await finishTurn(enterPlay: enterPlay)
            VoiceDiagnostics.record("send.finalize", "\(bot.id) \(finalizationStart.duration(to: .now))")
        }

        // A deliberate discard cancels the intent. Another interruption may
        // already have queued it or started a different send while we waited.
        let durable = draftStore != nil && answerID == nil
        guard !durable || finalizingVoice?.messageID == messageId else { return }
        guard sessionGeneration == dispatchSessionGeneration,
              !audioSuspendedByDisconnect, !isPausedPhase, !isOfflinePhase,
              urgentAlertReturnTarget == nil, activeBotId == bot.id,
              phase.isSessionActive, activeScribe != nil || isPlayMode else {
            if durable { finishInterruptedSend() }
            return
        }
        if durable { finalizingVoice = nil }

        if botStates[bot.id]?.pendingDispatch == nil {
            botStates[bot.id]?.draft.preserveProvisionalOnDisconnect()
            botStates[bot.id]?.caption.reset()
        }
        guard let currentState = botStates[bot.id] else { return }
        let draftText = currentState.draft.fullText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !draftText.isEmpty else {
            cancelSlowWaitTimer()
            phase = .listening(hasDraft: false)
            statusBanner = "Nothing to send. Listening."
            scheduleIdleCutoff(for: bot)
            publishState()
            await audioCues.playEarcon(.error)
            return
        }

        if let answerID {
            await submitAnswer(answerID, draft: currentState.draft, text: draftText, bot: bot,
                               generation: dispatchSessionGeneration, messageID: messageId)
            return
        }

        // Reuse the SAME (commandId, messageId) across retries of the same draft text!
        let reservation: PendingDispatch
        if var existing = currentState.pendingDispatch {
            existing.inFlight = true
            reservation = existing
        } else {
            reservation = reserveVoice(currentState, draftText: draftText, messageId: messageId)
        }
        if let draftStore {
            enqueueVoice(reservation, for: bot, store: draftStore)
            return
        }
        linkRequest = (reservation.messageId, sessionGeneration)
        reservationMessageId = reservation.messageId
        botStates[bot.id]?.pendingDispatch = reservation
        if isPlayMode {
            statusBanner = "Mic off. Sending…"
            publishState()
        } else if activeScribe != nil {
            phase = .listening(hasDraft: !(botStates[bot.id]?.visibleDraft.isEmpty ?? true))
            publishState()
        }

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

        do {
            replyPlayedAt[bot.id] = nil
            VoiceDiagnostics.record("send", "\(bot.id) \(reservation.messageId) \(reservation.text)")
            botStates[bot.id]?.phoneMessages.insert(reservation.messageId)
            let result = try await transport.dispatchUserMessage(
                threadId: bot.threadId,
                text: reservation.wrappedText,
                commandId: reservation.commandId,
                messageId: reservation.messageId
            )
            canonicalUser = result.userMessageId
            if let run = result.runId { acknowledgedRun = run }
            dispatchAccepted = true
        } catch {
            VoiceDiagnostics.record("dispatch.error", "\(reservation.messageId) \((error as NSError).code)")
            // If T3 already emitted an event referencing `reservation.messageId`, the turn was accepted
            // even though the dispatch ACK was lost. Do NOT leave the draft stuck or enter offline!
            if botStates[bot.id]?.acceptedUserMessageIds.contains(reservation.messageId) == true {
                dispatchAccepted = true
                if sessionGeneration == dispatchSessionGeneration, activeBotId == bot.id,
                   !followUpStarted, !isPausedPhase, !isCurrentlySpeaking, phase.isSessionActive,
                   let run = botStates[bot.id]?.primaryActiveRun {
                    if isPlayMode { statusBanner = "Mic off." }
                    restorePhaseForActiveRun(run, bot: bot)
                }
                publishState()
                return
            }

            // Preserve draft and exact reservation IDs on genuine dispatch failure.
            if slowWaitRunKey == messageId { cancelSlowWaitTimer() }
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

        guard bots.contains(where: { $0.id == bot.id && $0.threadId == bot.threadId }) else { return }
        let startedAt = clock.now
        var state = botStates[bot.id] ?? PerBotState()
        state.reconcileAcceptedUserMessage(reservation.messageId, botId: bot.id, at: startedAt, queue: &pendingUpdates)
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

        if let canonicalUser { state.attachReceipt(canonicalUser, to: reservation.messageId) }
        let alreadySettled = state.settledUserMessageIds.contains(reservation.messageId)

        // Only add placeholder working run if T3 events haven't already registered or settled this messageId.
        if !alreadySettled,
           state.existingRun(runId: acknowledgedRun, userMessageId: reservation.messageId) == nil {
            state.upsertRun(.working(
                runId: acknowledgedRun,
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

        activeError = nil
        statusBanner = isPlayMode ? "Mic off." : nil

        // If the turn already completed/failed before the ACK arrived, preserve whatever foreground
        // phase the completion/failure handler already transitioned into (e.g. `.speaking` or `.listening`).
        if isPausedPhase || isCurrentlySpeaking || audioSuspendedByDisconnect { return }
        if followUpStarted || !state.draft.isEmpty {
            phase = .listening(hasDraft: !state.draft.isEmpty)
            scheduleIdleCutoff(for: bot)
            if !state.draft.isEmpty { schedulePauseEvaluationTimer(for: bot) }
            publishState()
            return
        }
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

        playPendingIfReady(for: bot)
        if case .working = phase, slowWaitTask == nil {
            startSlowWaitCues(for: bot, runKey: messageId)
        }
    }

    // MARK: - T3 Run Event Handling & Bounded Reconnect

    // Ownership can become known between snapshots. Release unrelated rows
    // as soon as the dispatch or a run event resolves the ambiguity.
    private func releaseBufferedHistory(for bot: BotProfile) {
        guard activeBotId == bot.id, foreground, !audioSuspendedByDisconnect,
              isPlayMode || activeScribe != nil || (isCurrentlySpeaking && !micOffReplay),
              var state = botStates[bot.id], !state.bufferedIDs.isEmpty else { return }
        queueHistory(state: &state)
        botStates[bot.id] = state
        playPendingIfReady(for: bot)
    }

    private func playOtherChatCue() async {
        await audioCues.playEarcon(.otherChatReply)
        if isPlayMode, !isCurrentlySpeaking { await audioIO.deactivateSession() }
    }

    private func markOffscreenReply(_ bot: BotProfile, owner: String?, state: inout PerBotState) -> Bool {
        guard bot.id != activeBotId, let owner,
              state.phoneMessages.contains(owner) else { return false }
        state.hasUnreadReply = true
        guard !state.signaledReply else { return false }
        state.signaledReply = true
        return !audioSuspendedByDisconnect && !isPausedPhase && !isOfflinePhase &&
            (activeScribe != nil || (isPlayMode && foreground))
    }

    private func handleT3Event(_ event: T3RunEvent) async {
        switch event {
        case .queued(let threadId, let runId, let eventMessageId, let position, _):
            guard let bot = bot(forThreadId: threadId) else { return }
            defer { releaseBufferedHistory(for: bot) }
            let userMessageId = eventMessageId ?? botStates[bot.id]?.activeRuns[runId]?.userMessageId
            let startedAt = clock.now
            var state = botStates[bot.id] ?? PerBotState()
            guard !state.settledRunIDs.contains(runId),
                  userMessageId.map(state.settledUserMessageIds.contains) != true else { return }
            state.reconcileAcceptedUserMessage(userMessageId, botId: bot.id, at: startedAt, queue: &pendingUpdates)
            state.upsertRun(.queued(
                runId: runId,
                userMessageId: userMessageId,
                position: position,
                startedAt: startedAt
            ))

            if bot.id == activeBotId {
                if !state.isOtherDispatch(userMessageId), let primary = state.primaryActiveRun, case .queued(let primaryId, _, let pos, let start) = primary {
                    cancelSlowWaitTimer()
                    if (activeScribe != nil || isPlayMode) && !audioSuspendedByDisconnect && !phase.isListeningLike && !isCurrentlySpeaking {
                        phase = .queued(runId: primaryId, position: pos, startedAt: start)
                    }
                }
                botStates[bot.id] = state
                publishState()
            } else {
                botStates[bot.id] = state
                publishState()
            }

        case .working(let threadId, let runId, let eventMessageId):
            guard let bot = bot(forThreadId: threadId) else { return }
            defer { releaseBufferedHistory(for: bot) }
            let userMessageId = eventMessageId ?? botStates[bot.id]?.activeRuns[runId]?.userMessageId
            var state = botStates[bot.id] ?? PerBotState()
            guard !state.settledRunIDs.contains(runId),
                  userMessageId.map(state.settledUserMessageIds.contains) != true else { return }
            state.reconcileAcceptedUserMessage(userMessageId, botId: bot.id, at: clock.now, queue: &pendingUpdates)
            if let previous = state.activeRuns[runId]?.userMessageId,
               let userMessageId, previous != userMessageId,
               !state.obsoleteIDs.contains(userMessageId) {
                // A steer continues the existing run. Its new answer is still wanted.
                state.obsoleteIDs.remove(runId)
                state.settledUserMessageIds.insert(previous)
            }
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

            if bot.id == activeBotId, (activeScribe != nil || isPlayMode), !audioSuspendedByDisconnect, !phase.isListeningLike, !isCurrentlySpeaking {
                if let primary = state.primaryActiveRun, case .working(let activeId, _, let start) = primary {
                    phase = .working(runId: activeId, startedAt: start)
                    publishState()
                    if !alreadyTimingSameWork || slowWaitTask == nil {
                        startSlowWaitCues(for: bot, runKey: primary.userMessageId ?? activeId)
                    }
                } else {
                    publishState()
                }
            } else {
                publishState()
            }

        case .waitingForApproval(let threadId, let runId, let eventMessageId):
            guard let bot = bot(forThreadId: threadId) else { return }
            defer { releaseBufferedHistory(for: bot) }
            let userMessageId = eventMessageId ?? botStates[bot.id]?.activeRuns[runId]?.userMessageId
            var state = botStates[bot.id] ?? PerBotState()
            guard !state.settledRunIDs.contains(runId),
                  userMessageId.map(state.settledUserMessageIds.contains) != true else { return }
            state.reconcileAcceptedUserMessage(userMessageId, botId: bot.id, at: clock.now, queue: &pendingUpdates)
            state.upsertRun(.waitingForApproval(
                runId: runId,
                userMessageId: userMessageId
            ))
            botStates[bot.id] = state

            if bot.id == activeBotId {
                if state.isOtherDispatch(userMessageId) || state.obsoleteIDs.contains(runId) {
                    publishState()
                    return
                }
                // Stop slow-wait ticks immediately on approval wait!
                cancelSlowWaitTimer()
                if (activeScribe != nil || isPlayMode) && !audioSuspendedByDisconnect && !phase.isListeningLike && !isCurrentlySpeaking {
                    phase = .waitingForApproval(runId: runId)
                    publishState()
                } else {
                    publishState()
                }
            } else {
                publishState()
            }

        case .commentary(let threadId, let runId, let owner, let messageId, let text):
            guard let bot = bot(forThreadId: threadId), var state = botStates[bot.id],
                  state.activeRuns[runId]?.userMessageId == owner,
                  !state.settledRunIDs.contains(runId), !state.obsoleteIDs.contains(runId),
                  !state.obsoleteIDs.contains(owner) else { return }
            let id = "update-\(runId.utf8.count)-\(runId)-\(messageId)"
            guard state.handledIDs.insert(messageId).inserted else { return }
            state.bufferedIDs.remove(messageId)
            let split = VoiceTextSplitter.split(text)
            let turn = VoiceTurn(id: id, role: .assistant, botId: bot.id, fullText: split.full,
                                 spokenText: split.spoken, createdAt: clock.now, runId: runId, userMessageId: owner, canonicalMessageId: messageId)
            let existing = state.turns.first { $0.canonicalMessageId == messageId }
            if existing == nil { state.turns.append(turn) }
            if bot.id != activeBotId, state.phoneMessages.contains(owner), !state.silentIDs.contains(messageId) {
                state.hasUnreadReply = true
            }
            botStates[bot.id] = state
            VoiceDiagnostics.record("commentary", "\(bot.id) \(runId) \(messageId) \(text)")
            publishState()
            guard !state.silentIDs.contains(messageId), !awaitingOwners.contains(owner), activeBotId == bot.id else { return }
            guard canPlay || (!isPlayMode && !isPausedPhase && !audioSuspendedByDisconnect &&
                              (activeScribe != nil || isCurrentlySpeaking)) else { return }
            queueUpdate(existing ?? turn, state: state)
            playPendingIfReady(for: bot)

        case .completed(let threadId, let runId, let eventMessageId, let answerText, let openURL, let navigation, let messageId):
            guard let bot = bot(forThreadId: threadId) else { return }
            defer { releaseBufferedHistory(for: bot) }
            let userMessageId = eventMessageId ?? botStates[bot.id]?.activeRuns[runId]?.userMessageId
            VoiceDiagnostics.record("reply", "\(bot.id) \(runId) \(userMessageId ?? "-") \(answerText)")
            let split = VoiceTextSplitter.split(answerText)
            let existing = messageId.flatMap { id in botStates[bot.id]?.turns.first { $0.canonicalMessageId == id } }
            let turn = VoiceTurn(
                id: existing?.id ?? "reply-\(runId)",
                role: .assistant,
                botId: bot.id,
                fullText: split.full,
                spokenText: split.spoken,
                createdAt: clock.now,
                runId: runId,
                userMessageId: userMessageId, canonicalMessageId: messageId
            )

            var state = botStates[bot.id] ?? PerBotState()
            guard !state.settledRunIDs.contains(runId),
                  userMessageId.map(state.settledUserMessageIds.contains) != true else { return }
            state.reconcileAcceptedUserMessage(userMessageId, botId: bot.id, at: clock.now, queue: &pendingUpdates)
            state.settledRunIDs.insert(runId)
            if let userMessageId, !userMessageId.isEmpty {
                state.settledUserMessageIds.insert(userMessageId)
            }
            if existing == nil { state.turns.append(turn) }
            // Live history or Replay may have spoken the final during a lost-ACK retry.
            let alreadyPlayed = messageId.flatMap { state.spokenHistoryIDs.remove($0) } != nil
            if let messageId {
                state.terminalIDs[runId] = messageId
                state.handledIDs.insert(messageId)
            } else {
                state.unresolvedRuns.insert(runId)
            }
            // Remove ONLY this completed run; any other queued/active runs remain tracked!
            state.removeRun(runId: runId, userMessageId: userMessageId)

            let obsoleteRun = state.obsoleteIDs.remove(runId) != nil
            let obsoleteMessage = userMessageId.flatMap { state.obsoleteIDs.remove($0) } != nil
            if obsoleteRun || obsoleteMessage {
                botStates[bot.id] = state
                if bot.id == activeBotId, !phase.isListeningLike, !isCurrentlySpeaking,
                   !isPausedPhase, phase.isSessionActive, let next = state.primaryActiveRun {
                    restorePhaseForActiveRun(next, bot: bot)
                }
                publishState()
                return
            }
            supersedeProgress(botID: bot.id, runID: runId)
            let stale = messageId.map(state.silentIDs.contains) == true || userMessageId.map(awaitingOwners.contains) == true
            if isPlayMode {
                if canPlay, bot.id == activeBotId {
                    if !stale, !alreadyPlayed, turn.hasSpeech {
                        pendingUpdates.append(turn)
                    }
                    queueHistory(state: &state)
                }
            } else if !stale, phase.isSessionActive, !micOffReplay {
                if !alreadyPlayed, turn.hasSpeech {
                    state.pendingRepliesToSpeak.append(turn)
                    if bot.id == activeBotId { pendingUpdates.append(turn) }
                }
                if bot.id == activeBotId { queueHistory(state: &state) }
            }
            let notify = !stale &&
                markOffscreenReply(bot, owner: userMessageId, state: &state)
            botStates[bot.id] = state
            publishState()
            if notify { await playOtherChatCue(); return }
            if !stale, bot.id == activeBotId, let request = linkRequest,
               request.generation == sessionGeneration, request.message == userMessageId,
               (activeScribe != nil || canPlay), !isPausedPhase, !audioSuspendedByDisconnect,
               let url = navigation == nil ? openURL.flatMap(VoicePromptBuilder.mobileLink) : navigation?.url {
                linkRequest = nil
                await openLink(url)
                guard request.generation == sessionGeneration, bot.id == activeBotId else { return }
            }
            if bot.id == activeBotId {
                if botStates[bot.id]?.isOtherDispatch(userMessageId) == true { return }
                cancelSlowWaitTimer()
                if stale {
                    if isPlayMode, !isCurrentlySpeaking { restorePlayPhase(bot); publishState() }
                    return
                }
                if (!turn.hasSpeech || alreadyPlayed), !isCurrentlySpeaking {
                    if isPlayMode {
                        restorePlayPhase(bot)
                    } else if activeScribe != nil, !phase.isListeningLike, !isPausedPhase, !audioSuspendedByDisconnect {
                        if let run = state.primaryActiveRun {
                            restorePhaseForActiveRun(run, bot: bot)
                        } else {
                            phase = .listening(hasDraft: !state.visibleDraft.isEmpty)
                            scheduleIdleCutoff(for: bot)
                        }
                    }
                    publishState()
                    playPendingIfReady(for: bot)
                } else if activeScribe != nil, !audioSuspendedByDisconnect, !isPausedPhase,
                   !state.visibleDraft.isEmpty, state.pendingDispatch == nil {
                    await audioCues.playEarcon(.replyWaiting)
                } else {
                    playPendingIfReady(for: bot)
                }
            }

        case .failed(let threadId, let runId, let eventMessageId, let reason):
            VoiceDiagnostics.record("run.failed", runId)
            guard let bot = bot(forThreadId: threadId) else { return }
            defer { releaseBufferedHistory(for: bot) }
            let userMessageId = eventMessageId ?? botStates[bot.id]?.activeRuns[runId]?.userMessageId
            var state = botStates[bot.id] ?? PerBotState()
            guard !state.settledRunIDs.contains(runId),
                  userMessageId.map(state.settledUserMessageIds.contains) != true else { return }
            state.reconcileAcceptedUserMessage(userMessageId, botId: bot.id, at: clock.now, queue: &pendingUpdates)
            state.settledRunIDs.insert(runId)
            if let userMessageId, !userMessageId.isEmpty {
                state.settledUserMessageIds.insert(userMessageId)
            }
            supersedeProgress(botID: bot.id, runID: runId)
            if !isPlayMode {
                pendingUpdates.removeAll { $0.botId == bot.id && $0.runId == runId && $0.queueKind != .acceptedUpdate }
            }
            state.removeRun(runId: runId, userMessageId: userMessageId)
            state.unresolvedRuns.insert(runId)
            let obsolete = state.obsoleteIDs.remove(runId) != nil || userMessageId.map(state.obsoleteIDs.contains) == true
            if let userMessageId { state.obsoleteIDs.remove(userMessageId) }
            botStates[bot.id] = state

            if bot.id == activeBotId {
                if obsolete || state.isOtherDispatch(userMessageId) {
                    publishState()
                    return
                }
                cancelSlowWaitTimer()
                if isPlayMode {
                    if !isCurrentlySpeaking { restorePlayPhase(bot) }
                    activeError = reason
                    publishState()
                    if canPlay {
                        await audioCues.playEarcon(.error)
                        if isPlayMode, !isCurrentlySpeaking { await audioIO.deactivateSession() }
                    }
                    return
                }
                activeError = reason
                if audioSuspendedByDisconnect {
                    publishState()
                    return
                }
                if activeScribe != nil, phase.isListeningLike {
                    publishState()
                    await audioCues.playEarcon(.error)
                } else if (activeScribe != nil || isPlayMode), !isCurrentlySpeaking, !phase.isListeningLike {
                    if let remainingRun = state.primaryActiveRun {
                        restorePhaseForActiveRun(remainingRun, bot: bot)
                    } else {
                        phase = .listening(hasDraft: !state.visibleDraft.isEmpty)
                        scheduleIdleCutoff(for: bot)
                        publishState()
                        await audioCues.playEarcon(.error)
                    }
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
            resumePhotos(reconnected: true)
            resumeVoiceOutbox(reconnected: true)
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
                    if isPlayMode { restorePlayPhase(bot); publishState() }
                    else if botStates[bot.id]?.primaryActiveRun != nil {
                        await resumeCaptureAndReplies(for: bot)
                    } else {
                        let hasDraft = !(botStates[bot.id]?.visibleDraft.isEmpty ?? true)
                        phase = .paused(hasDraft: hasDraft, undoDiscardDeadline: nil)
                        publishState()
                    }
                } else if case .working(let runId, _) = phase, slowWaitTask == nil {
                    startSlowWaitCues(for: bot, runKey: botStates[bot.id]?.activeRuns[runId]?.userMessageId ?? runId)
                }
            }

        case .authExpired:
            voiceAuthPaused = true
            photoAuthPaused = true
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
                       activeScribe != nil || isPlayMode, !Task.isCancelled,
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
                           activeScribe != nil || isPlayMode, !Task.isCancelled,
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
        if phase.isSessionActive, !isPausedPhase, !audioSuspendedByDisconnect, let bot = activeBotProfile() {
            let expected = sessionGeneration
            let finalReachability = await reachabilityProbe.check()
            guard !Task.isCancelled, sessionGeneration == expected, activeBotId == bot.id,
                  phase.isSessionActive, !isPausedPhase, !audioSuspendedByDisconnect else { return }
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

    private func canQueueProgress(_ state: PerBotState) -> Bool {
        guard !audioSuspendedByDisconnect, !isPausedPhase, !isOfflinePhase,
              !finalizing, state.pendingDispatch == nil, !state.isCommittingOrDispatching else { return false }
        if isPlayMode { return canPlay }
        return (activeScribe != nil || isCurrentlySpeaking) && !followUpStarted &&
            state.visibleDraft.isEmpty && onsetTask == nil && candidateHold == nil
    }

    private func queueHistory(state: inout PerBotState) {
        for turn in state.drainHistory() { queueUpdate(turn, state: state) }
    }

    private func queueUpdate(_ turn: VoiceTurn, state: PerBotState) {
        supersedeProgress(botID: turn.botId, runID: turn.runId)
        guard turn.hasSpeech else { return }
        var update = turn
        if turn.markedProgress {
            guard canQueueProgress(state) else { return }
            update.queueKind = .disposable
        } else {
            update.queueKind = .acceptedUpdate
        }
        pendingUpdates.append(update)
    }

    private func supersedeProgress(botID: String, runID: String?) {
        guard let runID, !runID.isEmpty else { return }
        discardProgress { $0.botId == botID && $0.runId == runID }
    }

    private func discardProgress(where matches: (VoiceTurn) -> Bool) {
        pendingUpdates.removeAll { $0.queueKind == .disposable && matches($0) }
        guard let turn = preparingReply, turn.queueKind == .disposable, matches(turn),
              let bot = activeBotProfile(), bot.id == turn.botId else { return }
        // Cancel only synthesis and the lead-in. Once committed, preparingReply
        // is nil and the current audio must finish. Keep the monitor token.
        speakingTask?.cancel()
        speakingTask = Task { [weak self] in
            await self?.advanceAfterSkippedProgress(turn, bot: bot)
        }
    }

    // Between messages the capture pipeline is already closed. Keep the speaking
    // phase and existing queue priority until there is nothing eligible to play.
    @discardableResult
    private func playPendingIfReady(for bot: BotProfile, continuingSpeech: Bool = false) -> Bool {
        guard activeBotId == bot.id, !audioSuspendedByDisconnect, isCurrentlySpeaking == continuingSpeech,
              let state = botStates[bot.id] else { return false }
        guard state.presentedQuestion == nil else { return false }
        pendingUpdates.removeAll { update in
            guard update.hasSpeech else { return true }
            guard update.queueKind != .acceptedUpdate, let run = update.runId,
                  let owner = update.userMessageId else { return false }
            return state.obsoleteIDs.contains(run) || state.obsoleteIDs.contains(owner)
                || (state.activeRuns[run].map { $0.userMessageId != owner } ?? false)
        }
        let next: VoiceTurn?
        if isPlayMode {
            guard canPlay else { return false }
            next = pendingUpdates.first
        } else {
            guard continuingSpeech || activeScribe != nil, !isPausedPhase, !finalizing, onsetTask == nil,
                  !followUpStarted, state.visibleDraft.isEmpty, state.pendingDispatch == nil,
                  candidateHold == nil else { return false }
            // Parked finals from an earlier selection predate this session's queue.
            next = state.pendingRepliesToSpeak.first(where: { reply in
                reply.hasSpeech && !pendingUpdates.contains { $0.id == reply.id }
            }) ?? pendingUpdates.first
        }
        guard let turn = next else { return false }
        preparingReply = turn
        cancelIdleCutoffTimer()
        startSpeaking(turn: turn, bot: bot, autoListenAfter: !isPlayMode, returnToPausedAfter: false)
        return true
    }

    private func cancelPreparation() {
        guard preparingReply != nil else { return }
        preparingReply = nil
        speechGeneration &+= 1
        speakingTask?.cancel()
        speakingTask = nil
        deliveryTurn = nil
    }

    private func startSpeaking(
        turn: VoiceTurn,
        bot: BotProfile,
        autoListenAfter: Bool,
        returnToPausedAfter: Bool,
        replay: Bool = false
    ) {
        cancelIntentProbe()
        if !replay { botStates[bot.id]?.replayCursorID = nil }
        micOffReplay = replay && !autoListenAfter
        deliveryTurn = replay ? nil : turn
        // A continuing batch keeps its monitor and callback token across the cue.
        if activeBargeInToken == nil {
            speechGeneration &+= 1
            speakingTask?.cancel()
        }
        let myGen = speechGeneration
        cancelPostSpeechTask()

        cancelSlowWaitTimer()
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

    // A newer message may arrive during synthesis or the cue. Keep the
    // current capture/monitor and move on without interrupting audible speech.
    private func advanceAfterSkippedProgress(_ turn: VoiceTurn, bot: BotProfile) async {
        guard !Task.isCancelled, preparingReply?.id == turn.id, activeBotId == bot.id else { return }
        preparingReply = nil
        deliveryTurn = nil
        speakingTask = nil
        if playPendingIfReady(for: bot, continuingSpeech: true) { return }
        if isPlayMode {
            restorePlayPhase(bot)
            publishState()
            await audioIO.deactivateSession()
        } else if activeScribe != nil {
            if let run = botStates[bot.id]?.primaryActiveRun {
                restorePhaseForActiveRun(run, bot: bot)
            } else {
                phase = .listening(hasDraft: false)
                scheduleIdleCutoff(for: bot)
                publishState()
            }
        } else {
            activeBargeInToken = nil
            await audioIO.stopBargeInMonitoring()
            guard !Task.isCancelled, activeBotId == bot.id, isCurrentlySpeaking, speakingTask == nil else { return }
            await resumeCaptureAndReplies(for: bot)
        }
    }

    // A delayed narrator callback can arrive after cancellation or a replay of the same row.
    private func playbackStartHandler(for id: String) -> @Sendable () async -> Void {
        let token = UUID()
        playbackToken = token
        return { [weak self] in await self?.didStartPlayback(id, token: token) }
    }

    private func didStartPlayback(_ id: String, token: UUID) {
        guard playbackToken == token, phase == .speaking(replyId: id) else { return }
        playbackStarted = true
        guard deliveryTurn?.queueKind != .question else { return }
        playingTurnID = id
        if let botID = activeBotId { botStates[botID]?.lastSpokenTurnID = id }
        pendingUpdates.removeAll { $0.id == id && $0.queueKind == .acceptedUpdate }
        publishState()
    }

    private func clearPlayingTurn() {
        playbackToken = nil
        guard playingTurnID != nil else { return }
        playingTurnID = nil
        publishState()
    }

    private func runSpeakingPipeline(
        turn: VoiceTurn,
        bot: BotProfile,
        generation: UInt64,
        autoListenAfter: Bool,
        returnToPausedAfter: Bool
    ) async {
        let preparationStart = ContinuousClock.now
        guard !Task.isCancelled, speechGeneration == generation else { return }
        // Synthesis may run during the beep. Playback still waits the full lead
        // interval after the audio device finishes the cue.
        let spoken = turn.playbackText
        let timing = SpeechTiming()
        async let prepared = Self.prepareSpeech(ttsClient, spoken: spoken, voice: bot.voiceId, timing: timing)
        await audioCues.playEarcon(.preSpeechBeep)
        guard !Task.isCancelled, speechGeneration == generation else { return }

        let earliestPlayback = clock.now.addingTimeInterval(config.preSpeechBeepLeadTime)
        let audio = await prepared
        guard !Task.isCancelled, speechGeneration == generation else { return }
        let remaining = earliestPlayback.timeIntervalSince(clock.now)
        if remaining > 0 {
            do { try await clock.sleep(for: remaining) } catch { return }
        }
        guard !Task.isCancelled, speechGeneration == generation, !audioSuspendedByDisconnect,
              activeBotId == bot.id else { return }

        // Wait out a possible first syllable without restarting synthesis or
        // beeping again. Actual words cancel preparation in reserveListening.
        if preparingReply != nil, let hold = onsetTask {
            await hold.value
            guard !Task.isCancelled, speechGeneration == generation else { return }
        }

        while preparingReply != nil, let hold = candidateHold {
            await hold.value
            guard !Task.isCancelled, speechGeneration == generation else { return }
        }

        if let probe = intentTask {
            await probe.value
            guard !Task.isCancelled, speechGeneration == generation else { return }
        }

        // Keep an accepted update reserved through audio setup. didStartPlayback
        // consumes it once the first buffer is scheduled or the narrator starts.
        if preparingReply != nil {
            preparingReply = nil
            pendingUpdates.removeAll { $0.id == turn.id && $0.queueKind != .acceptedUpdate }
            botStates[bot.id]?.pendingRepliesToSpeak.removeAll { $0.id == turn.id }
            if !candidate.isEmpty, autoListenAfter {
                candidate.preserveProvisionalOnDisconnect()
                parkedCandidate = (sessionGeneration, bot.id, candidate)
            }
            if activeScribe != nil {
                await stopListeningPipeline(preserveProvisional: true)
                guard !Task.isCancelled, speechGeneration == generation else { return }
                publishState()
            }
        }

        var fallback = audio == nil
        if let audio {
            replyTiming = timing
            if bargeInEnabled && !isPlayMode && !micOffReplay && activeBargeInToken == nil {
                let token = BargeInMonitoringToken(sessionGeneration: sessionGeneration,
                    speechGeneration: generation, botId: bot.id)
                activeBargeInToken = token
                await audioIO.startBargeInMonitoring(enabled: true) { [weak self] bufferedPCM in
                    Task { await self?.handleBargeInSpeechConfirmed(bufferedPCM: bufferedPCM, token: token) }
                }
                guard !Task.isCancelled, speechGeneration == generation else { return }
            }
            VoiceDiagnostics.record("play.start", "\(turn.id) \(preparationStart.duration(to: .now))")
            do {
                try await audioIO.playPCM24kStream(audio, onStart: playbackStartHandler(for: turn.id))
            } catch is CancellationError {
                // The audio device can refuse playback before the route-loss
                // callback reaches this actor. Never advance to the next cue.
                guard !Task.isCancelled, speechGeneration == generation else { return }
                await handleAudioRouteDisconnected()
                return
            } catch {
                fallback = true
                VoiceDiagnostics.record("play.error", String((error as NSError).code))
            }
            guard !Task.isCancelled, speechGeneration == generation else { return }
            clearPlayingTurn()
            // A candidate may be in flight as the last PCM buffer drains.
            if let probe = intentTask { await probe.value }
            guard !Task.isCancelled, speechGeneration == generation else { return }
            VoiceDiagnostics.record("play.end", "\(turn.id) seconds=\(audioIO.renderedSpeechSeconds() ?? -1) fallback=\(fallback)")
            rememberPlayback(botID: bot.id, seconds: audioIO.renderedSpeechSeconds())
            replyTiming = nil
            if !fallback {
                finishSpokenTurn(bot: bot, spoken: spoken)
                if advanceReplay(for: bot) { return }
                if activeBargeInToken != nil, autoListenAfter,
                   playPendingIfReady(for: bot, continuingSpeech: true) { return }
            }
        }
        if audio != nil || activeBargeInToken != nil {
            activeBargeInToken = nil
            await audioIO.stopBargeInMonitoring()
            guard !Task.isCancelled, speechGeneration == generation else { return }
            await audioIO.setPlaybackDucking(false)
            guard !Task.isCancelled, speechGeneration == generation else { return }
        }
        if fallback && !spoken.isEmpty {
            await audioCues.speakNarrator(spoken, onStart: playbackStartHandler(for: turn.id))
            guard !Task.isCancelled, speechGeneration == generation else { return }
            clearPlayingTurn()
            recentPlayback = audioIO.needsEchoProtection ? (bot.id, String(spoken.suffix(160)), clock.now) : nil
            finishSpokenTurn(bot: bot, spoken: spoken)
            if advanceReplay(for: bot) { return }
        }
        speakingTask = nil
        micOffReplay = false
        if (isPlayMode || autoListenAfter), playPendingIfReady(for: bot, continuingSpeech: true) { return }
        if isPlayMode {
            restorePlayPhase(bot)
            publishState()
            if !isCurrentlySpeaking { await audioIO.deactivateSession() }
        } else if returnToPausedAfter {
            let hasDraft = !(botStates[bot.id]?.visibleDraft.isEmpty ?? true)
            phase = .paused(hasDraft: hasDraft, undoDiscardDeadline: nil)
            publishState()
            await audioIO.deactivateSession()
        } else if autoListenAfter {
            // Launch auto-listen in a fresh engine-owned task detached from `speakingTask`.
            let expectedSessionGen = sessionGeneration
            postSpeechTask = Task { [weak self] in
                guard let self else { return }
                await self.runAutoListenAfterSpeech(for: bot, expectedSessionGen: expectedSessionGen)
            }
        } else {
            isPlayMode = false
            phase = .idle
            publishState()
            await audioIO.deactivateSession()
        }
    }

    private func finishSpokenTurn(bot: BotProfile, spoken: String) {
        if !spoken.isEmpty {
            botStates[bot.id]?.lastBotSentence = String(spoken.suffix(500))
            replyPlayedAt[bot.id] = clock.now
        }
        playbackStarted = false
        if let turn = deliveryTurn, turn.queueKind != .question {
            // A short utterance can finish before its delegate callback.
            pendingUpdates.removeAll { $0.id == turn.id }
            botStates[bot.id]?.unheard = nil
        }
        deliveryTurn = nil
    }

    // Pull only the first nonempty chunk before handing the stream to audio IO.
    // The downstream stream has a single consumer and retains backpressure.
    private final class PCMReader: @unchecked Sendable {
        var iterator: AsyncThrowingStream<Data, Error>.Iterator
        var first: Data?
        init(_ stream: AsyncThrowingStream<Data, Error>) { iterator = stream.makeAsyncIterator() }
        func next() async throws -> Data? {
            if let first { self.first = nil; return first }
            return try await iterator.next()
        }
    }

    private static func prepareSpeech(_ client: any TTSStreamClient, spoken: String, voice: String,
                                      timing: SpeechTiming) async -> AsyncThrowingStream<Data, Error>? {
        guard !Task.isCancelled, !spoken.isEmpty else { return nil }
        do {
            let stream = try await client.synthesizeReply(text: spoken, voiceId: voice, timing: timing)
            try Task.checkCancellation()
            return try await prime(stream)
        } catch {
            if !Task.isCancelled { VoiceDiagnostics.record("tts.error", String((error as NSError).code)) }
            return nil
        }
    }

    private static func prime(_ stream: AsyncThrowingStream<Data, Error>) async throws -> AsyncThrowingStream<Data, Error>? {
        let reader = PCMReader(stream)
        while let chunk = try await reader.next() {
            try Task.checkCancellation()
            guard !chunk.isEmpty else { continue }
            reader.first = chunk
            return AsyncThrowingStream(unfolding: { try await reader.next() })
        }
        return nil
    }

    private func rememberPlayback(botID: String, seconds: Double?) {
        recentPlayback = nil
        echoCandidate = nil
        if audioIO.needsEchoProtection, let seconds, let excerpt = replyTiming?.playedExcerpt(at: seconds) {
            recentPlayback = (botID, excerpt, clock.now)
        }
    }

    private func runAutoListenAfterSpeech(for bot: BotProfile, expectedSessionGen: UInt64) async {
        postSpeechTask = nil
        guard !Task.isCancelled,
              sessionGeneration == expectedSessionGen, isCurrentlySpeaking, speakingTask == nil,
              activeBotId == bot.id else {
            return
        }
        // A message can arrive after the last packet but before this task runs.
        if playPendingIfReady(for: bot, continuingSpeech: true) { return }
        await resumeCaptureAndReplies(for: bot)
    }

    private func interruptSpeakingAndListen(for bot: BotProfile) async {
        skipInterruptedUpdate()
        if preparingReply != nil, !isPlayMode, activeScribe != nil {
            reserveListening(for: bot)
            await audioCues.playEarcon(.ready)
            return
        }
        let expectedSessionGen = sessionGeneration
        cancelPostSpeechTask()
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

    private func cancelSpeakingPlayback(preserveBargeInHandoff: Bool = false, navigating: Bool = false) async {
        if !navigating {
            replayBatch = nil
            micOffReplay = false
        }
        cancelIntentProbe()
        cancelPreparation()
        let seconds = replyTiming == nil ? nil : audioIO.renderedSpeechSeconds()
        if let id = activeBotId, replyTiming != nil {
            rememberPlayback(botID: id, seconds: seconds)
        }
        if let turn = deliveryTurn, turn.queueKind != .question {
            VoiceDiagnostics.record("play.interrupted", "\(turn.id) seconds=\(seconds ?? -1)")
            let marker = seconds.flatMap { replyTiming?.interruption(at: $0) }
            botStates[turn.botId]?.unheard = marker ?? (playbackStarted
                ? "The previous answer was interrupted. The user may have heard only part of it."
                : "The user has not heard the previous answer.")
        }
        deliveryTurn = nil
        playbackStarted = false
        clearPlayingTurn()
        replyTiming = nil
        speechGeneration &+= 1
        activeBargeInToken = nil
        speakingTask?.cancel()
        speakingTask = nil
        let generation = speechGeneration
        await audioIO.stopPlayback()
        guard generation == speechGeneration else { return }
        if !preserveBargeInHandoff {
            await audioIO.stopBargeInMonitoring()
        }
        guard generation == speechGeneration else { return }
        await audioIO.setPlaybackDucking(false)
        guard generation == speechGeneration else { return }
        await ttsClient.cancelAll()
        guard generation == speechGeneration else { return }
        await audioCues.stopNarrator()
    }

    private var isOfflinePhase: Bool {
        if case .offline = phase { return true }
        return false
    }

    private var isPausedPhase: Bool {
        if case .paused = phase { return true }
        return false
    }

    private func clearAfterBargeIn() {
        afterBargeIn = false
        afterBargeInBotId = nil
        recentPlayback = nil
        echoCandidate = nil
        echoEligible = false
    }

    private func cancelPostSpeechTask() {
        postSpeechTask?.cancel()
        postSpeechTask = nil
    }

    private func announceBotName(_ bot: BotProfile, expectedSessionGen: UInt64) async {
        let name = (bot.id == "automation-mobile" ? "Automation" : bot.name).trimmingCharacters(in: .whitespacesAndNewlines)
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

    // A parent run can finish before the work it handed off. Only use the
    // live thread signal in gaps where there is no phone-owned run timer.
    private func shouldTickForHistory(_ state: PerBotState) -> Bool {
        guard historyWorking, state.primaryActiveRun == nil, state.pendingQuestion == nil,
              state.presentedQuestion == nil, !isCurrentlySpeaking, canQueueProgress(state),
              urgentAlertReturnTarget == nil else { return false }
        return isPlayMode ? phase == .idle : phase.isListeningLike
    }

    private func startSlowWaitCues(for bot: BotProfile, runKey: String) {
        guard botStates[bot.id]?.presentedQuestion == nil, (!isPlayMode || foreground), slowWaitRunKey != runKey else { return }
        cancelSlowWaitTimer()
        slowWaitRunKey = runKey

        let firstTick = config.slowWaitFirstTick
        let repeatInterval = config.slowWaitRepeatInterval
        let botId = bot.id

        let started = clock.now
        slowWaitTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.clock.sleep(for: max(0, firstTick - self.clock.now.timeIntervalSince(started)))
                guard await self.isSlowWaitStillActive(botId: botId, runKey: runKey) else { return }
                await self.audioCues.playSoftTick()

                while !Task.isCancelled {
                    try await self.clock.sleep(for: max(1, repeatInterval))
                    guard await self.isSlowWaitStillActive(botId: botId, runKey: runKey) else { return }
                    await self.audioCues.playSoftTick()
                }
            } catch {
                // Cancelled when run finishes, enters approval wait, or user switches bots.
            }
        }
    }

    private func isSlowWaitStillActive(botId: String, runKey: String) -> Bool {
        // A cancelled task may wake after its replacement starts for the same message.
        guard !Task.isCancelled, slowWaitRunKey == runKey else { return false }
        if activeBotId == botId, botStates[botId]?.presentedQuestion == nil, !isPlayMode || foreground {
            if runKey == historyWaitKey {
                if let state = botStates[botId], shouldTickForHistory(state) { return true }
            } else if case .working = phase { return true }
            if !followUpStarted, botStates[botId]?.sendingVoiceID == runKey,
               phase.isListeningLike || isPlayMode { return true }
            if phase.isListeningLike, !followUpStarted, botStates[botId]?.dispatchingMessageID == runKey { return true }
        }
        cancelSlowWaitTimer()
        return false
    }

    private func cancelSlowWaitTimer() {
        slowWaitTask?.cancel()
        slowWaitTask = nil
        slowWaitRunKey = nil
    }

    private func scheduleIdleCutoff(for bot: BotProfile) {
        cancelIdleCutoffTimer()
        guard !isPlayMode else { return }
        let hasDraft = !(botStates[bot.id]?.visibleDraft.isEmpty ?? true)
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
        // Clear the reference before pausing to avoid cancelling our own teardown.
        guard !Task.isCancelled else { return }
        idleCutoffTask = nil
        guard !isPlayMode, activeBotId == botId,
              phase.isListeningLike,
              let bot = activeBotProfile() else {
            return
        }
        VoiceDiagnostics.record("mic.idleCutoff", botStates[botId]?.visibleDraft.isEmpty == false ? "draft" : "empty")
        await pauseKeepingDraft(for: bot, idleCutoff: true)
    }

    private func cancelIdleCutoffTimer() {
        idleCutoffTask?.cancel()
        idleCutoffTask = nil
    }

    private func schedulePatientHoldingTimerIfNeeded(for bot: BotProfile) {
        cancelPatientHoldingTimer()
        guard bot.turnPolicy == .patient,
              !(botStates[bot.id]?.visibleDraft.isEmpty ?? true) else {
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
        guard !Task.isCancelled else { return }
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

    // Scribe can revise away a clear ending during an otherwise silent pause.
    // Give the normal gatekeeper an earlier look, without bypassing send grace.
    private func hasExplicitHandoff(_ state: PerBotState) -> Bool {
        guard !afterBargeIn, echoCandidate == nil, !state.mixedSpeech,
              state.pendingDispatch == nil else { return false }
        let text = state.draft.fullText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let last = Self.words(String(text.suffix(20))).last,
              ["ahead", "it", "давай"].contains(last) else { return false }
        return TurnEndRules.requestsEarlyEvaluation(text)
    }

    private func schedulePauseEvaluationTimer(for bot: BotProfile) {
        cancelPauseEvaluationTimer()
        guard let state = botStates[bot.id], !state.visibleDraft.isEmpty else { return }
        if isRadioAnswer(state.draft.fullText, to: bot), !state.mixedSpeech, !afterBargeIn,
           !deferredForSound, state.pendingDispatch == nil {
            VoiceDiagnostics.record("gate.radioAnswer", bot.id)
            scheduleSendGrace(expectedRevision: state.draft.revision, for: bot)
            return
        }
        let delay = hasExplicitHandoff(state) ? 0.85 : TurnGatekeeperPolicy.forTurnPolicy(bot.turnPolicy).silenceThresholdSeconds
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
        guard !Task.isCancelled else { return }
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
            startSlowWaitCues(for: bot, runKey: run.userMessageId ?? runId)
        case .queued(let runId, _, let position, let startedAt):
            phase = .queued(runId: runId, position: position, startedAt: startedAt)
            publishState()
        case .waitingForApproval(let runId, _):
            phase = .waitingForApproval(runId: runId)
            publishState()
        }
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
                return hasDraft ? "Request failed · draft kept" : "Request failed"
            case .networkDown:
                return hasDraft ? "Offline · draft kept" : "Offline"
            }
        }
    }

    private var lastLoggedPhase: VoicePhase?
    // Questions stay outside replay history. Arm once per uninterrupted quiet period.
    private var questionTimer: Task<Void, Never>?
    private var questionTarget: (bot: String, request: String)?

    private func cancelQuestionTimer() {
        questionTimer?.cancel()
        questionTimer = nil
        questionTarget = nil
    }

    private func readyQuestion(_ bot: BotProfile) -> BotQuestion? {
        guard foreground || needsQuestionStream, historyState == .loaded, !awaitingBaseline,
              let state = botStates[bot.id], let question = state.pendingQuestion,
              state.presentedQuestion == nil, state.draft.isEmpty,
              !isCurrentlySpeaking, canQueueProgress(state), pendingUpdates.isEmpty,
              state.pendingRepliesToSpeak.isEmpty, urgentAlertReturnTarget == nil else { return nil }
        return question
    }

    private func updateQuestionTimer() {
        guard let bot = activeBotProfile(), let question = readyQuestion(bot) else {
            cancelQuestionTimer()
            return
        }
        guard questionTarget?.bot != bot.id || questionTarget?.request != question.requestId else { return }
        cancelQuestionTimer()
        questionTarget = (bot.id, question.requestId)
        questionTimer = Task { [weak self, clock] in
            do { try await clock.sleep(for: 1) } catch { return }
            await self?.presentQuestion(bot, id: question.requestId)
        }
    }

    private func presentQuestion(_ bot: BotProfile, id: String) {
        guard !Task.isCancelled else { return }
        questionTarget = nil
        questionTimer = nil
        guard activeBotProfile()?.threadId == bot.threadId, activeBotId == bot.id,
              let question = readyQuestion(bot), question.requestId == id else { return }
        botStates[bot.id]?.presentedQuestion = question
        var turn = VoiceTurn(id: "question-" + id, role: .assistant, botId: bot.id,
                             fullText: question.text, spokenText: VoiceTextSplitter.split(question.text).spoken, createdAt: clock.now)
        turn.queueKind = .question
        preparingReply = turn
        cancelIdleCutoffTimer()
        startSpeaking(turn: turn, bot: bot, autoListenAfter: !isPlayMode, returnToPausedAfter: false)
    }

    // An answer continues the existing run. Never steer it, supersede its queued
    // replies, or fall back to a new chat message when the request has closed.
    private func submitAnswer(_ id: String, draft: DraftBuffer, text: String, bot: BotProfile,
                              generation: UInt64, messageID: String) async {
        var failure: String?
        var closed = false
        do {
            guard let sender = transport as? any BotQuestionTransport else { throw URLError(.unsupportedURL) }
            try await sender.answerQuestion(botId: bot.id, requestId: id, text: text)
        } catch BotQuestionError.stale {
            closed = true
            failure = "Question closed. Answer kept. Clear it to continue."
        } catch {
            failure = "Answer unconfirmed. Tap Send to retry."
        }
        guard var state = botStates[bot.id], state.dispatchingMessageID == messageID else { return }
        if failure == nil {
            state.draft.clearDispatched(expectedRevision: draft.revision,
                                        committedSegmentCount: draft.committedSegments.count, sentText: text)
            state.draftRequestID = nil
            state.unheard = nil
            state.mixedSpeech = false
        }
        if failure == nil || closed {
            state.answeredRequestID = id
            if state.pendingQuestion?.requestId == id { state.pendingQuestion = nil }
            if state.presentedQuestion?.requestId == id { state.presentedQuestion = nil }
        }
        botStates[bot.id] = state
        guard sessionGeneration == generation, activeBotId == bot.id, !isPausedPhase,
              !isCurrentlySpeaking, !audioSuspendedByDisconnect else { publishState(); return }
        activeError = failure
        if isPlayMode { restorePlayPhase(bot) }
        else if activeScribe != nil {
            phase = .listening(hasDraft: !state.draft.isEmpty)
            scheduleIdleCutoff(for: bot)
        }
        publishState()
        if failure == nil, !playPendingIfReady(for: bot), state.draft.isEmpty,
           let run = state.primaryActiveRun {
            restorePhaseForActiveRun(run, bot: bot)
        }
    }

    private func publishState() {
        if !foreground, hasStartedT3Observer, transport is any BotLiveHistorySource {
            if needsQuestionStream, historyTask == nil { refreshHistory() }
            if !needsQuestionStream, historyTask != nil { cancelHistory() }
        }
        if let id = activeBotId, let state = botStates[id] {
            let requestID = state.draft.isEmpty ? nil : (state.draftRequestID ?? state.presentedQuestion?.requestId)
            if requestID != state.draftRequestID { botStates[id]?.draftRequestID = requestID }
        }
        updateQuestionTimer()
        if let bot = activeBotProfile(), let state = botStates[bot.id], shouldTickForHistory(state) {
            if slowWaitTask == nil { startSlowWaitCues(for: bot, runKey: historyWaitKey) }
        } else if slowWaitRunKey == historyWaitKey {
            cancelSlowWaitTimer()
        }
        saveChangedDrafts()
        if lastLoggedPhase != phase {
            lastLoggedPhase = phase
            VoiceDiagnostics.record("phase", "\(activeBotId ?? "-") \(phase)")
        }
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

        let beforeObservation = sessionGeneration
        await startObservingTransport()
        guard beforeObservation == sessionGeneration else { return false }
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

        finishInterruptedSend()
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
        phase = .listening(hasDraft: !(botStates[destinationBot.id]?.visibleDraft.isEmpty ?? true))
        publishState()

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
            if audioSuspendedByDisconnect || isCurrentlySpeaking || phase.isListeningLike || activeScribe != nil {
                return false
            }
            if let shouldProceedBeforePlayback, !(await shouldProceedBeforePlayback()) {
                return false
            }
            // Re-check after awaiting route probe in case capture, speaking, or disconnect occurred concurrently.
            if audioSuspendedByDisconnect || isCurrentlySpeaking || phase.isListeningLike || activeScribe != nil {
                return false
            }
        } else {
            audioSuspendedByDisconnect = false
        }

        let returnTarget = resolveUrgentAlertReturnTarget()
        let expectedSession = sessionGeneration
        urgentAlertReturnTarget = returnTarget

        if !isAutomatic {
            finishInterruptedSend()
            cancelGatekeeper()
            cancelGraceTimer()
            cancelPatientHoldingTimer()
            cancelIdleCutoffTimer()
            if activeScribe != nil {
                await stopListeningPipeline(preserveProvisional: true)
                guard sessionGeneration == expectedSession else { return false }
            }
            await cancelSpeakingPlayback()
            guard sessionGeneration == expectedSession else { return false }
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

        cancelSlowWaitTimer()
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
        guard speechGeneration == generation else { return }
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

        if isPlayMode, let bot {
            restorePlayPhase(bot)
            playPendingIfReady(for: bot)
            publishState()
            if !isCurrentlySpeaking { await audioIO.deactivateSession() }
            return
        }
        switch target {
        case .idle:
            phase = .idle
            publishState()
            await audioIO.deactivateSession()
        case .paused:
            phase = .paused(hasDraft: hasDraft, undoDiscardDeadline: nil)
            publishState()
            await audioIO.deactivateSession()
        case .offline(let reason):
            phase = .offline(reason: reason, hasDraft: hasDraft)
            publishState()
            await audioIO.deactivateSession()
        case .activeRun:
            if let bot {
                await resumeCaptureAndReplies(for: bot)
            } else {
                phase = .idle
                publishState()
                await audioIO.deactivateSession()
            }
        }
    }
}
