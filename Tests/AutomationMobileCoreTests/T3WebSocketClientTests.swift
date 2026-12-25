import Foundation
import XCTest
@testable import AutomationMobileCore

private enum MockSocketError: Error, LocalizedError {
    case closed
    case ackWriteFailed
    case connectFailed

    var errorDescription: String? {
        switch self {
        case .closed: return "Mock socket closed"
        case .ackWriteFailed: return "Mock ack write failed"
        case .connectFailed: return "Mock connect failed"
        }
    }
}

private actor MockWebSocketConnection: WebSocketConnection {
    private var incomingQueue: [Result<String, Error>] = []
    private var receiveWaiters: [CheckedContinuation<String, Error>] = []
    private var sentFrames: [String] = []
    private var onSend: (@Sendable (String) async throws -> Void)?
    private var onClose: (@Sendable () async -> Void)?
    private var closed = false
    private(set) var closeCallCount: Int = 0

    func setOnSend(_ handler: @escaping @Sendable (String) async throws -> Void) {
        self.onSend = handler
    }

    func setOnClose(_ handler: @escaping @Sendable () async -> Void) {
        self.onClose = handler
    }

    func enqueueIncoming(_ text: String) {
        if let waiter = receiveWaiters.first {
            receiveWaiters.removeFirst()
            waiter.resume(returning: text)
        } else {
            incomingQueue.append(.success(text))
        }
    }

    func failIncoming(_ error: Error = MockSocketError.closed) {
        closed = true
        if !receiveWaiters.isEmpty {
            let waiters = receiveWaiters
            receiveWaiters.removeAll()
            for waiter in waiters {
                waiter.resume(throwing: error)
            }
        } else {
            incomingQueue.append(.failure(error))
        }
    }

    func send(text: String) async throws {
        if closed {
            throw MockSocketError.closed
        }
        if let onSend {
            try await onSend(text)
        }
        sentFrames.append(text)
    }

    func receiveText() async throws -> String {
        if !incomingQueue.isEmpty {
            let next = incomingQueue.removeFirst()
            return try next.get()
        }
        if closed {
            throw MockSocketError.closed
        }
        return try await withCheckedThrowingContinuation { cont in
            receiveWaiters.append(cont)
        }
    }

    func close(code: Int, reason: String?) async {
        closeCallCount += 1
        failIncoming(MockSocketError.closed)
        if let onClose {
            await onClose()
        }
    }

    func sentJSONFrames() -> [[String: Any]] {
        sentFrames.compactMap { frame in
            guard let data = frame.data(using: .utf8),
                  let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return nil
            }
            return dict
        }
    }
}

private actor MockWebSocketFactory: WebSocketFactory {
    enum Step {
        case connection(MockWebSocketConnection, delayNanoseconds: UInt64 = 0)
        case failure(Error)
    }

    private var steps: [Step]
    private var connectedURLs: [URL] = []

    init(_ connections: [MockWebSocketConnection]) {
        self.steps = connections.map { .connection($0) }
    }

    init(steps: [Step]) {
        self.steps = steps
    }

    func connect(url: URL) async throws -> any WebSocketConnection {
        connectedURLs.append(url)
        guard !steps.isEmpty else {
            throw MockSocketError.closed
        }
        switch steps.removeFirst() {
        case .connection(let conn, let delay):
            if delay > 0 {
                try await Task.sleep(nanoseconds: delay)
            }
            return conn
        case .failure(let error):
            throw error
        }
    }

    func urls() -> [URL] {
        connectedURLs
    }
}

