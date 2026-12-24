import Foundation

// MARK: - Scribe Events & Protocols

public enum ScribeEvent: Sendable, Equatable {
    case connected
    case partial(String)
    case committed(String)
    case turnProbability(Double)
    case disconnected(String?)
}

public protocol ScribeSessionProtocol: Sendable {
    func makeEventStream() async -> AsyncStream<ScribeEvent>
    func start() async throws
    func sendAudio(_ pcm16kMono: Data) async
    func commit() async
    func stop() async
}

public protocol ScribeSessionFactory: Sendable {
    func makeSession() -> any ScribeSessionProtocol
}

public enum ScribeSessionError: Error, Sendable, Equatable, LocalizedError {
    case missingAPIKey
    case invalidURL

    public var errorDescription: String? {
        switch self {
        case .missingAPIKey:
            return "ElevenLabs API key is missing."
        case .invalidURL:
            return "Failed to construct ElevenLabs Scribe realtime URL."
        }
    }
}

// MARK: - Continuous Multi-Turn ElevenLabs Scribe v3 Live Client

/// Continuous multi-turn ElevenLabs Scribe v3 Live WebSocket client.
///
/// Important draft-safety rule: `ScribeLiveSession` NEVER owns or clears the conversational draft.
/// Server segment auto-commits (~36 s) simply emit `.committed(text)` and socket drops emit
/// `.disconnected(reason)` while leaving the caller's `DraftBuffer` untouched.
public actor ScribeLiveSession: ScribeSessionProtocol {
    public static let sampleRate: Int = 16_000
    public static let frameBytes: Int = 3_200 // 100 ms of 16 kHz mono Int16 PCM
    public static let maxPreReadyBufferBytes: Int = 10 * 32_000 // 10 s cap while handshaking

    private enum Phase {
        case idle
        case opening
        case updatingKeyterms
        case streaming
        case stopped
    }

    private let apiKey: String
    private let keyterms: [String]
    private let webSocketFactory: any WebSocketFactory

    private var phase: Phase = .idle
    private var generation: UInt64 = 0
    private var connection: (any WebSocketConnection)?
    private var receiveTask: Task<Void, Never>?
    private var bufferedPCM = Data()
    private var pendingCommit = false
    private var isFlushing = false
    private var eventContinuations: [UUID: AsyncStream<ScribeEvent>.Continuation] = [:]

    public init(
        apiKey: String,
        keyterms: [String] = [],
        webSocketFactory: any WebSocketFactory = URLSessionWebSocketFactory()
    ) {
        self.apiKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        self.keyterms = Self.sanitizeKeyterms(keyterms)
        self.webSocketFactory = webSocketFactory
    }

    public static func makeRealtimeURL() throws -> URL {
        guard var components = URLComponents(string: "wss://api.elevenlabs.io/v1/speech-to-text/realtime") else {
            throw ScribeSessionError.invalidURL
        }
        components.queryItems = [
            URLQueryItem(name: "model_id", value: "scribe_v3_live"),
            URLQueryItem(name: "audio_format", value: "pcm_16000"),
            URLQueryItem(name: "commit_strategy", value: "manual"),
            // Restrict identification to this pair. Open-ended multilingual
            // mode is prone to guessing other languages for short replies.
            URLQueryItem(name: "language_code", value: "en"),
            URLQueryItem(name: "secondary_languages", value: "ru"),
            URLQueryItem(name: "no_verbatim", value: "false"),
        ]
        guard let url = components.url else {
            throw ScribeSessionError.invalidURL
        }
        return url
    }

    public func makeEventStream() -> AsyncStream<ScribeEvent> {
        let id = UUID()
        return AsyncStream { continuation in
            self.eventContinuations[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeContinuation(id: id) }
            }
        }
    }

    private func removeContinuation(id: UUID) {
        eventContinuations.removeValue(forKey: id)
    }

    public func start() async throws {
        guard !apiKey.isEmpty else {
            throw ScribeSessionError.missingAPIKey
        }
        let url = try Self.makeRealtimeURL()

        generation &+= 1
        let myGeneration = generation
        await tearDownSocket(code: 1000, reason: "Restarting")

        phase = .opening
        pendingCommit = false

        let ws = try await webSocketFactory.connect(
            url: url,
            headers: ["xi-api-key": apiKey]
        )

        guard generation == myGeneration, !Task.isCancelled else {
            await ws.close(code: 1000, reason: "Superseded")
            throw CancellationError()
        }

        connection = ws
        receiveTask = Task {
            await self.receiveLoop(connection: ws, generation: myGeneration)
        }
    }

    /// Streams raw 16 kHz mono signed Int16 PCM audio into Scribe.
    /// Audio arriving while `.idle` or `.stopped` is dropped (never buffered unboundedly).
    /// Audio arriving during handshake (`.opening`/`.updatingKeyterms`) is bounded and flushed once ready.
    public func sendAudio(_ pcm16kMono: Data) async {
        guard !pcm16kMono.isEmpty else { return }
        switch phase {
        case .idle, .stopped:
            return
        case .opening, .updatingKeyterms:
            // A socket can stay open without ever completing the handshake.
            // Let the engine replace it instead of silently dropping every new turn.
            guard pcm16kMono.count <= Self.maxPreReadyBufferBytes - bufferedPCM.count else {
                await handleUnexpectedDisconnect(reason: Self.handshakeOverflow, generation: generation)
                return
            }
            appendBoundedPCM(pcm16kMono)
        case .streaming:
            appendBoundedPCM(pcm16kMono)
            await flushBufferedAudio()
        }
    }

    static let handshakeOverflow = "Speech recognition did not start in time. Some audio was lost."

    private func appendBoundedPCM(_ pcm16kMono: Data) {
        bufferedPCM.append(pcm16kMono)
        if bufferedPCM.count > Self.maxPreReadyBufferBytes {
            // Re-copy into a fresh compact Data so Swift Foundation's backing storage releases
            // dropped prefix bytes instead of growing RSS unboundedly over long stalled writes.
            let keepBytes = Self.maxPreReadyBufferBytes - (Self.maxPreReadyBufferBytes % 2)
            bufferedPCM = Data(bufferedPCM.suffix(keepBytes))
        } else if bufferedPCM.startIndex >= 65_536 {
            bufferedPCM = Data(bufferedPCM)
        }
    }

    /// Explicitly commits the current Scribe segment (`commit: true`) without closing the socket.
    public func commit() async {
        switch phase {
        case .idle, .stopped:
            return
        case .opening, .updatingKeyterms, .streaming:
            pendingCommit = true
            await flushBufferedAudio()
        }
    }

    /// Explicitly closes the WebSocket and cancels background loops without emitting an error disconnect.
    public func stop() async {
        generation &+= 1
        phase = .stopped
        bufferedPCM.removeAll(keepingCapacity: false)
        pendingCommit = false
        await tearDownSocket(code: 1000, reason: "Stopped")
        finishAllStreams()
    }

    // MARK: - Receive Loop & Wire Parsing

    private func receiveLoop(connection ws: any WebSocketConnection, generation myGeneration: UInt64) async {
        while !Task.isCancelled {
            do {
                let text = try await ws.receiveText()
                guard self.generation == myGeneration else { break }
                await handleIncomingFrame(text, generation: myGeneration)
            } catch {
                if !Task.isCancelled && self.generation == myGeneration && phase != .stopped {
                    await handleUnexpectedDisconnect(reason: error.localizedDescription, generation: myGeneration)
                }
                break
            }
        }
    }

    private func handleIncomingFrame(_ rawText: String, generation myGeneration: UInt64) async {
        guard let data = rawText.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let messageType = json["message_type"] as? String else {
            return
        }

        // Optional turn_probability telemetry: decode safely if present, never crash if absent.
        if let probability = extractTurnProbability(from: json) {
            emit(.turnProbability(probability))
        }

        switch messageType {
        case "session_started":
            guard phase == .opening else { return }
            if !keyterms.isEmpty {
                phase = .updatingKeyterms
                do {
                    try await sendJSON([
                        "message_type": "update_keyterms",
                        "keyterms": keyterms,
                    ])
                } catch {
                    await handleUnexpectedDisconnect(reason: error.localizedDescription, generation: myGeneration)
                }
            } else {
                await enterStreaming(generation: myGeneration)
            }

        case "keyterms_updated", "keyterms_update_rejected":
            guard phase == .updatingKeyterms else { return }
            await enterStreaming(generation: myGeneration)

        case "partial_transcript":
            if let text = json["text"] as? String {
                emit(.partial(text))
            }

        case "committed_transcript":
            if let text = json["text"] as? String {
                emit(.committed(text))
            }

        case "committed_transcript_with_timestamps", "warning":
            // Ignored to avoid duplicating committed_transcript text; turn_probability already checked above.
            break

        case "turn_probability", "end_of_turn":
            // Optional dedicated probability event already emitted above if numeric field present.
            break

        default:
            // Treat explicit Scribe error events as a disconnect so the caller keeps its draft safe.
            if messageType.contains("error") || messageType == "quota_exceeded" || messageType == "auth_error" {
                let detail = (json["error"] as? String)
                    ?? (json["message"] as? String)
                    ?? messageType
                await handleUnexpectedDisconnect(reason: detail, generation: myGeneration)
            }
        }
    }

    private func extractTurnProbability(from json: [String: Any]) -> Double? {
        let keys = ["turn_probability", "end_of_turn_probability", "eou_probability"]
        for key in keys {
            if let value = json[key] as? Double {
                return value
            }
            if let value = json[key] as? NSNumber {
                return value.doubleValue
            }
        }
        return nil
    }

    private func enterStreaming(generation myGeneration: UInt64) async {
        guard self.generation == myGeneration else { return }
        phase = .streaming
        await flushBufferedAudio()
        guard self.generation == myGeneration, phase == .streaming else { return }
        emit(.connected)
    }

    // MARK: - Outbound Audio Framing

    private func flushBufferedAudio() async {
        guard phase == .streaming, connection != nil, !isFlushing else { return }
        isFlushing = true
        defer { isFlushing = false }
        let myGeneration = generation

        while phase == .streaming, connection != nil, self.generation == myGeneration {
            // Always keep PCM Int16 even-byte alignment when sending frames.
            if bufferedPCM.count >= Self.frameBytes {
                let chunk = Data(bufferedPCM.prefix(Self.frameBytes))
                bufferedPCM.removeFirst(Self.frameBytes)
                let shouldCommit = pendingCommit && bufferedPCM.count < 2
                if shouldCommit { pendingCommit = false }
                do {
                    try await sendAudioChunk(chunk, commit: shouldCommit)
                } catch {
                    await handleUnexpectedDisconnect(reason: error.localizedDescription, generation: myGeneration)
                    return
                }
                continue
            }

            let evenRemainderCount = bufferedPCM.count - (bufferedPCM.count % 2)
            if evenRemainderCount > 0 {
                let chunk = Data(bufferedPCM.prefix(evenRemainderCount))
                bufferedPCM.removeFirst(evenRemainderCount)
                if bufferedPCM.isEmpty {
                    bufferedPCM = Data()
                } else if bufferedPCM.startIndex >= 65_536 {
                    bufferedPCM = Data(bufferedPCM)
                }
                let shouldCommit = pendingCommit
                if shouldCommit { pendingCommit = false }
                do {
                    try await sendAudioChunk(chunk, commit: shouldCommit)
                } catch {
                    await handleUnexpectedDisconnect(reason: error.localizedDescription, generation: myGeneration)
                    return
                }
                continue
            }

            if pendingCommit {
                // An empty commit frame is valid when the last full audio chunk already went out.
                pendingCommit = false
                do {
                    try await sendAudioChunk(Data(), commit: true)
                } catch {
                    await handleUnexpectedDisconnect(reason: error.localizedDescription, generation: myGeneration)
                    return
                }
                continue
            }

            break
        }
    }

    private func sendAudioChunk(_ pcm: Data, commit: Bool) async throws {
        try await sendJSON([
            "message_type": "input_audio_chunk",
            "audio_base_64": pcm.base64EncodedString(),
            "sample_rate": Self.sampleRate,
            "commit": commit,
        ])
    }

    private func sendJSON(_ payload: [String: Any]) async throws {
        guard let ws = connection else { return }
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.withoutEscapingSlashes])
        guard let text = String(data: data, encoding: .utf8) else { return }
        try await ws.send(text: text)
    }

    private func handleUnexpectedDisconnect(reason: String?, generation myGeneration: UInt64) async {
        guard self.generation == myGeneration, phase != .stopped, phase != .idle else { return }
        generation &+= 1
        phase = .idle
        bufferedPCM.removeAll(keepingCapacity: false)
        pendingCommit = false
        emit(.disconnected(reason))
        await tearDownSocket(code: 1006, reason: nil)
    }

    private func tearDownSocket(code: Int, reason: String?) async {
        receiveTask?.cancel()
        receiveTask = nil
        if let ws = connection {
            connection = nil
            await ws.close(code: code, reason: reason)
        }
    }

    private func emit(_ event: ScribeEvent) {
        for continuation in eventContinuations.values {
            continuation.yield(event)
        }
    }

    private func finishAllStreams() {
        let active = eventContinuations
        eventContinuations.removeAll()
        for continuation in active.values {
            continuation.finish()
        }
    }

    private static func sanitizeKeyterms(_ terms: [String]) -> [String] {
        var result: [String] = []
        var remaining = 1_000
        for raw in terms {
            let term = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            let count = term.unicodeScalars.count
            guard count > 0, count <= remaining else { continue }
            result.append(term)
            remaining -= count
            if result.count == 100 || remaining == 0 { break }
        }
        return result
    }
}

public struct DefaultScribeSessionFactory: ScribeSessionFactory {
    private let apiKey: String
    private let keyterms: [String]
    private let webSocketFactory: any WebSocketFactory

    public init(
        apiKey: String,
        keyterms: [String] = [],
        webSocketFactory: any WebSocketFactory = URLSessionWebSocketFactory()
    ) {
        self.apiKey = apiKey
        self.keyterms = keyterms
        self.webSocketFactory = webSocketFactory
    }

    public func makeSession() -> any ScribeSessionProtocol {
        ScribeLiveSession(
            apiKey: apiKey,
            keyterms: keyterms,
            webSocketFactory: webSocketFactory
        )
    }
}
