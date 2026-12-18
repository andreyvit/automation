import Foundation

// MARK: - Injectable WebSocket Transport

public protocol WebSocketConnection: Sendable {
    func send(text: String) async throws
    func receiveText() async throws -> String
    func close(code: Int, reason: String?) async
}

public protocol WebSocketFactory: Sendable {
    func connect(url: URL) async throws -> any WebSocketConnection
}

public final class URLSessionWebSocketConnection: WebSocketConnection, @unchecked Sendable {
    private let session: URLSession
    private let task: URLSessionWebSocketTask

    public init(url: URL, maximumMessageSize: Int = 16 * 1024 * 1024) {
        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = false
        let session = URLSession(configuration: config)
        let task = session.webSocketTask(with: url)
        task.maximumMessageSize = maximumMessageSize
        self.session = session
        self.task = task
        task.resume()
    }

    public func send(text: String) async throws {
        try await task.send(.string(text))
    }

    public func receiveText() async throws -> String {
        let message = try await task.receive()
        switch message {
        case .string(let text):
            return text
        case .data(let data):
            return String(decoding: data, as: UTF8.self)
        @unknown default:
            return ""
        }
    }

    public func close(code: Int, reason: String?) async {
        let closeCode = URLSessionWebSocketTask.CloseCode(rawValue: code) ?? .normalClosure
        task.cancel(with: closeCode, reason: reason.map { Data($0.utf8) })
        session.invalidateAndCancel()
    }
}

public struct URLSessionWebSocketFactory: WebSocketFactory {
    public init() {}

    public func connect(url: URL) async throws -> any WebSocketConnection {
        URLSessionWebSocketConnection(url: url)
    }
}

// MARK: - Split-Frame Reassembler (`frameParts=1`, `\u{001e}` ASCII RS prefix)

public struct T3FrameReassembler: Sendable {
    public static let continuationPrefix: Character = "\u{001e}"

    private var pending: String = ""
    public private(set) var splitPartsSeen: Int = 0

    public init() {}

    /// Feeds one incoming WebSocket text frame.
    /// Returns `nil` while accumulating `\u{001e}`-prefixed parts, or the reassembled JSON frame when complete.
    public mutating func ingest(_ rawFrame: String) -> String? {
        if rawFrame.first == Self.continuationPrefix {
            splitPartsSeen += 1
            pending.append(contentsOf: rawFrame.dropFirst())
            return nil
        }
        if !pending.isEmpty {
            let combined = pending + rawFrame
            pending.removeAll(keepingCapacity: false)
            return combined
        }
        return rawFrame
    }

    public mutating func reset() {
        pending.removeAll(keepingCapacity: false)
    }
}

// MARK: - Typed Run Events & Diagnostics

public enum T3RunEvent: Sendable, Equatable {
    case queued(runId: String, position: Int?, held: Bool)
    case working(runId: String)
    case waitingForApproval(runId: String)
    case completed(runId: String, answerText: String)
    case failed(runId: String, reason: String)
    case reconnected
    case authExpired
}

public struct T3DispatchResult: Sendable, Equatable {
    public let commandId: String
    public let messageId: String
    public let sequence: Int

    public init(commandId: String, messageId: String, sequence: Int) {
        self.commandId = commandId
        self.messageId = messageId
        self.sequence = sequence
    }
}

public struct T3WebSocketMetrics: Sendable, Equatable {
    public let chunksReceived: Int
    public let acksSent: Int
    public let splitFramePartsSeen: Int
    public let pongsReceived: Int
    public let snapshotsReceived: Int

    public init(
        chunksReceived: Int,
        acksSent: Int,
        splitFramePartsSeen: Int,
        pongsReceived: Int,
        snapshotsReceived: Int
    ) {
        self.chunksReceived = chunksReceived
        self.acksSent = acksSent
        self.splitFramePartsSeen = splitFramePartsSeen
        self.pongsReceived = pongsReceived
        self.snapshotsReceived = snapshotsReceived
    }
}

public enum T3WebSocketError: Error, Sendable, Equatable, LocalizedError {
    case notConnected
    case authExpired
    case rpcFailed(String)
    case invalidResponse(String)
    case connectionClosed(String)