final class T3WebSocketClientTests: XCTestCase {
    private func jsonString(_ object: Any) -> String {
        let data = try! JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self)
    }

    private func makeDummyPlan(index: Int = 1) -> T3WebSocketConnectPlan {
        T3WebSocketConnectPlan(
            url: URL(string: "wss://example-host.ts.net/ws?orchestrationProtocol=2&wsTicket=t\(index)&dpop=p\(index)&ackWindow=4&frameParts=1")!,
            ticket: "t\(index)",
            ticketExpiresAt: Date().addingTimeInterval(300),
            upgradeProof: "p\(index)",
            environmentId: "env-001"
        )
    }

    private func waitForCondition(
        timeoutNanoseconds: UInt64 = 2_000_000_000,
        _ condition: @escaping () async -> Bool
    ) async -> Bool {
        let deadline = DispatchTime.now().uptimeNanoseconds + timeoutNanoseconds
        while DispatchTime.now().uptimeNanoseconds < deadline {
            if await condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return await condition()
    }

    func testChunkAcksSplitFrameReassemblyUnsolicitedPongAndInterruptCleanup() async throws {
        let socket = MockWebSocketConnection()
        let factory = MockWebSocketFactory([socket])
        let client = T3WebSocketClient(connectPlanProvider: { self.makeDummyPlan() }, webSocketFactory: factory)

        try await client.connect()
        let subReqId = try await client.subscribeThread(threadId: "thread-chief")

        // Unsolicited Pong heartbeat arrives before anything else — must be counted and ignored safely.
        await socket.enqueueIncoming(jsonString(["_tag": "Pong"]))

        // Send a split frame (`\u{001e}` prefix across parts + final part) carrying snapshot + synchronized.
        let snapshotChunk = jsonString([
            "_tag": "Chunk",
            "requestId": subReqId,
            "values": [
                [
                    "kind": "snapshot",
                    "snapshotSequence": 100,
                    "hasMoreHistory": false,
                    "projection": [
                        "runs": [],
                        "turnItems": [],
                        "messages": [],
                    ],
                ],
                ["kind": "synchronized"],
            ],
        ])
        let splitSize = max(1, snapshotChunk.count / 4)
        var cursor = snapshotChunk.startIndex
        var parts: [String] = []
        while cursor < snapshotChunk.endIndex {
            let next = snapshotChunk.index(cursor, offsetBy: splitSize, limitedBy: snapshotChunk.endIndex) ?? snapshotChunk.endIndex
            parts.append(String(snapshotChunk[cursor..<next]))
            cursor = next
        }
        XCTAssertGreaterThanOrEqual(parts.count, 3)
        for part in parts.dropLast() {
            await socket.enqueueIncoming("\u{001e}" + part)
        }
        await socket.enqueueIncoming(parts.last!)

        try await client.waitUntilSynchronized(threadId: "thread-chief")

        // Send 11 more chunks (exceeding MAX_PENDING_CHUNKS = 8) to verify mandatory per-chunk Ack.
        for seq in 101...111 {
            await socket.enqueueIncoming(jsonString([
                "_tag": "Chunk",
                "requestId": subReqId,
                "values": [
                    [
                        "kind": "event",
                        "sequence": seq,
                        "event": [
                            "type": "thread.metadata-updated",
                            "payload": ["id": "thread-chief"],
                        ],
                    ],
                ],
            ]))
        }

        let gotAllAcks = await waitForCondition {
            let m = await client.metrics()
            return m.chunksReceived == 12 && m.acksSent == 12
        }
        XCTAssertTrue(gotAllAcks)

        let metrics = await client.metrics()
        XCTAssertEqual(metrics.pongsReceived, 1)
        XCTAssertEqual(metrics.snapshotsReceived, 1)
        XCTAssertEqual(metrics.splitFramePartsSeen, parts.count - 1)
        let latestSeq = await client.latestSequence(for: "thread-chief")
        XCTAssertEqual(latestSeq, 111)

        // Verify Ack frames on wire.
        let sent = await socket.sentJSONFrames()
        let ackFrames = sent.filter { ($0["_tag"] as? String) == "Ack" && ($0["requestId"] as? String) == subReqId }
        XCTAssertEqual(ackFrames.count, 12)

        // Unsubscribe -> sends Interrupt and ignores Exit(Failure / Interrupt) cleanly.
        try await client.unsubscribeThread(threadId: "thread-chief")
        await socket.enqueueIncoming(jsonString([
            "_tag": "Exit",
            "requestId": subReqId,
            "exit": [
                "_tag": "Failure",
                "cause": [["_tag": "Interrupt"]],
            ],
        ]))

        let sentAfter = await socket.sentJSONFrames()
        XCTAssertTrue(sentAfter.contains { ($0["_tag"] as? String) == "Interrupt" && ($0["requestId"] as? String) == subReqId })
        await client.disconnect()
    }

    func testRunCorrelationFilteringDeduplicationWithSentinelAndEventMetadata() async throws {
        let socket = MockWebSocketConnection()
        await socket.setOnSend { text in
            guard let data = text.data(using: .utf8),
                  let frame = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  (frame["_tag"] as? String) == "Request",
                  (frame["tag"] as? String) == "orchestration.dispatchCommand",
                  let reqId = frame["id"] as? String else {
                return
            }
            let exit = try! JSONSerialization.data(withJSONObject: [
                "_tag": "Exit",
                "requestId": reqId,
                "exit": ["_tag": "Success", "value": ["sequence": 500]],
            ])
            await socket.enqueueIncoming(String(decoding: exit, as: UTF8.self))
        }

        let factory = MockWebSocketFactory([socket])
        let client = T3WebSocketClient(connectPlanProvider: { self.makeDummyPlan() }, webSocketFactory: factory)
        let stream = await client.makeEventStream()

        try await client.connect()
        let subReqId = try await client.subscribeThread(threadId: "thread-chief")

        let dispatch = try await client.dispatchUserMessage(
            threadId: "thread-chief",
            text: "Check my calendar",
            commandId: "cmd-001",
            messageId: "msg-001"
        )
        XCTAssertEqual(dispatch.sequence, 500)

        // Track a sentinel second message so we prove no duplicate `.completed` arrived before it.
        await client.trackUserMessage(messageId: "msg-sentinel")

        // Verify dispatch command payload fields.
        let sentFrames = await socket.sentJSONFrames()
        let dispatchFrame = try XCTUnwrap(
            sentFrames.first { ($0["tag"] as? String) == "orchestration.dispatchCommand" }
        )
        let payload = try XCTUnwrap(dispatchFrame["payload"] as? [String: Any])
        XCTAssertEqual(payload["type"] as? String, "message.dispatch")
        XCTAssertEqual(payload["createdBy"] as? String, "user")
        XCTAssertEqual(payload["creationSource"] as? String, "mobile")
        XCTAssertEqual(payload["commandId"] as? String, "cmd-001")
        XCTAssertEqual(payload["messageId"] as? String, "msg-001")
        XCTAssertEqual((payload["dispatchMode"] as? [String: Any])?["type"] as? String, "queue_after_active")

        let collectorTask = Task<[T3RunEvent], Never> {
            var collected: [T3RunEvent] = []
            for await event in stream {
                collected.append(event)
                if case .completed(_, let runId, _, _, _, _, _) = event, runId == "run-sentinel" {
                    break
                }
            }
            return collected
        }

        await socket.enqueueIncoming(jsonString([
            "_tag": "Chunk",
            "requestId": subReqId,
            "values": [
                // Unrelated run for a different messageId — must NOT emit any events!
                [
                    "kind": "event",
                    "sequence": 501,
                    "event": [
                        "type": "run.created",
                        "payload": [
                            "id": "run-unrelated",
                            "status": "running",
                            "userMessageId": "msg-other",
                        ],
                    ],
                ],
                // Our run starts queued while thread is busy.
                [
                    "kind": "event",
                    "sequence": 502,
                    "event": [
                        "type": "run.created",
                        "payload": [
                            "id": "run-001",
                            "status": "queued",
                            "queuePosition": 1,
                            "queueHeld": true,
                            "userMessageId": "msg-001",
                        ],
                    ],
                ],
                // Promoted to starting, then running (only one .working event emitted).
                [
                    "kind": "event",
                    "sequence": 503,
                    "event": [
                        "type": "run.updated",
                        "payload": [
                            "id": "run-001",
                            "status": "starting",
                            "userMessageId": "msg-001",
                        ],
                    ],
                ],
                [
                    "kind": "event",
                    "sequence": 504,
                    "event": [
                        "type": "run.updated",
                        "payload": [
                            "id": "run-001",
                            "status": "running",
                        ],
                    ],
                ],
                // Approval pause -> waitingForApproval (preserves cached userMessageId even when omitted).
                [
                    "kind": "event",
                    "sequence": 505,
                    "event": [
                        "type": "run.updated",
                        "payload": [
                            "id": "run-001",
                            "status": "waiting",
                        ],
                    ],
                ],
                // Reasoning, commentary, async, streaming, and missing-streaming items — ALL MUST BE SKIPPED!
                [
                    "kind": "event",
                    "sequence": 506,
                    "event": [
                        "type": "turn-item.updated",
                        "payload": [
                            "id": "ti-reason",
                            "type": "reasoning",
                            "runId": "run-001",
                            "status": "completed",
                            "streaming": false,
                            "text": "Internal thought",
                        ],
                    ],
                ],
                [
                    "kind": "event",
                    "sequence": 507,
                    "event": [
                        "type": "turn-item.updated",
                        "payload": [
                            "id": "ti-commentary",
                            "type": "assistant_message",
                            "runId": "run-001",
                            "phase": "commentary",
                            "status": "completed",
                            "streaming": false,
                            "text": "Let me check that for you...",
                        ],
                    ],
                ],
                [
                    "kind": "event",
                    "sequence": 508,
                    "event": [
                        "type": "turn-item.updated",
                        "payload": [
                            "id": "ti-async",
                            "type": "assistant_message",
                            "runId": "run-001",
                            "delivery": "async",
                            "status": "completed",
                            "streaming": false,
                            "text": "Background update",
                        ],
                    ],
                ],
                [
                    "kind": "event",
                    "sequence": 509,
                    "event": [
                        "type": "turn-item.updated",
                        "payload": [
                            "id": "ti-streaming",
                            "type": "assistant_message",
                            "runId": "run-001",
                            "phase": "final_answer",
                            "status": "completed",
                            "streaming": true,
                            "text": "Still streaming...",
                        ],
                    ],
                ],
                [
                    "kind": "event",
                    "sequence": 510,
                    "event": [
                        "type": "turn-item.updated",
                        "payload": [
                            "id": "ti-missing-streaming",
                            "type": "assistant_message",
                            "runId": "run-001",
                            "phase": "final_answer",
                            "status": "completed",
                            "text": "Missing streaming flag must be rejected",
                        ],
                    ],
                ],
                // Item that starts eligible then gets reclassified to commentary -> MUST BE EVICTED!
                [
                    "kind": "event",
                    "sequence": 511,
                    "event": [
                        "type": "turn-item.updated",
                        "payload": [
                            "id": "ti-reclassified",
                            "type": "assistant_message",
                            "runId": "run-001",
                            "status": "completed",
                            "streaming": false,
                            "ordinal": 1,
                            "text": "Initially unclassified",
                        ],
                    ],
                ],
                [
                    "kind": "event",
                    "sequence": 512,
                    "event": [
                        "type": "turn-item.updated",
                        "payload": [
                            "id": "ti-reclassified",
                            "type": "assistant_message",
                            "runId": "run-001",
                            "phase": "commentary",
                            "status": "completed",
                            "streaming": false,
                            "ordinal": 1,
                            "text": "Initially unclassified",
                        ],
                    ],
                ],
                // The real final spoken reply!
                [
                    "kind": "event",
                    "sequence": 513,
                    "event": [
                        "type": "turn-item.updated",
                        "payload": [
                            "id": "ti-final",
                            "type": "assistant_message",
                            "runId": "run-001",
                            "phase": "final_answer",
                            "status": "completed",
                            "streaming": false,
                            "ordinal": 2,
                            "text": "Your calendar is clear until 3 PM.",
                        ],
                    ],
                ],
                // First terminal completed event.
                [
                    "kind": "event",
                    "sequence": 514,
                    "event": [
                        "type": "run.updated",
                        "payload": [
                            "id": "run-001",
                            "status": "completed",
                            "userMessageId": "msg-001",
                        ],
                    ],
                ],
                // Duplicate post-checkpoint terminal completed event — MUST BE DEDUPLICATED!
                [
                    "kind": "event",
                    "sequence": 515,
                    "event": [
                        "type": "run.updated",
                        "payload": [
                            "id": "run-001",
                            "status": "completed",
                            "userMessageId": "msg-001",
                        ],
                    ],
                ],
                // Sentinel run completing AFTER the duplicate — guarantees assertion sees any duplicate!
                [
                    "kind": "event",
                    "sequence": 516,
                    "event": [
                        "type": "turn-item.updated",
                        "payload": [
                            "id": "ti-sentinel",
                            "type": "assistant_message",
                            "runId": "run-sentinel",
                            "phase": "final_answer",
                            "status": "completed",
                            "streaming": false,
                            "text": "Sentinel done.",
                        ],
                    ],
                ],
                [
                    "kind": "event",
                    "sequence": 517,
                    "event": [
                        "type": "run.updated",
                        "payload": [
                            "id": "run-sentinel",
                            "status": "completed",
                            "userMessageId": "msg-sentinel",
                        ],
                    ],
                ],
            ],
        ]))

        let events = await collectorTask.value
        XCTAssertEqual(events, [
            .queued(threadId: "thread-chief", runId: "run-001", userMessageId: "msg-001", position: 1, held: true),
            .working(threadId: "thread-chief", runId: "run-001", userMessageId: "msg-001"),
            .waitingForApproval(threadId: "thread-chief", runId: "run-001", userMessageId: "msg-001"),
            .completed(threadId: "thread-chief", runId: "run-001", userMessageId: "msg-001", answerText: "Your calendar is clear until 3 PM."),
            .completed(threadId: "thread-chief", runId: "run-sentinel", userMessageId: "msg-sentinel", answerText: "Sentinel done."),
        ])

        await client.disconnect()
    }

    func testUnclassifiedSnapshotMessagesAreNeverSpoken() async throws {
        let socket = MockWebSocketConnection()
        let factory = MockWebSocketFactory([socket])
        let client = T3WebSocketClient(connectPlanProvider: { self.makeDummyPlan() }, webSocketFactory: factory)
        let stream = await client.makeEventStream()

        try await client.connect()
        let subReqId = try await client.subscribeThread(threadId: "thread-chief")
        await client.trackUserMessage(messageId: "msg-unclassified")

        let waitTask = Task<T3RunEvent?, Never> {
            for await event in stream {
                if case .completed = event { return event }
            }
            return nil
        }

        // Snapshot has an assistant message in `projection.messages` ONLY (no `turnItems` metadata).
        // Strict filtering MUST NOT fall back to raw `messages`.
        await socket.enqueueIncoming(jsonString([
            "_tag": "Chunk",
            "requestId": subReqId,
            "values": [
                [
                    "kind": "snapshot",
                    "snapshotSequence": 50,
                    "projection": [
                        "messages": [
                            [
                                "id": "m-raw",
                                "role": "assistant",
                                "runId": "run-raw",
                                "streaming": false,
                                "text": "Unclassified commentary or async message",
                            ],
                        ],
                        "turnItems": [],
                        "runs": [
                            ["id": "run-raw", "status": "completed", "userMessageId": "msg-unclassified"],
                        ],
                    ],
                ],
                ["kind": "synchronized"],
            ],
        ]))

        let completed = await waitTask.value
        XCTAssertEqual(
            completed,
            .completed(threadId: "thread-chief", runId: "run-raw", userMessageId: "msg-unclassified", answerText: "")
        )
        await client.disconnect()
    }

    func testFailedReconnectPreservesDesiredSubscriptionsAndReplacementSnapshotLowersCursor() async throws {
        let socket1 = MockWebSocketConnection()
        let socket2 = MockWebSocketConnection()
        let factory = MockWebSocketFactory(steps: [
            .connection(socket1),
            .failure(MockSocketError.connectFailed),
            .connection(socket2),
        ])
        let client = T3WebSocketClient(connectPlanProvider: { self.makeDummyPlan() }, webSocketFactory: factory)
        let stream = await client.makeEventStream()

        try await client.connect()
        let sub1 = try await client.subscribeThread(threadId: "thread-chief")
        await client.trackUserMessage(messageId: "msg-recover")

        // Initial snapshot at sequence 300 with run in progress.
        await socket1.enqueueIncoming(jsonString([
            "_tag": "Chunk",
            "requestId": sub1,
            "values": [
                [
                    "kind": "snapshot",
                    "snapshotSequence": 300,
                    "projection": [
                        "runs": [
                            ["id": "run-rec", "status": "running", "userMessageId": "msg-recover"],
                        ],
                        "turnItems": [],
                    ],
                ],
                ["kind": "synchronized"],
            ],
        ]))
        try await client.waitUntilSynchronized(threadId: "thread-chief")
        let seqBeforeDrop = await client.latestSequence(for: "thread-chief")
        XCTAssertEqual(seqBeforeDrop, 300)

        // Drop socket1 and attempt reconnect that FAILS — desiredSubscriptions MUST survive!
        await socket1.failIncoming(MockSocketError.closed)
        do {
            try await client.reconnectAndResubscribe()
            XCTFail("Expected first reconnect to fail")
        } catch {
            // Expected transient failure.
        }
        let desiredAfterFailure = await client.desiredThreadIDs()
        XCTAssertEqual(desiredAfterFailure, ["thread-chief"])

        // Second reconnect succeeds and re-subscribes with `afterSequence: 300`.
        try await client.reconnectAndResubscribe()
        let sub2Sent = await socket2.sentJSONFrames()
        let sub2Frame = try XCTUnwrap(
            sub2Sent.first { ($0["tag"] as? String) == "orchestration.subscribeThread" }
        )
        let sub2ReqId = try XCTUnwrap(sub2Frame["id"] as? String)
        let sub2Payload = try XCTUnwrap(sub2Frame["payload"] as? [String: Any])
        XCTAssertEqual(sub2Payload["afterSequence"] as? Int, 300)

        let collectorTask = Task<[T3RunEvent], Never> {
            var collected: [T3RunEvent] = []
            for await ev in stream {
                collected.append(ev)
                if case .completed = ev { break }
            }
            return collected
        }

        // Replacement snapshot has a LOWER sequence (120 < 300) — cursor MUST replace to 120!
        await socket2.enqueueIncoming(jsonString([
            "_tag": "Chunk",
            "requestId": sub2ReqId,
            "values": [
                [
                    "kind": "snapshot",
                    "snapshotSequence": 120,
                    "projection": [
                        "turnItems": [
                            [
                                "id": "ti-rec",
                                "type": "assistant_message",
                                "runId": "run-rec",
                                "phase": "final_answer",
                                "status": "completed",
                                "streaming": false,
                                "text": "Recovered answer after reconnect.",
                            ],
                        ],
                        "runs": [
                            ["id": "run-rec", "status": "completed", "userMessageId": "msg-recover"],
                        ],
                    ],
                ],
                ["kind": "synchronized"],
            ],
        ]))

        let events = await collectorTask.value
        XCTAssertTrue(events.contains(.working(threadId: "thread-chief", runId: "run-rec", userMessageId: "msg-recover")))
        XCTAssertTrue(events.contains(.reconnected))
        XCTAssertTrue(events.contains(.completed(threadId: "thread-chief", runId: "run-rec", userMessageId: "msg-recover", answerText: "Recovered answer after reconnect.")))
        let latestAfter = await client.latestSequence(for: "thread-chief")
        XCTAssertEqual(latestAfter, 120, "Replacement snapshot must replace cursor even when lower than previous sequence")

        await client.disconnect()
    }

    func testDisconnectRacingWithSlowConnectClosesLateSocketAndDoesNotInstallIt() async throws {
        let lateSocket = MockWebSocketConnection()
        let factory = MockWebSocketFactory(steps: [
            .connection(lateSocket, delayNanoseconds: 100_000_000),
        ])
        let client = T3WebSocketClient(connectPlanProvider: { self.makeDummyPlan() }, webSocketFactory: factory)

        let connectTask = Task {
            try await client.connect()
        }

        try await Task.sleep(nanoseconds: 25_000_000)
        await client.disconnect()

        do {
            try await connectTask.value
            XCTFail("Expected racing connect() to throw CancellationError")
        } catch is CancellationError {
            // Expected
        }

        let isConnected = await client.isConnected
        let closedLateSocket = await waitForCondition {
            await lateSocket.closeCallCount == 1
        }
        XCTAssertFalse(isConnected)
        XCTAssertTrue(closedLateSocket, "Superseded socket must be closed immediately")
    }

    func testTaskCancellationCleanlyResumesWaitersAndUnaryCalls() async throws {
        let socket = MockWebSocketConnection()
        let factory = MockWebSocketFactory([socket])
        let client = T3WebSocketClient(connectPlanProvider: { self.makeDummyPlan() }, webSocketFactory: factory)

        try await client.connect()
        _ = try await client.subscribeThread(threadId: "thread-chief")

        let syncTask = Task {
            try await client.waitUntilSynchronized(threadId: "thread-chief")
        }
        let pingTask = Task {
            try await client.ping()
        }
        let dispatchTask = Task {
            try await client.dispatchUserMessage(threadId: "thread-chief", text: "Hello")
        }

        try await Task.sleep(nanoseconds: 25_000_000)
        syncTask.cancel()
        pingTask.cancel()
        dispatchTask.cancel()

        do {
            try await syncTask.value
            XCTFail("Expected syncTask CancellationError")
        } catch is CancellationError {}

        do {
            try await pingTask.value
            XCTFail("Expected pingTask CancellationError")
        } catch is CancellationError {}

        do {
            _ = try await dispatchTask.value
            XCTFail("Expected dispatchTask CancellationError")
        } catch is CancellationError {}

        await client.disconnect()
    }

    func testFailedAckPropagatesTransportFailureNeverReportsSynchronizedAndEmitsDisconnected() async throws {
        let socket = MockWebSocketConnection()
        await socket.setOnSend { text in
            if text.contains("\"_tag\":\"Ack\"") {
                throw MockSocketError.ackWriteFailed
            }
        }
        let factory = MockWebSocketFactory([socket])
        let client = T3WebSocketClient(connectPlanProvider: { self.makeDummyPlan() }, webSocketFactory: factory)
        let stream = await client.makeEventStream()

        try await client.connect()
        let subReqId = try await client.subscribeThread(threadId: "thread-chief")

        let disconnectEventTask = Task<T3RunEvent?, Never> {
            for await event in stream {
                if case .disconnected = event { return event }
            }
            return nil
        }

        let syncTask = Task {
            try await client.waitUntilSynchronized(threadId: "thread-chief")
        }

        try await Task.sleep(nanoseconds: 20_000_000)
        await socket.enqueueIncoming(jsonString([
            "_tag": "Chunk",
            "requestId": subReqId,
            "values": [
                ["kind": "synchronized"],
            ],
        ]))

        do {
            try await syncTask.value
            XCTFail("waitUntilSynchronized MUST fail when sending Ack fails")
        } catch let error as T3WebSocketError {
            if case .connectionClosed = error {
                // Expected
            } else {
                XCTFail("Unexpected T3WebSocketError: \(error)")
            }
        }

        let disconnectEvent = await disconnectEventTask.value
        guard case .disconnected = disconnectEvent else {
            return XCTFail("Expected .disconnected event on Ack failure, got \(String(describing: disconnectEvent))")
        }
        let connectedAfter = await client.isConnected
        XCTAssertFalse(connectedAfter)
    }

    func testLostDispatchAckSupportsIdempotentRetryWithSameCommandAndMessageID() async throws {
        let socket1 = MockWebSocketConnection()
        await socket1.setOnSend { text in
            if text.contains("orchestration.dispatchCommand") {
                await socket1.failIncoming(MockSocketError.closed)
            }
        }

        let socket2 = MockWebSocketConnection()
        await socket2.setOnSend { text in
            guard let data = text.data(using: .utf8),
                  let frame = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  (frame["tag"] as? String) == "orchestration.dispatchCommand",
                  let reqId = frame["id"] as? String else {
                return
            }
            let exit = try! JSONSerialization.data(withJSONObject: [
                "_tag": "Exit",
                "requestId": reqId,
                "exit": ["_tag": "Success", "value": ["sequence": 777]],
            ])
            await socket2.enqueueIncoming(String(decoding: exit, as: UTF8.self))
        }

        let factory = MockWebSocketFactory([socket1, socket2])
        let client = T3WebSocketClient(connectPlanProvider: { self.makeDummyPlan() }, webSocketFactory: factory)

        try await client.connect()
        let stableCommandId = "cmd-stable-42"
        let stableMessageId = "msg-stable-42"

        do {
            _ = try await client.dispatchUserMessage(
                threadId: "thread-chief",
                text: "Send update",
                commandId: stableCommandId,
                messageId: stableMessageId
            )
            XCTFail("Expected first dispatch to throw on dropped socket")
        } catch {
            // Expected transport drop.
        }

        try await client.connect()
        let retried = try await client.dispatchUserMessage(
            threadId: "thread-chief",
            text: "Send update",
            commandId: stableCommandId,
            messageId: stableMessageId
        )
        XCTAssertEqual(retried, T3DispatchResult(commandId: stableCommandId, messageId: stableMessageId, sequence: 777))

        let retrySent = await socket2.sentJSONFrames()
        let retryFrame = try XCTUnwrap(
            retrySent.first { ($0["tag"] as? String) == "orchestration.dispatchCommand" }
        )
        let retryPayload = try XCTUnwrap(retryFrame["payload"] as? [String: Any])
        XCTAssertEqual(retryPayload["commandId"] as? String, stableCommandId)
        XCTAssertEqual(retryPayload["messageId"] as? String, stableMessageId)
        await client.disconnect()
    }

    func testAuthExpiredDuringConnectEmitsEventAndThrows() async {
        let factory = MockWebSocketFactory([])
        let client = T3WebSocketClient(
            connectPlanProvider: { throw T3AuthError.sessionExpired },
            webSocketFactory: factory
        )
        let stream = await client.makeEventStream()
        let waitTask = Task<T3RunEvent?, Never> {
            for await event in stream {
                return event
            }
            return nil
        }

        do {
            try await client.connect()
            XCTFail("Expected authExpired error")
        } catch let error as T3WebSocketError {
            XCTAssertEqual(error, .authExpired)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        let received = await waitTask.value
        XCTAssertEqual(received, .authExpired)
    }

    func testFailedRunEmitsSingleFailedEventWithSentinel() async throws {
        let socket = MockWebSocketConnection()
        let factory = MockWebSocketFactory([socket])
        let client = T3WebSocketClient(connectPlanProvider: { self.makeDummyPlan() }, webSocketFactory: factory)
        let stream = await client.makeEventStream()

        try await client.connect()
        let subReqId = try await client.subscribeThread(threadId: "thread-chief")
        await client.trackUserMessage(messageId: "msg-fail")
        await client.trackUserMessage(messageId: "msg-after-fail")

        let waitTask = Task<[T3RunEvent], Never> {
            var list: [T3RunEvent] = []
            for await ev in stream {
                list.append(ev)
                if case .working(_, let runId, _) = ev, runId == "run-after-fail" {
                    break
                }
            }
            return list
        }

        await socket.enqueueIncoming(jsonString([
            "_tag": "Chunk",
            "requestId": subReqId,
            "values": [
                [
                    "kind": "event",
                    "sequence": 900,
                    "event": [
                        "type": "run.created",
                        "payload": [
                            "id": "run-fail",
                            "status": "running",
                            "userMessageId": "msg-fail",
                        ],
                    ],
                ],
                [
                    "kind": "event",
                    "sequence": 901,
                    "event": [
                        "type": "run.updated",
                        "payload": [
                            "id": "run-fail",
                            "status": "failed",
                            "error": "Provider rate limited",
                            "userMessageId": "msg-fail",
                        ],
                    ],
                ],
                [
                    "kind": "event",
                    "sequence": 902,
                    "event": [
                        "type": "run.updated",
                        "payload": [
                            "id": "run-fail",
                            "status": "failed",
                            "error": "Provider rate limited",
                            "userMessageId": "msg-fail",
                        ],
                    ],
                ],
                [
                    "kind": "event",
                    "sequence": 903,
                    "event": [
                        "type": "run.created",
                        "payload": [
                            "id": "run-after-fail",
                            "status": "running",
                            "userMessageId": "msg-after-fail",
                        ],
                    ],
                ],
            ],
        ]))

        let events = await waitTask.value
        XCTAssertEqual(events, [
            .working(threadId: "thread-chief", runId: "run-fail", userMessageId: "msg-fail"),
            .failed(threadId: "thread-chief", runId: "run-fail", userMessageId: "msg-fail", reason: "Provider rate limited"),
            .working(threadId: "thread-chief", runId: "run-after-fail", userMessageId: "msg-after-fail"),
        ])
        await client.disconnect()
    }

    func testDelayedCloseDoesNotWipeReplacementSubscription() async throws {
        let socket1 = MockWebSocketConnection()
        let closeGate = AsyncStream<Void>.makeStream()
        await socket1.setOnClose {
            for await _ in closeGate.stream { break }
        }
        let socket2 = MockWebSocketConnection()
        let factory = MockWebSocketFactory([socket1, socket2])
        let client = T3WebSocketClient(connectPlanProvider: { self.makeDummyPlan() }, webSocketFactory: factory)

        try await client.connect()
        let disconnectTask = Task { await client.disconnect() }
        try await Task.sleep(nanoseconds: 25_000_000)

        try await client.connect()
        let subReqId = try await client.subscribeThread(threadId: "thread-new")
        closeGate.continuation.yield(())
        closeGate.continuation.finish()
        await disconnectTask.value

        let syncTask = Task {
            try await client.waitUntilSynchronized(threadId: "thread-new")
        }
        try await Task.sleep(nanoseconds: 20_000_000)
        await socket2.enqueueIncoming(jsonString([
            "_tag": "Chunk",
            "requestId": subReqId,
            "values": [
                ["kind": "synchronized"],
            ],
        ]))
        try await syncTask.value
        let stillConnected = await client.isConnected
        XCTAssertTrue(stillConnected)
        await client.disconnect()
    }

    func testReclassifiedAssistantItemToReasoningIsEvictedBeforeCompletion() async throws {
        let socket = MockWebSocketConnection()
        let factory = MockWebSocketFactory([socket])
        let client = T3WebSocketClient(connectPlanProvider: { self.makeDummyPlan() }, webSocketFactory: factory)
        let stream = await client.makeEventStream()

        try await client.connect()
        let subReqId = try await client.subscribeThread(threadId: "thread-chief")
        await client.trackUserMessage(messageId: "msg-reclass")

        let waitTask = Task<T3RunEvent?, Never> {
            for await ev in stream {
                if case .completed = ev { return ev }
            }
            return nil
        }

        await socket.enqueueIncoming(jsonString([
            "_tag": "Chunk",
            "requestId": subReqId,
            "values": [
                [
                    "kind": "event",
                    "sequence": 1000,
                    "event": [
                        "type": "run.created",
                        "payload": [
                            "id": "run-reclass",
                            "status": "running",
                            "userMessageId": "msg-reclass",
                        ],
                    ],
                ],
                [
                    "kind": "event",
                    "sequence": 1001,
                    "event": [
                        "type": "turn-item.updated",
                        "payload": [
                            "id": "item-1",
                            "type": "assistant_message",
                            "runId": "run-reclass",
                            "phase": "final_answer",
                            "streaming": false,
                            "status": "completed",
                            "text": "Should be evicted when reclassified.",
                        ],
                    ],
                ],
                [
                    "kind": "event",
                    "sequence": 1002,
                    "event": [
                        "type": "turn-item.updated",
                        "payload": [
                            "id": "item-1",
                            "type": "reasoning",
                            "runId": "run-reclass",
                            "text": "Internal thought",
                        ],
                    ],
                ],
                [
                    "kind": "event",
                    "sequence": 1003,
                    "event": [
                        "type": "run.updated",
                        "payload": [
                            "id": "run-reclass",
                            "status": "completed",
                            "userMessageId": "msg-reclass",
                        ],
                    ],
                ],
            ],
        ]))

        let completed = await waitTask.value
        XCTAssertEqual(
            completed,
            .completed(threadId: "thread-chief", runId: "run-reclass", userMessageId: "msg-reclass", answerText: "")
        )
        await client.disconnect()
    }

    func testPairedClientReconnectVerifiesEnvironmentIdBeforeReconnecting() async throws {
        let store = InMemoryT3AuthStore()
        let keyPair = T3DPoPKeyPair()
        try store.saveKeyData(keyPair.rawRepresentation)
        try store.saveCredentials(T3SessionCredentials(
            baseURL: URL(string: "https://example-host.ts.net")!,
            environmentId: "env-expected",
            environmentLabel: "ExampleHost",
            accessToken: "valid-token",
            expiresAt: Date().addingTimeInterval(3600),
            sessionId: "sess-1"
        ))

        struct MismatchTransport: HTTPTransport {
            func send(_ request: HTTPRequest) async throws -> HTTPResponse {
                if request.url.path == "/.well-known/t3/environment" {
                    let body = try JSONSerialization.data(withJSONObject: [
                        "environmentId": "env-DIFFERENT",
                        "label": "OtherHost",
                        "serverVersion": "0.1.16",
                        "orchestrationProtocolVersion": 2,
                    ])
                    return HTTPResponse(statusCode: 200, headers: [:], body: body)
                }
                XCTFail("Unexpected request after environment mismatch: \(request.url.path)")
                throw MockSocketError.connectFailed
            }
        }

        let auth = T3DPoPAuth(http: MismatchTransport(), store: store)
        let factory = MockWebSocketFactory([MockWebSocketConnection()])
        let paired = T3PairedClient(auth: auth, webSocketFactory: factory)

        do {
            try await paired.reconnectAndResubscribe()
            XCTFail("Expected environmentMismatch error")
        } catch T3AuthError.environmentMismatch(let expected, let actual) {
            XCTAssertEqual(expected, "env-expected")
            XCTAssertEqual(actual, "env-DIFFERENT")
        }
    }

    func testConcurrentConnectCallsCoalesceIntoSingleHandshakeAndBothSucceed() async throws {
        let socket = MockWebSocketConnection()
        let factory = MockWebSocketFactory(steps: [
            .connection(socket, delayNanoseconds: 60_000_000),
        ])
        actor PlanCounter {
            var count = 0
            func next() -> Int {
                count += 1
                return count
            }
        }
        let counter = PlanCounter()
        let client = T3WebSocketClient(
            connectPlanProvider: {
                let idx = await counter.next()
                try await Task.sleep(nanoseconds: 30_000_000)
                return self.makeDummyPlan(index: idx)
            },
            webSocketFactory: factory
        )

        async let first: Void = client.connect()
        async let second: Void = client.connect()
        try await first
        try await second

        let isConnected = await client.isConnected
        let planCount = await counter.count
        let urls = await factory.urls()
        let closeCalls = await socket.closeCallCount

        XCTAssertTrue(isConnected)
        XCTAssertEqual(planCount, 1, "Concurrent connect() calls must mint only one WS ticket")
        XCTAssertEqual(urls.count, 1, "Concurrent connect() calls must open only one WebSocket")
        XCTAssertEqual(closeCalls, 0, "Shared socket must not be closed by racing callers")

        // A third connect() while already connected is a fast no-op.
        try await client.connect()
        let urlsAfter = await factory.urls()
        XCTAssertEqual(urlsAfter.count, 1)

        await client.disconnect()
    }

    // MARK: - Production-Safety Hardening Pass A Tests

    func testPassA_RePairingTearsDownOldSocketClearsSubscriptionsAndNeverReusesOldConnection() async throws {
        final class RePairHTTPMock: HTTPTransport, @unchecked Sendable {
            func send(_ request: HTTPRequest) async throws -> HTTPResponse {
                let path = request.url.path
                let host = request.url.host ?? "unknown"
                let envId = host.contains("server-b") ? "env-b" : "env-a"
                let label = host.contains("server-b") ? "Server B" : "Server A"
                if path == "/.well-known/t3/environment" {
                    let body = """
                    {"environmentId":"\(envId)","label":"\(label)","serverVersion":"1.0.0","orchestrationProtocolVersion":2,"capabilities":{"accessTokenRenewal":true,"sessionKeyPairing":true,"wsAckWindow":4}}
                    """
                    return HTTPResponse(statusCode: 200, body: Data(body.utf8))
                }
                if path == "/oauth/token" {
                    let body = """
                    {"access_token":"tok-\(envId)","token_type":"DPoP","expires_in":3600}
                    """
                    return HTTPResponse(statusCode: 200, body: Data(body.utf8))
                }
                if path == "/api/auth/websocket-ticket/rpc" || path == "/api/auth/websocket-ticket" {
                    let body = """
                    {"ticket":"ws-\(envId)","expiresAt":"2099-01-01T00:00:00Z"}
                    """
                    return HTTPResponse(statusCode: 200, body: Data(body.utf8))
                }
                return HTTPResponse(statusCode: 404, body: Data())
            }
        }

        final class InMemoryAuthStore: T3AuthStore, @unchecked Sendable {
            private let lock = NSLock()
            private var keyData: Data?
            private var creds: T3SessionCredentials?

            func loadKeyData() throws -> Data? { lock.withLock { keyData } }
            func saveKeyData(_ data: Data) throws { lock.withLock { keyData = data } }
            func loadCredentials() throws -> T3SessionCredentials? { lock.withLock { creds } }
            func saveCredentials(_ credentials: T3SessionCredentials) throws { lock.withLock { creds = credentials } }
            func clearCredentials() throws { lock.withLock { creds = nil } }
        }

        let socketA = MockWebSocketConnection()
        let socketB = MockWebSocketConnection()
        await socketB.setOnSend { text in
            guard let data = text.data(using: .utf8),
                  let frame = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  (frame["tag"] as? String) == "orchestration.dispatchCommand",
                  let reqId = frame["id"] as? String else {
                return
            }
            let exit = try! JSONSerialization.data(withJSONObject: [
                "_tag": "Exit",
                "requestId": reqId,
                "exit": ["_tag": "Success", "value": ["sequence": 1]],
            ])
            await socketB.enqueueIncoming(String(decoding: exit, as: UTF8.self))
        }

        let factory = MockWebSocketFactory([socketA, socketB])
        let auth = T3DPoPAuth(http: RePairHTTPMock(), store: InMemoryAuthStore())
        let pairedClient = T3PairedClient(auth: auth, webSocketFactory: factory)

        // Pair & connect to Server A, subscribe and advance cursor.
        _ = try await pairedClient.pair(
            input: T3PairingInput(baseURL: URL(string: "https://server-a.example.ts.net")!, pairingCode: "code-a")
        )
        try await pairedClient.connect()
        let subA = try await pairedClient.subscribeThread(threadId: "thread-a")
        await socketA.enqueueIncoming(jsonString([
            "_tag": "Chunk",
            "requestId": subA,
            "values": [
                ["kind": "snapshot", "snapshotSequence": 42, "projection": ["runs": [], "turnItems": []]],
                ["kind": "synchronized"],
            ],
        ]))
        try await pairedClient.waitUntilSynchronized(threadId: "thread-a")
        let seqBefore = await pairedClient.webSocket.latestSequence(for: "thread-a")
        XCTAssertEqual(seqBefore, 42)

        // Re-pair to Server B: MUST tear down socketA, clear subscriptions & cursors, and never reuse socketA!
        _ = try await pairedClient.pair(
            input: T3PairingInput(baseURL: URL(string: "https://server-b.example.ts.net")!, pairingCode: "code-b")
        )
        let connectedAfterPair = await pairedClient.isConnected
        let closeCountA = await socketA.closeCallCount
        let desiredAfterPair = await pairedClient.webSocket.desiredThreadIDs()
        let seqAfterPair = await pairedClient.webSocket.latestSequence(for: "thread-a")
        XCTAssertFalse(connectedAfterPair)
        XCTAssertEqual(closeCountA, 1, "Re-pairing must close the previous server socket")
        XCTAssertTrue(desiredAfterPair.isEmpty, "Re-pairing must clear previous subscriptions")
        XCTAssertNil(seqAfterPair, "Re-pairing must clear previous sequence cursors")

        // Next connect + dispatch MUST open socketB to Server B and never touch socketA.
        let framesABefore = await socketA.sentJSONFrames().count
        try await pairedClient.connect()
        _ = try await pairedClient.dispatchUserMessage(threadId: "thread-b", text: "hello server B")
        let framesAAfter = await socketA.sentJSONFrames().count
        let urls = await factory.urls()
        XCTAssertEqual(framesAAfter, framesABefore, "Must never send messages on previous server socket")
        XCTAssertEqual(urls.count, 2)
        XCTAssertEqual(urls[1].host, "server-b.example.ts.net")
        await pairedClient.disconnect()
    }

    func testPassA_CancelledForcedReconnectDuringTeardownAndExplicitDisconnectNeverStrandWaiters() async throws {
        // Part A: Second caller joins forced reconnect while `ws.close` suspends; first caller is cancelled.
        actor Gate {
            private var entered = false
            private var enteredWaiter: CheckedContinuation<Void, Never>?
            private var releaseWaiter: CheckedContinuation<Void, Never>?

            func enterAndSuspend() async {
                entered = true
                enteredWaiter?.resume()
                enteredWaiter = nil
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    releaseWaiter = cont
                }
            }

            func waitUntilEntered() async {
                if entered { return }
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    enteredWaiter = cont
                }
            }

            func release() {
                releaseWaiter?.resume()
                releaseWaiter = nil
            }
        }

        let closeGate = Gate()
        let socket1 = MockWebSocketConnection()
        await socket1.setOnClose {
            await closeGate.enterAndSuspend()
        }
        let socket2 = MockWebSocketConnection()
        let factory = MockWebSocketFactory([socket1, socket2])
        let client = T3WebSocketClient(connectPlanProvider: { self.makeDummyPlan() }, webSocketFactory: factory)

        try await client.connect()

        // Caller 1 starts forced reconnect; suspends inside socket1.close().
        let reconnectTask = Task {
            try await client.reconnectAndResubscribe()
        }
        await closeGate.waitUntilEntered()

        // Caller 2 coalesces onto the in-flight forced reconnect generation.
        let coalescedConnectTask = Task {
            try await client.connect()
        }
        try await Task.sleep(nanoseconds: 20_000_000)

        // Cancel Caller 1 during teardown, then release socket1.close().
        reconnectTask.cancel()
        await closeGate.release()

        // BOTH callers must finish promptly (no stranded continuation!).
        do {
            try await reconnectTask.value
            XCTFail("Expected cancelled reconnectAndResubscribe to throw")
        } catch is CancellationError {}

        do {
            try await coalescedConnectTask.value
            XCTFail("Expected coalesced connect() waiter to throw CancellationError when initiator cancelled during teardown")
        } catch is CancellationError {}

        // Part B: Explicit disconnect() while a slow connect() is in flight must wake waiter promptly.
        let slowSocket = MockWebSocketConnection()
        let slowFactory = MockWebSocketFactory(steps: [
            .connection(slowSocket, delayNanoseconds: 500_000_000),
        ])
        let client2 = T3WebSocketClient(connectPlanProvider: { self.makeDummyPlan() }, webSocketFactory: slowFactory)
        let slowConnect = Task { try await client2.connect() }
        try await Task.sleep(nanoseconds: 20_000_000)
        await client2.disconnect()

        do {
            try await slowConnect.value
            XCTFail("Expected slow connect() to fail promptly on disconnect()")
        } catch is CancellationError {}
    }

    func testPassA_UnexpectedSubscriptionExitEmitsDisconnected() async throws {
        let socket = MockWebSocketConnection()
        let factory = MockWebSocketFactory([socket])
        let client = T3WebSocketClient(connectPlanProvider: { self.makeDummyPlan() }, webSocketFactory: factory)
        let stream = await client.makeEventStream()

        try await client.connect()
        let reqId = try await client.subscribeThread(threadId: "thread-chief")
        await socket.enqueueIncoming(jsonString([
            "_tag": "Chunk",
            "requestId": reqId,
            "values": [["kind": "synchronized"]],
        ]))
        try await client.waitUntilSynchronized(threadId: "thread-chief")

        let disconnectedTask = Task<String?, Never> {
            for await event in stream {
                if case .disconnected(let reason) = event {
                    return reason
                }
            }
            return nil
        }

        // Server unexpectedly closes the subscription stream without client Interrupt.
        await socket.enqueueIncoming(jsonString([
            "_tag": "Exit",
            "requestId": reqId,
            "exit": ["_tag": "Failure", "cause": [["_tag": "Die", "error": "server restart"]]],
        ]))

        let reason = await disconnectedTask.value
        XCTAssertNotNil(reason)
        XCTAssertTrue(reason?.contains("subscription stream ended") == true)
        await client.disconnect()
    }

    func testPassA_BoundedPerThreadCachesAndClearedCompletedItemText() async throws {
        let socket = MockWebSocketConnection()
        let factory = MockWebSocketFactory([socket])
        let client = T3WebSocketClient(connectPlanProvider: { self.makeDummyPlan() }, webSocketFactory: factory)

        try await client.connect()
        let subReqId = try await client.subscribeThread(threadId: "thread-long")

        // Feed 140 tracked completed runs and 140 untracked desktop runs with assistant text items.
        for i in 1...140 {
            let msgId = "msg-\(i)"
            let runId = "run-tracked-\(i)"
            await client.trackUserMessage(messageId: msgId)
            await socket.enqueueIncoming(jsonString([
                "_tag": "Chunk",
                "requestId": subReqId,
                "values": [
                    [
                        "kind": "event",
                        "sequence": i * 2 - 1,
                        "event": [
                            "type": "turn-item.updated",
                            "payload": [
                                "id": "item-\(i)",
                                "runId": runId,
                                "type": "assistant_message",
                                "phase": "final_answer",
                                "status": "completed",
                                "streaming": false,
                                "text": "Reply text \(i)",
                            ],
                        ],
                    ],
                    [
                        "kind": "event",
                        "sequence": i * 2,
                        "event": [
                            "type": "run.updated",
                            "payload": [
                                "id": runId,
                                "userMessageId": msgId,
                                "status": "completed",
                            ],
                        ],
                    ],
                ],
            ]))
        }

        // Also feed 140 untracked active desktop turn items that never emit run completion.
        for j in 1...140 {
            await socket.enqueueIncoming(jsonString([
                "_tag": "Chunk",
                "requestId": subReqId,
                "values": [
                    [
                        "kind": "event",
                        "sequence": 1000 + j,
                        "event": [
                            "type": "turn-item.updated",
                            "payload": [
                                "id": "desk-item-\(j)",
                                "runId": "run-desktop-\(j)",
                                "type": "assistant_message",
                                "phase": "final_answer",
                                "status": "completed",
                                "streaming": false,
                                "text": "Desktop output \(j)",
                            ],
                        ],
                    ],
                ],
            ]))
        }

        let processedAll = await waitForCondition {
            let seq = await client.latestSequence(for: "thread-long")
            return seq == 1140
        }
        XCTAssertTrue(processedAll)

        let counts = await client.cacheCounts()
        XCTAssertLessThanOrEqual(counts.eligibleAssistantRuns, 100, "Buffered assistant item runs must be capped at 100 per thread")
        XCTAssertLessThanOrEqual(counts.terminalRuns, 100, "Terminal run IDs must be capped at 100 per thread")
        XCTAssertLessThanOrEqual(counts.trackedRuns, 200, "Tracked run metadata must remain bounded")
        await client.disconnect()
    }

    func testReconnectSkipsThreadUnsubscribedMidResubscribeLoop() async throws {
        let socket1 = MockWebSocketConnection()
        let socket2 = MockWebSocketConnection()
        let factory = MockWebSocketFactory(steps: [
            .connection(socket1),
            .connection(socket2),
        ])
        let client = T3WebSocketClient(connectPlanProvider: { self.makeDummyPlan() }, webSocketFactory: factory)

        try await client.connect()
        _ = try await client.subscribeThread(threadId: "thread-a")
        _ = try await client.subscribeThread(threadId: "thread-b")
        let initialDesired = await client.desiredThreadIDs()
        XCTAssertEqual(initialDesired, ["thread-a", "thread-b"])

        // While reconnect is subscribing "thread-a", unsubscribe "thread-b".
        // The next iteration MUST recheck desiredSubscriptions and skip "thread-b".
        await socket2.setOnSend { text in
            if text.contains("\"thread-a\"") && text.contains("orchestration.subscribeThread") {
                try await client.unsubscribeThread(threadId: "thread-b")
            }
        }

        try await client.reconnectAndResubscribe()

        let sent = await socket2.sentJSONFrames()
        let subscribedOnReconnect = sent.compactMap { frame -> String? in
            guard (frame["tag"] as? String) == "orchestration.subscribeThread",
                  let payload = frame["payload"] as? [String: Any] else {
                return nil
            }
            return payload["threadId"] as? String
        }
        XCTAssertEqual(subscribedOnReconnect, ["thread-a"])
        let finalDesired = await client.desiredThreadIDs()
        XCTAssertEqual(finalDesired, ["thread-a"])

        await client.disconnect()
    }
}
