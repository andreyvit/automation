import Foundation

// MARK: - Injectable WebSocket Transport

public protocol WebSocketConnection: Sendable {
    func send(text: String) async throws
    func receiveText() async throws -> String
    func close(code: Int, reason: String?) async
}

public protocol WebSocketFactory: Sendable {
    func connect(url: URL) async throws -> any WebSocketConnection
    func connect(url: URL, headers: [String: String]) async throws -> any WebSocketConnection
}

public extension WebSocketFactory {
    func connect(url: URL, headers: [String: String]) async throws -> any WebSocketConnection {
        try await connect(url: url)
    }
}

public final class URLSessionWebSocketConnection: WebSocketConnection, @unchecked Sendable {
    private let session: URLSession
    private let task: URLSessionWebSocketTask

    public init(url: URL, headers: [String: String] = [:], maximumMessageSize: Int = 16 * 1024 * 1024) {
        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = false
        let session = URLSession(configuration: config)
        var request = URLRequest(url: url)
        for (name, value) in headers {
            request.setValue(value, forHTTPHeaderField: name)
        }
        let task = session.webSocketTask(with: request)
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

    public func connect(url: URL, headers: [String: String]) async throws -> any WebSocketConnection {
        URLSessionWebSocketConnection(url: url, headers: headers)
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
    case commentary(threadId: String, runId: String, userMessageId: String, messageId: String, text: String)
    case queued(threadId: String, runId: String, userMessageId: String?, position: Int?, held: Bool)
    case working(threadId: String, runId: String, userMessageId: String?)
    case waitingForApproval(threadId: String, runId: String, userMessageId: String?)
    case completed(threadId: String, runId: String, userMessageId: String?, answerText: String, openURL: String? = nil, navigation: NavigatorDestination? = nil, messageId: String? = nil)
    case failed(threadId: String, runId: String, userMessageId: String?, reason: String)
    case disconnected(reason: String)
    case reconnected
    case authExpired
}

public struct T3DispatchResult: Sendable, Equatable {
    public let commandId: String
    public let messageId: String
    public let sequence: Int

    public let userMessageId: String?
    public let runId: String?

    public init(commandId: String, messageId: String, sequence: Int, userMessageId: String? = nil, runId: String? = nil) {
        self.userMessageId = userMessageId
        self.runId = runId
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
        let insertionIndex: Int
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

    private var connectionGeneration: UInt64 = 0
    private var connection: (any WebSocketConnection)?
    private var inFlightConnectGeneration: UInt64?
    private var connectWaitersByGeneration: [UInt64: [UUID: CheckedContinuation<Void, Error>]] = [:]
    private var receiveTask: Task<Void, Never>?
    private var reassembler = T3FrameReassembler()

    private var nextRequestId: Int = 1
    private var nextInsertionIndex: Int = 0
    private var pendingUnary: [String: CheckedContinuation<Data, Error>] = [:]
    private var pendingPongs: [UUID: CheckedContinuation<Void, Error>] = [:]

    private struct DesiredSubscription {
        var afterSequence: Int?
    }

    /// Desired thread subscriptions preserved across disconnects and failed reconnects.
    private var desiredSubscriptions: [String: DesiredSubscription] = [:]
    /// Live active Effect RPC subscription streams bound to the current socket only.
    private var subscriptionsByRequestId: [String: ActiveSubscription] = [:]
    private var requestIdByThreadId: [String: String] = [:]
    private var intentionallyInterruptedRequestIds: Set<String> = []
    private var syncWaitersByThreadId: [String: [UUID: CheckedContinuation<Void, Error>]] = [:]

    private static let maxCachedEntriesPerThread = 100
    private static let maxTrackedUserMessages = 500

    private var latestSequenceByThreadId: [String: Int] = [:]
    private var trackedUserMessageIds: Set<String> = []
    private var trackedUserMessageOrder: [String] = []
    private var trackedRunIds: Set<String> = []
    private var runThreadById: [String: String] = [:]
    private var runUserMessageIdById: [String: String] = [:]
    private var runOrderByThreadId: [String: [String]] = [:]
    private var lastEmittedPhaseByRunId: [String: RunPhaseEmitted] = [:]
    private var emittedTerminalRunIds: Set<String> = []
    private var terminalRunOrderByThreadId: [String: [String]] = [:]

    /// Strict voice-eligible `turn-item.updated` assistant messages per runId.
    /// Raw unclassified `message.updated` payloads are never used for voice playback.
    /// Bounded per-thread and cleared immediately when a run reaches a terminal state.
    private var eligibleAssistantItemsByRunId: [String: [AssistantTurnItem]] = [:]
    private var assistantRunOrderByThreadId: [String: [String]] = [:]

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

    public func desiredThreadIDs() -> Set<String> {
        Set(desiredSubscriptions.keys)
    }

    internal func cacheCounts() -> (eligibleAssistantRuns: Int, terminalRuns: Int, trackedRuns: Int) {
        (
            eligibleAssistantItemsByRunId.count,
            emittedTerminalRunIds.count,
            runThreadById.count
        )
    }

    public var isConnected: Bool {
        connection != nil
    }

    /// Connects to the T3 WebSocket, coalescing concurrent `connect()` callers onto one
    /// in-flight handshake so cold-launch races (e.g. `.task` + widget/Action Button launch)
    /// share a single ticket and socket without superseding each other.
    public func connect() async throws {
        try await connectInternal(forceReconnect: false)
    }

    private func connectInternal(forceReconnect: Bool) async throws {
        if !forceReconnect {
            if connection != nil {
                return
            }
            if let existingGeneration = inFlightConnectGeneration {
                try await waitForConnect(generation: existingGeneration)
                return
            }
        }

        // Fail any superseded in-flight connect waiters before bumping generation so no caller is ever stranded.
        failConnectWaiters(throughGeneration: connectionGeneration, with: CancellationError())

        // Bump generation immediately so any racing older connect() or disconnect() is cleanly invalidated.
        connectionGeneration &+= 1
        let myGeneration = connectionGeneration
        inFlightConnectGeneration = myGeneration
        await tearDownActiveConnection(reason: "Reconnecting")

        // If cancelled, disconnected, or superseded during teardown, wake EVERY coalesced waiter for `myGeneration`.
        guard connectionGeneration == myGeneration, !Task.isCancelled else {
            failConnectWaiters(forGeneration: myGeneration, with: CancellationError())
            throw CancellationError()
        }

        try await waitForConnect(generation: myGeneration, startHandshake: true)
    }

    private func runConnectHandshake(generation myGeneration: UInt64) async {
        let plan: T3WebSocketConnectPlan
        do {
            plan = try await connectPlanProvider()
        } catch T3AuthError.sessionExpired {
            if connectionGeneration == myGeneration {
                emit(.authExpired)
            }
            finishConnect(generation: myGeneration, result: .failure(T3WebSocketError.authExpired))
            return
        } catch T3AuthError.notPaired {
            if connectionGeneration == myGeneration {
                emit(.authExpired)
            }
            finishConnect(generation: myGeneration, result: .failure(T3WebSocketError.authExpired))
            return
        } catch {
            finishConnect(generation: myGeneration, result: .failure(error))
            return
        }

        // If disconnect() or a forced reconnect occurred while minting the plan, abort cleanly.
        guard connectionGeneration == myGeneration else {
            finishConnect(generation: myGeneration, result: .failure(CancellationError()))
            return
        }

        let ws: any WebSocketConnection
        do {
            ws = try await webSocketFactory.connect(url: plan.url)
        } catch {
            finishConnect(generation: myGeneration, result: .failure(error))
            return
        }

        // If disconnect() or a forced reconnect raced with socket setup, close this socket immediately.
        guard connectionGeneration == myGeneration else {
            await ws.close(code: 1000, reason: "Superseded")
            finishConnect(generation: myGeneration, result: .failure(CancellationError()))
            return
        }

        connection = ws
        reassembler.reset()
        receiveTask = Task {
            await self.receiveLoop(connection: ws, generation: myGeneration)
        }
        finishConnect(generation: myGeneration, result: .success(()))
    }

    private func waitForConnect(generation: UInt64, startHandshake: Bool = false) async throws {
        if !startHandshake, connectionGeneration == generation, connection != nil, inFlightConnectGeneration != generation {
            return
        }
        let waiterId = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    if startHandshake {
                        failConnectWaiters(forGeneration: generation, with: CancellationError())
                    }
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if !startHandshake, connectionGeneration == generation, connection != nil, inFlightConnectGeneration != generation {
                    continuation.resume()
                    return
                }
                guard inFlightConnectGeneration == generation else {
                    if startHandshake {
                        failConnectWaiters(forGeneration: generation, with: CancellationError())
                    }
                    continuation.resume(throwing: CancellationError())
                    return
                }
                connectWaitersByGeneration[generation, default: [:]][waiterId] = continuation
                if startHandshake {
                    Task { [weak self] in
                        await self?.runConnectHandshake(generation: generation)
                    }
                }
            }
        } onCancel: {
            Task { await self.cancelConnectWaiter(generation: generation, waiterId: waiterId) }
        }
    }

    private func cancelConnectWaiter(generation: UInt64, waiterId: UUID) {
        if let cont = connectWaitersByGeneration[generation]?.removeValue(forKey: waiterId) {
            if connectWaitersByGeneration[generation]?.isEmpty == true {
                connectWaitersByGeneration.removeValue(forKey: generation)
            }
            cont.resume(throwing: CancellationError())
        }
    }

    private func failConnectWaiters(forGeneration generation: UInt64, with error: Error) {
        if inFlightConnectGeneration == generation {
            inFlightConnectGeneration = nil
        }
        guard let waiters = connectWaitersByGeneration.removeValue(forKey: generation) else {
            return
        }
        for continuation in waiters.values {
            continuation.resume(throwing: error)
        }
    }

    private func failConnectWaiters(throughGeneration maxGeneration: UInt64, with error: Error) {
        if let active = inFlightConnectGeneration, active <= maxGeneration {
            inFlightConnectGeneration = nil
        }
        let abandonedKeys = connectWaitersByGeneration.keys.filter { $0 <= maxGeneration }
        for key in abandonedKeys {
            guard let waiters = connectWaitersByGeneration.removeValue(forKey: key) else { continue }
            for continuation in waiters.values {
                continuation.resume(throwing: error)
            }
        }
    }

    private func finishConnect(generation: UInt64, result: Result<Void, Error>) {
        if inFlightConnectGeneration == generation {
            inFlightConnectGeneration = nil
        }
        guard let waiters = connectWaitersByGeneration.removeValue(forKey: generation) else {
            return
        }
        for continuation in waiters.values {
            continuation.resume(with: result)
        }
    }

    public func disconnect() async {
        let abandonedGeneration = connectionGeneration
        connectionGeneration &+= 1
        failConnectWaiters(throughGeneration: abandonedGeneration, with: CancellationError())
        await tearDownActiveConnection(reason: "Disconnected")
        failConnectWaiters(throughGeneration: abandonedGeneration, with: CancellationError())
    }

    /// Tears down any active socket/in-flight connect and clears all per-server subscriptions,
    /// cursors, and cached run projection state for a fresh server pairing.
    public func resetForNewPairing() async {
        await disconnect()
        desiredSubscriptions.removeAll()
        latestSequenceByThreadId.removeAll()
        trackedUserMessageIds.removeAll()
        trackedUserMessageOrder.removeAll()
        trackedRunIds.removeAll()
        runThreadById.removeAll()
        runUserMessageIdById.removeAll()
        runOrderByThreadId.removeAll()
        lastEmittedPhaseByRunId.removeAll()
        emittedTerminalRunIds.removeAll()
        terminalRunOrderByThreadId.removeAll()
        eligibleAssistantItemsByRunId.removeAll()
        assistantRunOrderByThreadId.removeAll()
    }

    public func clearDesiredSubscriptions() {
        desiredSubscriptions.removeAll()
    }

    /// Reconnects the socket with a freshly minted WS ticket and re-subscribes all desired threads
    /// using their stored `afterSequence` cursors. A failed reconnect leaves `desiredSubscriptions` intact.
    public func reconnectAndResubscribe() async throws {
        try await connectInternal(forceReconnect: true)
        let threadsToRestore = Array(desiredSubscriptions.keys).sorted()
        for threadId in threadsToRestore {
            guard let desired = desiredSubscriptions[threadId] else {
                continue
            }
            let cursor = desired.afterSequence ?? latestSequenceByThreadId[threadId]
            _ = try await subscribeThread(threadId: threadId, afterSequence: cursor)
        }
        emit(.reconnected)
    }

    public func ping() async throws {
        guard connection != nil else {
            throw T3WebSocketError.notConnected
        }
        let waiterId = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                pendingPongs[waiterId] = continuation
                Task {
                    do {
                        try await self.sendEnvelope(["_tag": "Ping"])
                    } catch {
                        self.failPendingPong(id: waiterId, with: error)
                    }
                }
            }
        } onCancel: {
            Task { await self.cancelPendingPong(id: waiterId) }
        }
    }

    @discardableResult
    public func subscribeThread(threadId: String, afterSequence: Int? = nil) async throws -> String {
        let effectiveCursor: Int?
        if let afterSequence {
            effectiveCursor = afterSequence
        } else {
            effectiveCursor = desiredSubscriptions[threadId]?.afterSequence
        }
        desiredSubscriptions[threadId] = DesiredSubscription(afterSequence: effectiveCursor)

        guard connection != nil else {
            throw T3WebSocketError.notConnected
        }

        if let existingReqId = requestIdByThreadId.removeValue(forKey: threadId) {
            subscriptionsByRequestId.removeValue(forKey: existingReqId)
            intentionallyInterruptedRequestIds.insert(existingReqId)
            try? await sendEnvelope(["_tag": "Interrupt", "requestId": existingReqId])
            guard desiredSubscriptions[threadId] != nil else {
                throw CancellationError()
            }
        }

        let reqId = allocateRequestId()
        var payload: [String: Any] = [
            "threadId": threadId,
            "requestCompletionMarker": true,
            "acceptBoundedSnapshot": true,
        ]
        if let effectiveCursor {
            payload["afterSequence"] = effectiveCursor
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
        let waiterId = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if let currentReqId = requestIdByThreadId[threadId],
                   let currentSub = subscriptionsByRequestId[currentReqId],
                   currentSub.isSynchronized {
                    continuation.resume()
                    return
                }
                guard connection != nil, requestIdByThreadId[threadId] != nil else {
                    continuation.resume(throwing: T3WebSocketError.notConnected)
                    return
                }
                syncWaitersByThreadId[threadId, default: [:]][waiterId] = continuation
            }
        } onCancel: {
            Task { await self.cancelSyncWaiter(threadId: threadId, waiterId: waiterId) }
        }
    }

    public func unsubscribeThread(threadId: String) async throws {
        desiredSubscriptions.removeValue(forKey: threadId)
        failSyncWaiters(for: threadId, with: T3WebSocketError.connectionClosed("Unsubscribed"))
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
        recordTrackedUserMessage(messageId)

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
        recordTrackedUserMessage(messageId)
    }

    private func recordTrackedUserMessage(_ messageId: String) {
        if trackedUserMessageIds.insert(messageId).inserted {
            trackedUserMessageOrder.append(messageId)
            while trackedUserMessageOrder.count > Self.maxTrackedUserMessages {
                let oldest = trackedUserMessageOrder.removeFirst()
                trackedUserMessageIds.remove(oldest)
            }
        }
    }

    // MARK: - Connection Teardown & Cancellation Helpers

    private func tearDownActiveConnection(reason: String) async {
        receiveTask?.cancel()
        receiveTask = nil
        let ws = connection
        connection = nil
        reassembler.reset()
        failInFlightRequests(with: T3WebSocketError.connectionClosed(reason))
        subscriptionsByRequestId.removeAll()
        requestIdByThreadId.removeAll()
        intentionallyInterruptedRequestIds.removeAll()
        if let ws {
            await ws.close(code: 1000, reason: nil)
        }
    }

    private func cancelPendingPong(id: UUID) {
        if let cont = pendingPongs.removeValue(forKey: id) {
            cont.resume(throwing: CancellationError())
        }
    }

    private func failPendingPong(id: UUID, with error: Error) {
        if let cont = pendingPongs.removeValue(forKey: id) {
            cont.resume(throwing: error)
        }
    }

    private func cancelSyncWaiter(threadId: String, waiterId: UUID) {
        if let cont = syncWaitersByThreadId[threadId]?.removeValue(forKey: waiterId) {
            if syncWaitersByThreadId[threadId]?.isEmpty == true {
                syncWaitersByThreadId.removeValue(forKey: threadId)
            }
            cont.resume(throwing: CancellationError())
        }
    }

    private func cancelPendingUnary(requestId: String) {
        if let cont = pendingUnary.removeValue(forKey: requestId) {
            cont.resume(throwing: CancellationError())
        }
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

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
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
        } onCancel: {
            Task { await self.cancelPendingUnary(requestId: reqId) }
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

    private func receiveLoop(connection ws: any WebSocketConnection, generation: UInt64) async {
        while !Task.isCancelled {
            do {
                let rawText = try await ws.receiveText()
                guard self.connectionGeneration == generation else { break }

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
                    guard self.connectionGeneration == generation else { break }
                    try await handleEnvelope(envelope, generation: generation)
                }
            } catch {
                if !Task.isCancelled && self.connectionGeneration == generation {
                    await handleTransportFailure(error: error, connection: ws, generation: generation)
                }
                break
            }
        }
    }

    private func handleTransportFailure(
        error: Error,
        connection ws: any WebSocketConnection,
        generation: UInt64
    ) async {
        guard self.connectionGeneration == generation else { return }
        let reason = error.localizedDescription
        self.connection = nil
        reassembler.reset()
        subscriptionsByRequestId.removeAll()
        requestIdByThreadId.removeAll()
        intentionallyInterruptedRequestIds.removeAll()
        failInFlightRequests(with: T3WebSocketError.connectionClosed(reason))
        emit(.disconnected(reason: reason))
        await ws.close(code: 1006, reason: nil)
    }

    private func handleEnvelope(_ envelope: [String: Any], generation: UInt64) async throws {
        guard let tag = envelope["_tag"] as? String else { return }

        switch tag {
        case "Pong":
            // Unsolicited 20s heartbeats & Ping responses both land here.
            pongsReceived += 1
            let waiters = pendingPongs
            pendingPongs.removeAll()
            for waiter in waiters.values {
                waiter.resume()
            }

        case "Chunk":
            let reqId = stringValue(envelope["requestId"])
            chunksReceived += 1
            // Mandatory Effect RPC Ack on every Chunk; if Ack fails, propagate transport failure
            // immediately and NEVER process stream values (including `synchronized`).
            if !reqId.isEmpty {
                try await sendEnvelope(["_tag": "Ack", "requestId": reqId])
                guard self.connectionGeneration == generation else { return }
                acksSent += 1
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
                let detail = (envelope["exit"] as? [String: Any]).map(describeExitFailure) ?? "Stream exited"
                failSyncWaiters(for: sub.threadId, with: T3WebSocketError.rpcFailed(detail))
                // Unexpected server-side stream close: notify listeners so they clear subscription
                // state and trigger bounded reconnect/resubscribe instead of waiting forever.
                emit(.disconnected(reason: "subscription stream ended (\(sub.threadId)): \(detail)"))
            }

        default:
            break
        }
    }

    // MARK: - Stream Projection & Entity Events

    private func handleStreamValues(_ values: [[String: Any]], for subscription: ActiveSubscription) {
        let threadId = subscription.threadId
        // Fence stream values and synchronization markers strictly by the thread's current requestId
        // so a superseded subscription can NEVER satisfy a newer subscription's synchronization waiter!
        guard requestIdByThreadId[threadId] == subscription.requestId else {
            return
        }

        for item in values {
            guard requestIdByThreadId[threadId] == subscription.requestId else {
                return
            }
            let kind = item["kind"] as? String ?? ""

            switch kind {
            case "snapshot":
                snapshotsReceived += 1
                if let snapSeq = item["snapshotSequence"] as? Int {
                    // Replacement snapshot authoritative cursor: REPLACE rather than max().
                    replaceLatestSequence(snapSeq, for: threadId)
                }
                handleReplacementSnapshot(item, threadId: threadId)

            case "synchronized":
                if var active = subscriptionsByRequestId[subscription.requestId] {
                    active.isSynchronized = true
                    subscriptionsByRequestId[subscription.requestId] = active
                }
                if let waiters = syncWaitersByThreadId.removeValue(forKey: threadId) {
                    for waiter in waiters.values {
                        waiter.resume()
                    }
                }

            case "event":
                if let seq = item["sequence"] as? Int {
                    advanceLatestSequence(seq, for: threadId)
                }
                guard let event = item["event"] as? [String: Any],
                      let eventType = event["type"] as? String,
                      let payload = event["payload"] as? [String: Any] else {
                    continue
                }
                handleEntityEvent(type: eventType, payload: payload, threadId: threadId)

            default:
                if let seq = item["sequence"] as? Int {
                    advanceLatestSequence(seq, for: threadId)
                }
            }
        }
    }

    private func handleReplacementSnapshot(_ item: [String: Any], threadId: String) {
        // Reset per-thread in-flight projection caches while preserving `emittedTerminalRunIds`
        // so already-spoken replies are never emitted a second time after a replay gap.
        let threadRunIds = runThreadById.compactMap { ($0.value == threadId) ? $0.key : nil }
        for runId in threadRunIds {
            eligibleAssistantItemsByRunId.removeValue(forKey: runId)
        }
        if let bufferedRunIds = assistantRunOrderByThreadId.removeValue(forKey: threadId) {
            for runId in bufferedRunIds {
                eligibleAssistantItemsByRunId.removeValue(forKey: runId)
            }
        }

        guard let projection = item["projection"] as? [String: Any] else { return }

        // Hydrate ONLY classified `turnItems` (never unclassified raw `messages`) before processing `runs`.
        if let turnItems = projection["turnItems"] as? [[String: Any]] {
            for turnItem in turnItems {
                processTurnItem(turnItem, threadId: threadId)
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
            processTurnItem(payload, threadId: threadId)

        default:
            break
        }
    }

    private func processTurnItem(_ payload: [String: Any], threadId: String) {
        let itemId = (payload["id"] as? String) ?? (payload["messageId"] as? String)
        let runId = payload["runId"] as? String
        guard let itemType = payload["type"] as? String,
              itemType == "assistant_message",
              let runId,
              !runId.isEmpty else {
            if let itemId {
                if let runId, !runId.isEmpty {
                    evictItem(id: itemId, forRunId: runId)
                } else {
                    evictItemFromAllRuns(id: itemId)
                }
            }
            return
        }

        // Do not retain assistant item text for already-completed runs.
        guard !emittedTerminalRunIds.contains(runId) else {
            eligibleAssistantItemsByRunId.removeValue(forKey: runId)
            return
        }

        // Strict voice reply filter verified in WIRE_PROTOCOL.md:
        // - explicit `streaming == false` (not nil, not true)
        // - `status == "completed"`
        // - `phase != "commentary"`
        // - `delivery != "async"`
        let phase = payload["phase"] as? String
        let delivery = payload["delivery"] as? String
        let streaming = payload["streaming"] as? Bool
        let status = payload["status"] as? String

        let isEligible = (phase != "commentary")
            && (delivery != "async")
            && (streaming == false)
            && (status == "completed")

        guard isEligible else {
            // If a later update disqualifies a previously eligible item, evict it immediately.
            if let itemId {
                evictItem(id: itemId, forRunId: runId)
            }
            return
        }

        let resolvedId = itemId ?? UUID().uuidString
        let text = payload["text"] as? String ?? ""
        let ordinal = payload["ordinal"] as? Int
        let insertionIndex = nextInsertionIndex
        nextInsertionIndex += 1

        var items = eligibleAssistantItemsByRunId[runId] ?? []
        upsertItem(
            AssistantTurnItem(id: resolvedId, ordinal: ordinal, insertionIndex: insertionIndex, text: text),
            into: &items
        )
        if items.count > Self.maxCachedEntriesPerThread {
            items.removeFirst(items.count - Self.maxCachedEntriesPerThread)
        }
        eligibleAssistantItemsByRunId[runId] = items

        var runOrder = assistantRunOrderByThreadId[threadId] ?? []
        if !runOrder.contains(runId) {
            runOrder.append(runId)
        }
        while runOrder.count > Self.maxCachedEntriesPerThread {
            let evictedRunId = runOrder.removeFirst()
            eligibleAssistantItemsByRunId.removeValue(forKey: evictedRunId)
        }
        assistantRunOrderByThreadId[threadId] = runOrder
    }

    private func processRun(_ payload: [String: Any], threadId: String) {
        guard let runId = payload["id"] as? String, !runId.isEmpty else { return }
        let isNewRun = (runThreadById[runId] == nil)
        runThreadById[runId] = threadId
        if isNewRun {
            recordRunOrder(runId: runId, threadId: threadId)
        }

        if let userMessageId = payload["userMessageId"] as? String, !userMessageId.isEmpty {
            runUserMessageIdById[runId] = userMessageId
            if trackedUserMessageIds.contains(userMessageId) {
                trackedRunIds.insert(runId)
            }
        }

        guard let status = payload["status"] as? String else { return }

        // Clear buffered assistant text even for untracked desktop runs once they finish!
        let isTerminalStatus = (status == "completed" || status == "failed" || status == "interrupted" || status == "cancelled" || status == "rolled_back")
        guard trackedRunIds.contains(runId) else {
            if isTerminalStatus {
                clearAssistantItems(forRunId: runId, threadId: threadId)
            }
            return
        }

        let userMessageId = runUserMessageIdById[runId]

        switch status {
        case "queued":
            let position = payload["queuePosition"] as? Int
            let held = payload["queueHeld"] as? Bool ?? false
            let phase = RunPhaseEmitted.queued(position: position, held: held)
            if lastEmittedPhaseByRunId[runId] != phase && !emittedTerminalRunIds.contains(runId) {
                lastEmittedPhaseByRunId[runId] = phase
                emit(.queued(threadId: threadId, runId: runId, userMessageId: userMessageId, position: position, held: held))
            }

        case "preparing", "starting", "running":
            if lastEmittedPhaseByRunId[runId] != .working && !emittedTerminalRunIds.contains(runId) {
                lastEmittedPhaseByRunId[runId] = .working
                emit(.working(threadId: threadId, runId: runId, userMessageId: userMessageId))
            }

        case "waiting":
            if lastEmittedPhaseByRunId[runId] != .waitingForApproval && !emittedTerminalRunIds.contains(runId) {
                lastEmittedPhaseByRunId[runId] = .waitingForApproval
                emit(.waitingForApproval(threadId: threadId, runId: runId, userMessageId: userMessageId))
            }

        case "completed":
            // Deduplicate post-checkpoint duplicate `run.updated (completed)` per runId!
            guard emittedTerminalRunIds.insert(runId).inserted else { return }
            lastEmittedPhaseByRunId[runId] = .terminal
            let answer = assembledAnswer(for: runId)
            clearAssistantItems(forRunId: runId, threadId: threadId)
            recordTerminalRun(runId: runId, threadId: threadId)
            emit(.completed(threadId: threadId, runId: runId, userMessageId: userMessageId, answerText: answer))

        case "failed", "interrupted", "cancelled", "rolled_back":
            guard emittedTerminalRunIds.insert(runId).inserted else { return }
            lastEmittedPhaseByRunId[runId] = .terminal
            clearAssistantItems(forRunId: runId, threadId: threadId)
            recordTerminalRun(runId: runId, threadId: threadId)
            let reason = (payload["error"] as? String)
                ?? (payload["failureReason"] as? String)
                ?? (payload["reason"] as? String)
                ?? status
            emit(.failed(threadId: threadId, runId: runId, userMessageId: userMessageId, reason: reason))

        default:
            break
        }
    }

    private func clearAssistantItems(forRunId runId: String, threadId: String) {
        eligibleAssistantItemsByRunId.removeValue(forKey: runId)
        if var order = assistantRunOrderByThreadId[threadId] {
            order.removeAll { $0 == runId }
            if order.isEmpty {
                assistantRunOrderByThreadId.removeValue(forKey: threadId)
            } else {
                assistantRunOrderByThreadId[threadId] = order
            }
        }
    }

    private func recordTerminalRun(runId: String, threadId: String) {
        var order = terminalRunOrderByThreadId[threadId] ?? []
        order.append(runId)
        while order.count > Self.maxCachedEntriesPerThread {
            let evicted = order.removeFirst()
            emittedTerminalRunIds.remove(evicted)
            lastEmittedPhaseByRunId.removeValue(forKey: evicted)
            runThreadById.removeValue(forKey: evicted)
            runUserMessageIdById.removeValue(forKey: evicted)
            trackedRunIds.remove(evicted)
            eligibleAssistantItemsByRunId.removeValue(forKey: evicted)
        }
        terminalRunOrderByThreadId[threadId] = order
    }

    private func recordRunOrder(runId: String, threadId: String) {
        var order = runOrderByThreadId[threadId] ?? []
        order.append(runId)
        let cap = Self.maxCachedEntriesPerThread * 2
        if order.count > cap {
            var remaining: [String] = []
            remaining.reserveCapacity(order.count)
            var toDrop = order.count - cap
            for candidate in order {
                let isActiveTracked = trackedRunIds.contains(candidate) && !emittedTerminalRunIds.contains(candidate)
                if toDrop > 0 && !isActiveTracked {
                    runThreadById.removeValue(forKey: candidate)
                    runUserMessageIdById.removeValue(forKey: candidate)
                    lastEmittedPhaseByRunId.removeValue(forKey: candidate)
                    trackedRunIds.remove(candidate)
                    eligibleAssistantItemsByRunId.removeValue(forKey: candidate)
                    toDrop -= 1
                } else {
                    remaining.append(candidate)
                }
            }
            order = remaining
        }
        runOrderByThreadId[threadId] = order
    }

    private func assembledAnswer(for runId: String) -> String {
        let items = eligibleAssistantItemsByRunId[runId] ?? []
        let ordered = items.sorted { lhs, rhs in
            switch (lhs.ordinal, rhs.ordinal) {
            case let (l?, r?) where l != r:
                return l < r
            default:
                return lhs.insertionIndex < rhs.insertionIndex
            }
        }
        return ordered
            .map(\.text)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .joined(separator: "\n\n")
    }

    private func upsertItem(_ item: AssistantTurnItem, into list: inout [AssistantTurnItem]) {
        if let index = list.firstIndex(where: { $0.id == item.id }) {
            let preservedIndex = list[index].insertionIndex
            list[index] = AssistantTurnItem(
                id: item.id,
                ordinal: item.ordinal,
                insertionIndex: preservedIndex,
                text: item.text
            )
        } else {
            list.append(item)
        }
    }

    private func evictItem(id: String, forRunId runId: String) {
        guard var list = eligibleAssistantItemsByRunId[runId] else { return }
        list.removeAll { $0.id == id }
        if list.isEmpty {
            eligibleAssistantItemsByRunId.removeValue(forKey: runId)
        } else {
            eligibleAssistantItemsByRunId[runId] = list
        }
    }

    private func evictItemFromAllRuns(id: String) {
        for runId in Array(eligibleAssistantItemsByRunId.keys) {
            evictItem(id: id, forRunId: runId)
        }
    }

    private func replaceLatestSequence(_ sequence: Int, for threadId: String) {
        latestSequenceByThreadId[threadId] = sequence
        if desiredSubscriptions[threadId] != nil {
            desiredSubscriptions[threadId] = DesiredSubscription(afterSequence: sequence)
        }
    }

    private func advanceLatestSequence(_ sequence: Int, for threadId: String) {
        let updated: Int
        if let existing = latestSequenceByThreadId[threadId] {
            updated = max(existing, sequence)
        } else {
            updated = sequence
        }
        latestSequenceByThreadId[threadId] = updated
        if desiredSubscriptions[threadId] != nil {
            desiredSubscriptions[threadId] = DesiredSubscription(afterSequence: updated)
        }
    }

    private func emit(_ event: T3RunEvent) {
        for continuation in eventContinuations.values {
            continuation.yield(event)
        }
    }

    private func failSyncWaiters(for threadId: String, with error: Error) {
        if let waiters = syncWaitersByThreadId.removeValue(forKey: threadId) {
            for waiter in waiters.values {
                waiter.resume(throwing: error)
            }
        }
    }

    private func failInFlightRequests(with error: Error) {
        let pongs = pendingPongs
        pendingPongs.removeAll()
        for waiter in pongs.values {
            waiter.resume(throwing: error)
        }

        let unary = pendingUnary
        pendingUnary.removeAll()
        for continuation in unary.values {
            continuation.resume(throwing: error)
        }

        let waitersByThread = syncWaitersByThreadId
        syncWaitersByThreadId.removeAll()
        for waiters in waitersByThread.values {
            for continuation in waiters.values {
                continuation.resume(throwing: error)
            }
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

    public func verifyPairedEnvironment() async throws -> T3EnvironmentDescriptor {
        try await auth.verifyPairedEnvironment()
    }

    public func pair(input: T3PairingInput, clientLabel: String? = nil) async throws -> T3SessionCredentials {
        let credentials = try await auth.pair(
            baseURL: input.baseURL,
            pairingCode: input.pairingCode,
            clientLabel: clientLabel
        )
        await webSocket.resetForNewPairing()
        return credentials
    }

    public var isConnected: Bool {
        get async {
            await webSocket.isConnected
        }
    }

    public func connect() async throws {
        try await webSocket.connect()
    }

    public func disconnect() async {
        await webSocket.disconnect()
    }

    public func reconnectAndResubscribe() async throws {
        _ = try await auth.verifyPairedEnvironment()
        try await webSocket.reconnectAndResubscribe()
    }

    public func subscribeThread(threadId: String, afterSequence: Int? = nil) async throws -> String {
        try await webSocket.subscribeThread(threadId: threadId, afterSequence: afterSequence)
    }

    public func waitUntilSynchronized(threadId: String) async throws {
        try await webSocket.waitUntilSynchronized(threadId: threadId)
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

    public func unsubscribeThread(threadId: String) async throws {
        try await webSocket.unsubscribeThread(threadId: threadId)
    }

    public func makeEventStream() async -> AsyncStream<T3RunEvent> {
        await webSocket.makeEventStream()
    }
}