    public var errorDescription: String? {
        switch self {
        case .notConnected:
            return "Not connected to T3 server."
        case .authExpired:
            return "T3 authentication expired. Please re-pair."
        case .rpcFailed(let detail):
            return "T3 RPC failed: \(detail)"
        case .invalidResponse(let detail):
            return "Unexpected T3 wire frame: \(detail)"
        case .connectionClosed(let detail):
            return "T3 WebSocket closed: \(detail)"
        }
    }
}

// MARK: - T3WebSocketClient Actor

public actor T3WebSocketClient {
    public typealias ConnectPlanProvider = @Sendable () async throws -> T3WebSocketConnectPlan

    private struct ActiveSubscription {
        let threadId: String
        let requestId: String
        var isSynchronized: Bool
    }

    private struct AssistantTurnItem: Sendable {
        let id: String
        let ordinal: Int?
        let text: String
    }

    private enum RunPhaseEmitted: Equatable {
        case queued(position: Int?, held: Bool)
        case working
        case waitingForApproval
        case terminal
    }

    private let connectPlanProvider: ConnectPlanProvider
    private let webSocketFactory: any WebSocketFactory

    private var connection: (any WebSocketConnection)?
    private var receiveTask: Task<Void, Never>?
    private var reassembler = T3FrameReassembler()

    private var nextRequestId: Int = 1
    private var pendingUnary: [String: CheckedContinuation<Data, Error>] = [:]
    private var pendingPongs: [CheckedContinuation<Void, Error>] = []

    private var subscriptionsByRequestId: [String: ActiveSubscription] = [:]
    private var requestIdByThreadId: [String: String] = [:]
    private var intentionallyInterruptedRequestIds: Set<String> = []
    private var syncWaitersByThreadId: [String: [CheckedContinuation<Void, Error>]] = [:]

    private var latestSequenceByThreadId: [String: Int] = [:]
    private var trackedUserMessageIds: Set<String> = []
    private var trackedRunIds: Set<String> = []
    private var runThreadById: [String: String] = [:]
    private var lastEmittedPhaseByRunId: [String: RunPhaseEmitted] = [:]
    private var emittedTerminalRunIds: Set<String> = []

    /// Collected eligible assistant `turn-item.updated` items per runId.
    private var eligibleAssistantItemsByRunId: [String: [AssistantTurnItem]] = [:]
    /// Tracks whether ANY `turn-item.updated` with `type == "assistant_message"` was seen for a run.
    private var sawAssistantTurnItemByRunId: Set<String> = []
    /// Fallback non-streaming assistant `message.updated` text per runId (used only if zero assistant turn items existed).
    private var fallbackAssistantMessagesByRunId: [String: [AssistantTurnItem]] = [:]

    private var eventContinuations: [UUID: AsyncStream<T3RunEvent>.Continuation] = [:]

    private var chunksReceived: Int = 0
    private var acksSent: Int = 0
    private var pongsReceived: Int = 0
    private var snapshotsReceived: Int = 0

    public init(
        auth: T3DPoPAuth,
        webSocketFactory: any WebSocketFactory = URLSessionWebSocketFactory()
    ) {
        self.connectPlanProvider = { try await auth.mintWebSocketConnectPlan() }
        self.webSocketFactory = webSocketFactory
    }

    public init(
        connectPlanProvider: @escaping ConnectPlanProvider,
        webSocketFactory: any WebSocketFactory = URLSessionWebSocketFactory()
    ) {
        self.connectPlanProvider = connectPlanProvider
        self.webSocketFactory = webSocketFactory
    }

    public func makeEventStream() -> AsyncStream<T3RunEvent> {
        let id = UUID()
        return AsyncStream { continuation in
            self.eventContinuations[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeEventContinuation(id: id) }
            }
        }
    }

    private func removeEventContinuation(id: UUID) {
        eventContinuations.removeValue(forKey: id)
    }

    public func metrics() -> T3WebSocketMetrics {
        T3WebSocketMetrics(
            chunksReceived: chunksReceived,
            acksSent: acksSent,
            splitFramePartsSeen: reassembler.splitPartsSeen,
            pongsReceived: pongsReceived,
            snapshotsReceived: snapshotsReceived
        )
    }

    public func latestSequence(for threadId: String) -> Int? {
        latestSequenceByThreadId[threadId]
    }

    public var isConnected: Bool {
        connection != nil
    }

    public func connect() async throws {
        await disconnect()

        let plan: T3WebSocketConnectPlan
        do {
            plan = try await connectPlanProvider()
        } catch T3AuthError.sessionExpired {
            emit(.authExpired)
            throw T3WebSocketError.authExpired
        } catch T3AuthError.notPaired {
            emit(.authExpired)
            throw T3WebSocketError.authExpired
        }

        let ws = try await webSocketFactory.connect(url: plan.url)
        connection = ws
        reassembler.reset()
        receiveTask = Task {
            await self.receiveLoop(connection: ws)
        }
    }

    public func disconnect() async {
        receiveTask?.cancel()
        receiveTask = nil
        if let ws = connection {
            connection = nil
            await ws.close(code: 1000, reason: nil)
        }
        reassembler.reset()
        failInFlightRequests(with: T3WebSocketError.connectionClosed("Disconnected"))
        subscriptionsByRequestId.removeAll()
        requestIdByThreadId.removeAll()
        intentionallyInterruptedRequestIds.removeAll()
    }

    /// Reconnects the socket with a freshly minted WS ticket and re-subscribes all previously active threads
    /// using their tracked `afterSequence` cursors.
    public func reconnectAndResubscribe() async throws {
        let threadsToRestore = Array(requestIdByThreadId.keys)
        try await connect()
        for threadId in threadsToRestore {
            let cursor = latestSequenceByThreadId[threadId]
            _ = try await subscribeThread(threadId: threadId, afterSequence: cursor)
        }
        emit(.reconnected)
    }

    public func ping() async throws {
        guard connection != nil else {
            throw T3WebSocketError.notConnected
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            pendingPongs.append(continuation)
            Task {
                do {
                    try await self.sendEnvelope(["_tag": "Ping"])
                } catch {
                    self.failPendingPongs(with: error)
                }
            }
        }
    }

    @discardableResult
    public func subscribeThread(threadId: String, afterSequence: Int? = nil) async throws -> String {
        guard connection != nil else {
            throw T3WebSocketError.notConnected
        }
        if let existingReqId = requestIdByThreadId[threadId] {
            try? await unsubscribeThread(threadId: threadId)
            subscriptionsByRequestId.removeValue(forKey: existingReqId)
        }

        let reqId = allocateRequestId()
        var payload: [String: Any] = [
            "threadId": threadId,
            "requestCompletionMarker": true,
            "acceptBoundedSnapshot": true,
        ]
        if let afterSequence {
            payload["afterSequence"] = afterSequence
        }

        let subscription = ActiveSubscription(
            threadId: threadId,
            requestId: reqId,
            isSynchronized: false
        )
        subscriptionsByRequestId[reqId] = subscription
        requestIdByThreadId[threadId] = reqId

        let frame: [String: Any] = [
            "_tag": "Request",
            "id": reqId,
            "tag": "orchestration.subscribeThread",
            "payload": payload,
            "headers": [] as [[String]],
        ]
        try await sendEnvelope(frame)
        return reqId
    }

    public func waitUntilSynchronized(threadId: String) async throws {
        guard let reqId = requestIdByThreadId[threadId],
              let sub = subscriptionsByRequestId[reqId] else {
            throw T3WebSocketError.notConnected
        }
        if sub.isSynchronized {
            return
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            syncWaitersByThreadId[threadId, default: []].append(continuation)
        }
    }

    public func unsubscribeThread(threadId: String) async throws {
        guard let reqId = requestIdByThreadId.removeValue(forKey: threadId) else {
            return
        }
        subscriptionsByRequestId.removeValue(forKey: reqId)
        intentionallyInterruptedRequestIds.insert(reqId)
        guard connection != nil else { return }
        try await sendEnvelope([
            "_tag": "Interrupt",
            "requestId": reqId,
        ])
    }

    public func dispatchUserMessage(
        threadId: String,
        text: String,
        commandId: String = "cmd-\(UUID().uuidString.lowercased())",
        messageId: String = "msg-\(UUID().uuidString.lowercased())"
    ) async throws -> T3DispatchResult {
        guard connection != nil else {
            throw T3WebSocketError.notConnected
        }

        // Track messageId BEFORE dispatching so early stream events correlate immediately.
        trackedUserMessageIds.insert(messageId)

        let payload: [String: Any] = [
            "type": "message.dispatch",
            "createdBy": "user",
            "creationSource": "mobile",
            "commandId": commandId,
            "threadId": threadId,
            "messageId": messageId,
            "text": text,
            "attachments": [] as [[String: Any]],
            "dispatchMode": ["type": "queue_after_active"],
        ]

        let exitData = try await callUnaryRaw(tag: "orchestration.dispatchCommand", payload: payload)
        guard let exitObj = try? JSONSerialization.jsonObject(with: exitData) as? [String: Any],
              let exit = exitObj["exit"] as? [String: Any],
              let exitTag = exit["_tag"] as? String else {
            throw T3WebSocketError.invalidResponse("Malformed dispatch Exit frame.")
        }
        guard exitTag == "Success",
              let value = exit["value"] as? [String: Any],
              let sequence = value["sequence"] as? Int else {
            throw T3WebSocketError.rpcFailed(describeExitFailure(exit))
        }

        return T3DispatchResult(commandId: commandId, messageId: messageId, sequence: sequence)
    }

    /// Explicitly tracks a user `messageId` (for instance, when recovering an in-flight message after restart).
    public func trackUserMessage(messageId: String) {
        trackedUserMessageIds.insert(messageId)
    }

    // MARK: - Effect RPC Framing

    private func allocateRequestId() -> String {
        let id = String(nextRequestId)
        nextRequestId += 1
        return id
    }

    private func callUnaryRaw(tag: String, payload: [String: Any]) async throws -> Data {
        guard connection != nil else {
            throw T3WebSocketError.notConnected
        }
        let reqId = allocateRequestId()
        let frame: [String: Any] = [
            "_tag": "Request",
            "id": reqId,
            "tag": tag,
            "payload": payload,
            "headers": [] as [[String]],
        ]

        return try await withCheckedThrowingContinuation { continuation in
            pendingUnary[reqId] = continuation
            Task {
                do {
                    try await self.sendEnvelope(frame)
                } catch {
                    if let cont = self.pendingUnary.removeValue(forKey: reqId) {
                        cont.resume(throwing: error)
                    }
                }
            }
        }
    }

    private func sendEnvelope(_ object: [String: Any]) async throws {
        guard let ws = connection else {
            throw T3WebSocketError.notConnected
        }
        let data = try JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes])
        guard let text = String(data: data, encoding: .utf8) else {
            throw T3WebSocketError.invalidResponse("UTF-8 encoding failed.")
        }
        try await ws.send(text: text)
    }

    private func receiveLoop(connection ws: any WebSocketConnection) async {
        while !Task.isCancelled {
            do {
                let rawText = try await ws.receiveText()
                guard let fullFrame = reassembler.ingest(rawText) else {
                    continue
                }
                guard let data = fullFrame.data(using: .utf8),
                      let parsed = try? JSONSerialization.jsonObject(with: data) else {
                    continue
                }

                let envelopes: [[String: Any]]
                if let dict = parsed as? [String: Any] {
                    envelopes = [dict]
                } else if let array = parsed as? [[String: Any]] {
                    envelopes = array
                } else {
                    continue
                }

                for envelope in envelopes {
                    await handleEnvelope(envelope)
                }
            } catch {
                if !Task.isCancelled {
                    // Only tear down if this is still the active connection.
                    if let current = self.connection, ObjectIdentifier(current as AnyObject) == ObjectIdentifier(ws as AnyObject) {
                        self.connection = nil
                        failInFlightRequests(with: T3WebSocketError.connectionClosed(error.localizedDescription))
                    }
                }
                break
            }
        }
    }

    private func handleEnvelope(_ envelope: [String: Any]) async {
        guard let tag = envelope["_tag"] as? String else { return }

        switch tag {
        case "Pong":
            // Unsolicited 20s heartbeats & Ping responses both land here.
            pongsReceived += 1
            let waiters = pendingPongs
            pendingPongs.removeAll()
            for waiter in waiters {
                waiter.resume()
            }

        case "Chunk":
            let reqId = stringValue(envelope["requestId"])
            chunksReceived += 1
            // Mandatory Effect RPC Ack on every Chunk so server window never stalls past MAX_PENDING_CHUNKS = 8.
            if !reqId.isEmpty {
                do {
                    try await sendEnvelope(["_tag": "Ack", "requestId": reqId])
                    acksSent += 1
                } catch {
                    // Connection teardown will handle transport failure on next receive.
                }
            }
            if let values = envelope["values"] as? [[String: Any]],
               let subscription = subscriptionsByRequestId[reqId] {
                handleStreamValues(values, for: subscription)
            }

        case "Exit":
            let reqId = stringValue(envelope["requestId"])
            if intentionallyInterruptedRequestIds.remove(reqId) != nil {
                // Expected `Exit (Failure / Interrupt)` after client-initiated `Interrupt`.
                subscriptionsByRequestId.removeValue(forKey: reqId)
                return
            }
            if let cont = pendingUnary.removeValue(forKey: reqId) {
                if let data = try? JSONSerialization.data(withJSONObject: envelope, options: []) {
                    cont.resume(returning: data)
                } else {
                    cont.resume(throwing: T3WebSocketError.invalidResponse("Could not serialize Exit frame."))
                }
            } else if let sub = subscriptionsByRequestId.removeValue(forKey: reqId) {
                if requestIdByThreadId[sub.threadId] == reqId {
                    requestIdByThreadId.removeValue(forKey: sub.threadId)
                }
                if let waiters = syncWaitersByThreadId.removeValue(forKey: sub.threadId) {
                    let detail = (envelope["exit"] as? [String: Any]).map(describeExitFailure) ?? "Stream exited"
                    for waiter in waiters {
                        waiter.resume(throwing: T3WebSocketError.rpcFailed(detail))
                    }
                }
            }

        default:
            break
        }
    }

    // MARK: - Stream Projection & Entity Events

    private func handleStreamValues(_ values: [[String: Any]], for subscription: ActiveSubscription) {
        let threadId = subscription.threadId

        for item in values {
            let kind = item["kind"] as? String ?? ""
            if let seq = item["sequence"] as? Int {
                updateLatestSequence(seq, for: threadId)
            }

            switch kind {
            case "snapshot":
                snapshotsReceived += 1
                if let snapSeq = item["snapshotSequence"] as? Int {
                    updateLatestSequence(snapSeq, for: threadId)
                }
                handleReplacementSnapshot(item, threadId: threadId)

            case "synchronized":
                if var active = subscriptionsByRequestId[subscription.requestId] {
                    active.isSynchronized = true
                    subscriptionsByRequestId[subscription.requestId] = active
                }
                if let waiters = syncWaitersByThreadId.removeValue(forKey: threadId) {
                    for waiter in waiters {
                        waiter.resume()
                    }
                }

            case "event":
                guard let event = item["event"] as? [String: Any],
                      let eventType = event["type"] as? String,
                      let payload = event["payload"] as? [String: Any] else {
                    continue
                }
                handleEntityEvent(type: eventType, payload: payload, threadId: threadId)

            default:
                break
            }
        }
    }

    private func handleReplacementSnapshot(_ item: [String: Any], threadId: String) {
        // Reset per-thread in-flight projection caches while preserving `emittedTerminalRunIds`
        // so already-spoken replies are never emitted a second time after a replay gap.
        let threadRunIds = runThreadById.compactMap { ($0.value == threadId) ? $0.key : nil }
        for runId in threadRunIds {
            eligibleAssistantItemsByRunId.removeValue(forKey: runId)
            sawAssistantTurnItemByRunId.remove(runId)
            fallbackAssistantMessagesByRunId.removeValue(forKey: runId)
        }

        guard let projection = item["projection"] as? [String: Any] else { return }

        // Hydrate turnItems and messages BEFORE runs so completed runs in a replacement snapshot
        // have their assistant answer ready immediately.
        if let turnItems = projection["turnItems"] as? [[String: Any]] {
            for turnItem in turnItems {
                processTurnItem(turnItem)
            }
        }
        if let messages = projection["messages"] as? [[String: Any]] {
            for message in messages {
                processMessage(message)
            }
        }
        if let runs = projection["runs"] as? [[String: Any]] {
            for run in runs {
                processRun(run, threadId: threadId)
            }
        }
    }

    private func handleEntityEvent(type: String, payload: [String: Any], threadId: String) {
        switch type {
        case "run.created", "run.updated":
            // Verified live: entity is directly in `event.payload` (unwrapped).
            processRun(payload, threadId: threadId)

        case "turn-item.updated", "turn-item.created":
            processTurnItem(payload)

        case "message.updated", "message.created":
            processMessage(payload)

        default:
            break
        }
    }

    private func processTurnItem(_ payload: [String: Any]) {
        guard let itemType = payload["type"] as? String,
              itemType == "assistant_message",
              let runId = payload["runId"] as? String,
              !runId.isEmpty else {
            return
        }

        sawAssistantTurnItemByRunId.insert(runId)

        // Strict voice reply filter verified in WIRE_PROTOCOL.md:
        // exclude commentary, async mid-turn deliveries, streaming chunks, and non-completed items.
        let phase = payload["phase"] as? String
        if phase == "commentary" { return }

        let delivery = payload["delivery"] as? String
        if delivery == "async" { return }

        let streaming = payload["streaming"] as? Bool ?? false
        if streaming { return }

        let status = payload["status"] as? String
        guard status == "completed" else { return }

        let text = payload["text"] as? String ?? ""
        let itemId = payload["id"] as? String ?? payload["messageId"] as? String ?? UUID().uuidString
        let ordinal = payload["ordinal"] as? Int

        upsertItem(
            AssistantTurnItem(id: itemId, ordinal: ordinal, text: text),
            into: &eligibleAssistantItemsByRunId[runId, default: []]
        )
    }

    private func processMessage(_ payload: [String: Any]) {
        guard let role = payload["role"] as? String,
              role == "assistant",
              let runId = payload["runId"] as? String,
              !runId.isEmpty else {
            return
        }
        let streaming = payload["streaming"] as? Bool ?? false
        guard !streaming else { return }

        let text = payload["text"] as? String ?? ""
        let messageId = payload["id"] as? String ?? UUID().uuidString
        upsertItem(
            AssistantTurnItem(id: messageId, ordinal: nil, text: text),
            into: &fallbackAssistantMessagesByRunId[runId, default: []]
        )
    }

    private func processRun(_ payload: [String: Any], threadId: String) {
        guard let runId = payload["id"] as? String, !runId.isEmpty else { return }
        runThreadById[runId] = threadId

        if let userMessageId = payload["userMessageId"] as? String,
           trackedUserMessageIds.contains(userMessageId) {
            trackedRunIds.insert(runId)
        }

        guard trackedRunIds.contains(runId) else { return }
        guard let status = payload["status"] as? String else { return }

        switch status {
        case "queued":
            let position = payload["queuePosition"] as? Int
            let held = payload["queueHeld"] as? Bool ?? false
            let phase = RunPhaseEmitted.queued(position: position, held: held)
            if lastEmittedPhaseByRunId[runId] != phase && !emittedTerminalRunIds.contains(runId) {
                lastEmittedPhaseByRunId[runId] = phase
                emit(.queued(runId: runId, position: position, held: held))
            }

        case "preparing", "starting", "running":
            if lastEmittedPhaseByRunId[runId] != .working && !emittedTerminalRunIds.contains(runId) {
                lastEmittedPhaseByRunId[runId] = .working
                emit(.working(runId: runId))
            }

        case "waiting":
            if lastEmittedPhaseByRunId[runId] != .waitingForApproval && !emittedTerminalRunIds.contains(runId) {
                lastEmittedPhaseByRunId[runId] = .waitingForApproval
                emit(.waitingForApproval(runId: runId))
            }

        case "completed":
            // Deduplicate post-checkpoint duplicate `run.updated (completed)` per runId!
            guard emittedTerminalRunIds.insert(runId).inserted else { return }
            lastEmittedPhaseByRunId[runId] = .terminal
            let answer = assembledAnswer(for: runId)
            emit(.completed(runId: runId, answerText: answer))

        case "failed", "interrupted", "cancelled", "rolled_back":
            guard emittedTerminalRunIds.insert(runId).inserted else { return }
            lastEmittedPhaseByRunId[runId] = .terminal
            let reason = (payload["error"] as? String)
                ?? (payload["failureReason"] as? String)
                ?? (payload["reason"] as? String)
                ?? status
            emit(.failed(runId: runId, reason: reason))

        default:
            break
        }
    }

    private func assembledAnswer(for runId: String) -> String {
        let items: [AssistantTurnItem]
        if sawAssistantTurnItemByRunId.contains(runId) {
            items = eligibleAssistantItemsByRunId[runId] ?? []
        } else {
            items = fallbackAssistantMessagesByRunId[runId] ?? []
        }

        let ordered = items.sorted { lhs, rhs in
            switch (lhs.ordinal, rhs.ordinal) {
            case let (l?, r?): return l < r
            default: return false
            }
        }
        return ordered
            .map(\.text)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .joined(separator: "\n\n")
    }

    private func upsertItem(_ item: AssistantTurnItem, into list: inout [AssistantTurnItem]) {
        if let index = list.firstIndex(where: { $0.id == item.id }) {
            list[index] = item
        } else {
            list.append(item)
        }
    }

    private func updateLatestSequence(_ sequence: Int, for threadId: String) {
        if let existing = latestSequenceByThreadId[threadId] {
            if sequence > existing {
                latestSequenceByThreadId[threadId] = sequence
            }
        } else {
            latestSequenceByThreadId[threadId] = sequence
        }
    }

    private func emit(_ event: T3RunEvent) {
        for continuation in eventContinuations.values {
            continuation.yield(event)
        }
    }

    private func failInFlightRequests(with error: Error) {
        failPendingPongs(with: error)
        let unary = pendingUnary
        pendingUnary.removeAll()
        for continuation in unary.values {
            continuation.resume(throwing: error)
        }
        let waiters = syncWaitersByThreadId
        syncWaitersByThreadId.removeAll()
        for list in waiters.values {
            for continuation in list {
                continuation.resume(throwing: error)
            }
        }
    }

    private func failPendingPongs(with error: Error) {
        let waiters = pendingPongs
        pendingPongs.removeAll()
        for waiter in waiters {
            waiter.resume(throwing: error)
        }
    }

    private func stringValue(_ raw: Any?) -> String {
        if let s = raw as? String { return s }
        if let n = raw as? Int { return String(n) }
        if let raw { return String(describing: raw) }
        return ""
    }

    private func describeExitFailure(_ exit: [String: Any]) -> String {
        if let cause = exit["cause"] as? [[String: Any]], let first = cause.first {
            if let err = first["error"] {
                return "\(first["_tag"] ?? "Failure"): \(err)"
            }
            return "\(first["_tag"] ?? "Failure")"
        }
        return "\(exit["_tag"] ?? "UnknownExit")"
    }
}

