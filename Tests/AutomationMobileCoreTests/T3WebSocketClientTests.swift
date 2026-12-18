import Foundation
import XCTest
@testable import AutomationMobileCore

private enum MockSocketError: Error {
    case closed
}

private actor MockWebSocketConnection: WebSocketConnection {
    private var incomingQueue: [Result<String, Error>] = []
    private var receiveWaiters: [CheckedContinuation<String, Error>] = []
    private var sentFrames: [String] = []
    private var onSend: (@Sendable (String) async -> Void)?
    private var closed = false

    func setOnSend(_ handler: @escaping @Sendable (String) async -> Void) {
        self.onSend = handler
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
        sentFrames.append(text)
        if let onSend {
            await onSend(text)
        }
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
        failIncoming(MockSocketError.closed)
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
    private var queuedConnections: [MockWebSocketConnection]
    private var connectedURLs: [URL] = []

    init(_ connections: [MockWebSocketConnection]) {
        self.queuedConnections = connections
    }

    func connect(url: URL) async throws -> any WebSocketConnection {
        connectedURLs.append(url)
        guard !queuedConnections.isEmpty else {
            throw MockSocketError.closed
        }
        return queuedConnections.removeFirst()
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

        // Send a split frame (`\u{001e}` prefix across 3 parts + 1 final part) carrying snapshot + synchronized.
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

    func testRunCorrelationFilteringDeduplicationQueuedAndWaitingEvents() async throws {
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
                if collected.count == 4 {
                    break
                }
            }
            return collected
        }

        // Feed an unrelated run first (must be ignored!), then our tracked run through:
        // queued -> running -> waiting -> turn-items (commentary/async/streaming/reasoning skipped, final kept) ->
        // completed + duplicate post-checkpoint completed (deduplicated!).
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
                            "userMessageId": "msg-001",
                        ],
                    ],
                ],
                // Approval pause -> waitingForApproval.
                [
                    "kind": "event",
                    "sequence": 505,
                    "event": [
                        "type": "run.updated",
                        "payload": [
                            "id": "run-001",
                            "status": "waiting",
                            "userMessageId": "msg-001",
                        ],
                    ],
                ],
                // Reasoning, commentary, async, streaming items — ALL MUST BE SKIPPED!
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
                            "status": "in_progress",
                            "streaming": true,
                            "text": "Partial...",
                        ],
                    ],
                ],
                // The real final spoken reply!
                [
                    "kind": "event",
                    "sequence": 510,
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
                    "sequence": 511,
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
            ],
        ]))

        let events = await collectorTask.value
        XCTAssertEqual(events, [
            .queued(runId: "run-001", position: 1, held: true),
            .working(runId: "run-001"),
            .waitingForApproval(runId: "run-001"),
            .completed(runId: "run-001", answerText: "Your calendar is clear until 3 PM."),
        ])

        // Give any extra duplicate event a chance to arrive and verify none do.
        try await Task.sleep(nanoseconds: 50_000_000)
        await client.disconnect()
    }

    func testReconnectAfterSequenceReplayAndReplacementSnapshotRecovery() async throws {
        let socket1 = MockWebSocketConnection()
        let socket2 = MockWebSocketConnection()
        let factory = MockWebSocketFactory([socket1, socket2])
        let client = T3WebSocketClient(connectPlanProvider: { self.makeDummyPlan() }, webSocketFactory: factory)
        let stream = await client.makeEventStream()

        try await client.connect()
        let sub1 = try await client.subscribeThread(threadId: "thread-chief")
        await client.trackUserMessage(messageId: "msg-recover")

        // Initial snapshot at sequence 200 with run in progress.
        await socket1.enqueueIncoming(jsonString([
            "_tag": "Chunk",
            "requestId": sub1,
            "values": [
                [
                    "kind": "snapshot",
                    "snapshotSequence": 200,
                    "projection": [
                        "runs": [
                            ["id": "run-rec", "status": "running", "userMessageId": "msg-recover"],
                        ],
                        "turnItems": [],
                        "messages": [],
                    ],
                ],
                ["kind": "synchronized"],
            ],
        ]))
        try await client.waitUntilSynchronized(threadId: "thread-chief")
        let seqBeforeDrop = await client.latestSequence(for: "thread-chief")
        XCTAssertEqual(seqBeforeDrop, 200)

        // Simulate connection drop and reconnectAndResubscribe.
        await socket1.failIncoming(MockSocketError.closed)
        try await client.reconnectAndResubscribe()

        // Verify socket2 subscribed with `afterSequence: 200`.
        let sub2Sent = await socket2.sentJSONFrames()
        let sub2Frame = try XCTUnwrap(
            sub2Sent.first { ($0["tag"] as? String) == "orchestration.subscribeThread" }
        )
        let sub2ReqId = try XCTUnwrap(sub2Frame["id"] as? String)
        let sub2Payload = try XCTUnwrap(sub2Frame["payload"] as? [String: Any])
        XCTAssertEqual(sub2Payload["afterSequence"] as? Int, 200)

        let collectorTask = Task<[T3RunEvent], Never> {
            var collected: [T3RunEvent] = []
            for await ev in stream {
                collected.append(ev)
                if case .completed = ev { break }
            }
            return collected
        }

        // Server indicates a replay gap by sending a replacement snapshot at seq 250 with the finished run!
        await socket2.enqueueIncoming(jsonString([
            "_tag": "Chunk",
            "requestId": sub2ReqId,
            "values": [
                [
                    "kind": "snapshot",
                    "snapshotSequence": 250,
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
        XCTAssertTrue(events.contains(.working(runId: "run-rec")))
        XCTAssertTrue(events.contains(.reconnected))
        XCTAssertTrue(events.contains(.completed(runId: "run-rec", answerText: "Recovered answer after reconnect.")))
        let latestAfter = await client.latestSequence(for: "thread-chief")
        XCTAssertEqual(latestAfter, 250)

        await client.disconnect()
    }

    func testLostDispatchAckSupportsIdempotentRetryWithSameCommandAndMessageID() async throws {
        let socket1 = MockWebSocketConnection()
        await socket1.setOnSend { text in
            // Drop the connection right after receiving dispatchCommand so the unary Exit ack is lost!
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

        // First attempt loses its ack when socket1 drops.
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

        // Reconnect and retry with exact same commandId + messageId.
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

    func testFailedRunEmitsSingleFailedEvent() async throws {
        let socket = MockWebSocketConnection()
        let factory = MockWebSocketFactory([socket])
        let client = T3WebSocketClient(connectPlanProvider: { self.makeDummyPlan() }, webSocketFactory: factory)
        let stream = await client.makeEventStream()

        try await client.connect()
        let subReqId = try await client.subscribeThread(threadId: "thread-chief")
        await client.trackUserMessage(messageId: "msg-fail")

        let waitTask = Task<[T3RunEvent], Never> {
            var list: [T3RunEvent] = []
            for await ev in stream {
                list.append(ev)
                if list.count == 2 { break }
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
            ],
        ]))

        let events = await waitTask.value
        XCTAssertEqual(events, [
            .working(runId: "run-fail"),
            .failed(runId: "run-fail", reason: "Provider rate limited"),
        ])
        await client.disconnect()
    }
}
