import Foundation
import XCTest
@testable import AutomationMobileCore

private actor MockScribeWebSocket: WebSocketConnection {
    private var incoming: [Result<String, Error>] = []
    private var waiters: [CheckedContinuation<String, Error>] = []
    private(set) var sentTexts: [String] = []
    private(set) var closedCount: Int = 0

    func pushIncoming(_ text: String) {
        if !waiters.isEmpty {
            let waiter = waiters.removeFirst()
            waiter.resume(returning: text)
        } else {
            incoming.append(.success(text))
        }
    }

    func failIncoming(_ error: Error) {
        if !waiters.isEmpty {
            let waiter = waiters.removeFirst()
            waiter.resume(throwing: error)
        } else {
            incoming.append(.failure(error))
        }
    }

    func send(text: String) async throws {
        sentTexts.append(text)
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
        closedCount += 1
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.resume(throwing: CancellationError())
        }
    }
}

private final class MockScribeWebSocketFactory: WebSocketFactory, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var lastURL: URL?
    private(set) var lastHeaders: [String: String] = [:]
    private let socket: MockScribeWebSocket

    init(socket: MockScribeWebSocket) {
        self.socket = socket
    }

    func connect(url: URL) async throws -> any WebSocketConnection {
        try await connect(url: url, headers: [:])
    }

    func connect(url: URL, headers: [String: String]) async throws -> any WebSocketConnection {
        lock.withLock {
            lastURL = url
            lastHeaders = headers
        }
        return socket
    }
}

final class ScribeLiveSessionTests: XCTestCase {
    func testConnectBuildsExpectedScribeV3URLAndHeader() async throws {
        let socket = MockScribeWebSocket()
        let factory = MockScribeWebSocketFactory(socket: socket)
        let session = ScribeLiveSession(
            apiKey: "el-synthetic-key-123",
            webSocketFactory: factory
        )

        try await session.start()

        let url = try XCTUnwrap(factory.lastURL)
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(components.scheme, "wss")
        XCTAssertEqual(components.host, "api.elevenlabs.io")
        XCTAssertEqual(components.path, "/v1/speech-to-text/realtime")

        let query = Dictionary(
            uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") }
        )
        XCTAssertEqual(query["model_id"], "scribe_v3_live")
        XCTAssertEqual(query["audio_format"], "pcm_16000")
        XCTAssertEqual(query["commit_strategy"], "manual")
        XCTAssertEqual(query["language_code"], "en")
        XCTAssertEqual(query["secondary_languages"], "ru")
        XCTAssertNil(query["multilang_mode"])
        XCTAssertEqual(query["no_verbatim"], "false")
        XCTAssertEqual(factory.lastHeaders["xi-api-key"], "el-synthetic-key-123")

        await session.stop()
    }