// MARK: - T3PairedClient Facade

public actor T3PairedClient {
    public let auth: T3DPoPAuth
    public let webSocket: T3WebSocketClient

    public init(
        auth: T3DPoPAuth,
        webSocketFactory: any WebSocketFactory = URLSessionWebSocketFactory()
    ) {
        self.auth = auth
        self.webSocket = T3WebSocketClient(auth: auth, webSocketFactory: webSocketFactory)
    }

    public func discoverEnvironment(baseURL: URL) async throws -> T3EnvironmentDescriptor {
        try await auth.discoverEnvironment(baseURL: baseURL)
    }

    public func pair(input: T3PairingInput, clientLabel: String? = nil) async throws -> T3SessionCredentials {
        try await auth.pair(baseURL: input.baseURL, pairingCode: input.pairingCode, clientLabel: clientLabel)
    }

    public func connect() async throws {
        try await webSocket.connect()
    }

    public func disconnect() async {
        await webSocket.disconnect()
    }

    public func reconnectAndResubscribe() async throws {
        try await webSocket.reconnectAndResubscribe()
    }

    public func subscribeThread(threadId: String, afterSequence: Int? = nil) async throws -> String {
        try await webSocket.subscribeThread(threadId: threadId, afterSequence: afterSequence)
    }

    public func dispatchUserMessage(
        threadId: String,
        text: String,
        commandId: String = "cmd-\(UUID().uuidString.lowercased())",
        messageId: String = "msg-\(UUID().uuidString.lowercased())"
    ) async throws -> T3DispatchResult {
        try await webSocket.dispatchUserMessage(
            threadId: threadId,
            text: text,
            commandId: commandId,
            messageId: messageId
        )
    }

    public func makeEventStream() async -> AsyncStream<T3RunEvent> {
        await webSocket.makeEventStream()
    }
}