    func testMissingHandshakeReportsBufferOverflowAndRejectsLateFrames() async throws {
        let socket = MockScribeWebSocket()
        let session = ScribeLiveSession(apiKey: "synthetic", webSocketFactory: MockScribeWebSocketFactory(socket: socket))
        let events = await session.makeEventStream()
        var iterator = events.makeAsyncIterator()
        try await session.start()
        await session.sendAudio(Data(repeating: 0, count: ScribeLiveSession.maxPreReadyBufferBytes))
        await session.sendAudio(Data([0, 0]))
        let event = await iterator.next()
        XCTAssertEqual(event, .disconnected(ScribeLiveSession.handshakeOverflow))
        await socket.pushIncoming(#"{"message_type":"session_started"}"#)
        await session.stop()
        let sent = await socket.sentTexts
        XCTAssertTrue(sent.isEmpty)
    }

    func testAudioFramingAndManualCommitAfterSessionStarted() async throws {
        let socket = MockScribeWebSocket()
        let factory = MockScribeWebSocketFactory(socket: socket)
        let session = ScribeLiveSession(
            apiKey: "el-synthetic-key-456",
            webSocketFactory: factory
        )

        let stream = await session.makeEventStream()
        var iterator = stream.makeAsyncIterator()

        try await session.start()

        // Buffer 4,000 bytes (> 3,200-byte 100 ms frame) BEFORE session_started arrives.
        let rawPCM = Data((0..<4_000).map { UInt8($0 & 0xFF) })
        await session.sendAudio(rawPCM)

        let sentBeforeReady = await socket.sentTexts
        XCTAssertTrue(sentBeforeReady.isEmpty, "Audio must wait until session_started")

        // Server signals session_started -> session flushes buffered frames.
        await socket.pushIncoming(#"{"message_type":"session_started"}"#)
        let connectedEvent = await iterator.next()
        XCTAssertEqual(connectedEvent, .connected)

        // Explicit manual commit sends an empty commit:true chunk.
        await session.commit()

        let sentFrames = await socket.sentTexts
        XCTAssertEqual(sentFrames.count, 3)

        let decoded: [[String: Any]] = try sentFrames.map { frame in
            let data = Data(frame.utf8)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        }

        XCTAssertEqual(decoded[0]["message_type"] as? String, "input_audio_chunk")
        XCTAssertEqual(decoded[0]["sample_rate"] as? Int, 16_000)
        XCTAssertEqual(decoded[0]["commit"] as? Bool, false)
        let chunk0 = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(decoded[0]["audio_base_64"] as? String)))
        XCTAssertEqual(chunk0.count, 3_200)

        XCTAssertEqual(decoded[1]["message_type"] as? String, "input_audio_chunk")
        XCTAssertEqual(decoded[1]["commit"] as? Bool, false)
        let chunk1 = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(decoded[1]["audio_base_64"] as? String)))
        XCTAssertEqual(chunk1.count, 800)
        XCTAssertEqual(chunk0 + chunk1, rawPCM)

        XCTAssertEqual(decoded[2]["message_type"] as? String, "input_audio_chunk")
        XCTAssertEqual(decoded[2]["sample_rate"] as? Int, 16_000)
        XCTAssertEqual(decoded[2]["commit"] as? Bool, true)
        XCTAssertEqual(decoded[2]["audio_base_64"] as? String, "")

        await session.stop()
    }

    func testPartialsCommittedOptionalTurnProbabilityAndDraftSurvivalAcrossDisconnect() async throws {
        let socket = MockScribeWebSocket()
        let factory = MockScribeWebSocketFactory(socket: socket)
        let session = ScribeLiveSession(
            apiKey: "el-synthetic-key-789",
            webSocketFactory: factory
        )

        let stream = await session.makeEventStream()
        var iterator = stream.makeAsyncIterator()

        try await session.start()
        await socket.pushIncoming(#"{"message_type":"session_started"}"#)
        let ev0 = await iterator.next()
        XCTAssertEqual(ev0, .connected)

        var draft = DraftBuffer()

        // Partial WITHOUT turn_probability (must not crash or fail)
        await socket.pushIncoming(#"{"message_type":"partial_transcript","text":"Check my calendar"}"#)
        let ev1 = await iterator.next()
        XCTAssertEqual(ev1, .partial("Check my calendar"))
        draft.applyPartial("Check my calendar")
        XCTAssertEqual(draft.fullText, "Check my calendar")
        XCTAssertEqual(draft.revision, 1)

        // Server ~36s auto-commit WITH optional turn_probability
        await socket.pushIncoming(#"{"message_type":"committed_transcript","text":"Check my calendar for tomorrow","turn_probability":0.87}"#)
        let ev2 = await iterator.next()
        let ev3 = await iterator.next()
        XCTAssertEqual(ev2, .turnProbability(0.87))
        XCTAssertEqual(ev3, .committed("Check my calendar for tomorrow"))
        draft.applyCommitted("Check my calendar for tomorrow")
        XCTAssertEqual(draft.committedSegments, ["Check my calendar for tomorrow"])
        XCTAssertEqual(draft.provisionalText, "")
        XCTAssertEqual(draft.fullText, "Check my calendar for tomorrow")

        // Second segment partial arrives, then socket unexpectedly drops!
        await socket.pushIncoming(#"{"message_type":"partial_transcript","text":"and move the standup"}"#)
        let ev4 = await iterator.next()
        XCTAssertEqual(ev4, .partial("and move the standup"))
        draft.applyPartial("and move the standup")
        XCTAssertEqual(draft.fullText, "Check my calendar for tomorrow and move the standup")

        await socket.failIncoming(URLError(.networkConnectionLost))
        let ev5 = await iterator.next()
        if case .disconnected(let reason) = ev5 {
            XCTAssertNotNil(reason)
        } else {
            XCTFail("Expected .disconnected event, got \(String(describing: ev5))")
        }

        // Preserving provisional on disconnect keeps full text intact and lets new partials append cleanly.
        draft.preserveProvisionalOnDisconnect()
        XCTAssertEqual(draft.fullText, "Check my calendar for tomorrow and move the standup")
        draft.applyPartial("to 10 AM")
        XCTAssertEqual(draft.fullText, "Check my calendar for tomorrow and move the standup to 10 AM")

        await session.stop()
    }

    func testVoicePromptBuilderWrapsMessageWithConfigurableMaxWords() {
        let body = "<voice_context>Interrupted</voice_context>\nMove lunch to Friday"
        let wrapped = VoicePromptBuilder.wrapUserMessage(body, maxWords: 60,
            now: Date(timeIntervalSince1970: 0), timeZone: TimeZone(identifier: "Asia/Tbilisi")!)
        XCTAssertEqual(wrapped, """
        <mobile_voice>
        $mobile-voice-message
        1970-01-01T04:00+04:00
        maxWords=60
        </mobile_voice>

        \(body)
        """)
    }

    func testVoicePromptDefaultsAndMinutePrecision() {
        let now = Date(timeIntervalSince1970: 59)
        let utc = TimeZone(secondsFromGMT: 0)!
        XCTAssertEqual(VoicePromptBuilder.wrapUserMessage("", now: now, timeZone: utc), """
        <mobile_voice>
        $mobile-voice-message
        1970-01-01T00:00+00:00
        maxWords=80
        </mobile_voice>
        """)
        let wrapped = VoicePromptBuilder.wrapUserMessage("Hello", maxWords: 0, now: now,
            timeZone: TimeZone(secondsFromGMT: -12600)!)
        XCTAssertTrue(wrapped.contains("1969-12-31T20:30-03:30\nmaxWords=1\n"))
    }

    func testAudioDroppedWhileIdleOrAfterUnexpectedDisconnect() async throws {
        let socket = MockScribeWebSocket()
        let factory = MockScribeWebSocketFactory(socket: socket)
        let session = ScribeLiveSession(
            apiKey: "el-synthetic-key-idle",
            webSocketFactory: factory
        )

        // Audio sent while idle (before start()) must be dropped, not buffered for a later session.
        await session.sendAudio(Data(repeating: 0xAA, count: 6_400))

        let stream = await session.makeEventStream()
        var iterator = stream.makeAsyncIterator()
        try await session.start()
        await socket.pushIncoming(#"{"message_type":"session_started"}"#)
        let ev0 = await iterator.next()
        XCTAssertEqual(ev0, .connected)

        let sentAfterStart = await socket.sentTexts
        XCTAssertTrue(sentAfterStart.isEmpty, "Audio sent while .idle must not leak into subsequent session")

        // Force disconnect -> phase returns to .idle -> further sendAudio must be dropped!
        await socket.failIncoming(URLError(.networkConnectionLost))
        let ev1 = await iterator.next()
        if case .disconnected = ev1 {
            // Expected
        } else {
            XCTFail("Expected .disconnected")
        }

        await session.sendAudio(Data(repeating: 0xBB, count: 6_400))
        await session.stop()
    }
}
