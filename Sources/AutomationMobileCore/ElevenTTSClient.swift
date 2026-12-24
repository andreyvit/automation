import Foundation

// MARK: - Injectable HTTP Byte-Stream Transport

public struct HTTPByteStreamResponse: Sendable {
    public let statusCode: Int
    public let headers: [String: String]
    public let chunks: AsyncThrowingStream<Data, Error>
    public let cancel: @Sendable () -> Void

    public init(
        statusCode: Int,
        headers: [String: String] = [:],
        chunks: AsyncThrowingStream<Data, Error>,
        cancel: @escaping @Sendable () -> Void = {}
    ) {
        self.statusCode = statusCode
        self.headers = headers
        self.chunks = chunks
        self.cancel = cancel
    }
}

public protocol HTTPByteStreamTransport: Sendable {
    func stream(_ request: HTTPRequest) async throws -> HTTPByteStreamResponse
}

public struct URLSessionHTTPByteStreamTransport: HTTPByteStreamTransport {
    private let session: URLSession
    private let chunkSize: Int

    public init(session: URLSession = .shared, chunkSize: Int = 4_096) {
        self.session = session
        self.chunkSize = max(2, chunkSize - (chunkSize % 2))
    }

    public func stream(_ request: HTTPRequest) async throws -> HTTPByteStreamResponse {
        var urlRequest = URLRequest(url: request.url)
        urlRequest.httpMethod = request.method
        urlRequest.cachePolicy = .reloadIgnoringLocalCacheData
        for (name, value) in request.headers {
            urlRequest.setValue(value, forHTTPHeaderField: name)
        }
        urlRequest.httpBody = request.body

        let (asyncBytes, response) = try await session.bytes(for: urlRequest)
        guard let http = response as? HTTPURLResponse else {
            throw ElevenTTSError.invalidResponse("Non-HTTP response.")
        }

        var responseHeaders: [String: String] = [:]
        for (key, value) in http.allHeaderFields {
            responseHeaders[String(describing: key)] = String(describing: value)
        }

        let targetChunkSize = chunkSize
        let flushLines = request.url.lastPathComponent == "with-timestamps"
        let chunks = AsyncThrowingStream<Data, Error> { continuation in
            let producer = Task {
                var buffer = Data()
                buffer.reserveCapacity(targetChunkSize)
                do {
                    for try await byte in asyncBytes {
                        if Task.isCancelled {
                            continuation.finish(throwing: CancellationError())
                            return
                        }
                        buffer.append(byte)
                        if buffer.count >= targetChunkSize || (flushLines && byte == 10) {
                            continuation.yield(buffer)
                            buffer.removeAll(keepingCapacity: true)
                        }
                    }
                    if !buffer.isEmpty && !Task.isCancelled {
                        continuation.yield(buffer)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                producer.cancel()
            }
        }

        return HTTPByteStreamResponse(
            statusCode: http.statusCode,
            headers: responseHeaders,
            chunks: chunks,
            cancel: { asyncBytes.task.cancel() }
        )
    }
}

// MARK: - TTS Client Protocol & Errors

public protocol TTSStreamClient: Sendable {
    func synthesizeStream(text: String, voiceId: String) async throws -> AsyncThrowingStream<Data, Error>
    func synthesizeReply(text: String, voiceId: String, timing: SpeechTiming) async throws -> AsyncThrowingStream<Data, Error>
    func cancelAll() async
}

public extension TTSStreamClient {
    func synthesizeReply(text: String, voiceId: String, timing: SpeechTiming) async throws -> AsyncThrowingStream<Data, Error> {
        try await synthesizeStream(text: text, voiceId: voiceId)
    }
    func cancelAll() async {}
}

public enum ElevenTTSError: Error, Sendable, Equatable, LocalizedError {
    case missingAPIKey
    case emptyText
    case emptyAudio
    case truncatedPCM
    case invalidVoiceID(String)
    case invalidURL
    case httpError(statusCode: Int, body: String)
    case invalidResponse(String)

    public var errorDescription: String? {
        switch self {
        case .missingAPIKey:
            return "ElevenLabs API key is missing."
        case .emptyText:
            return "Cannot synthesize empty text."
        case .emptyAudio:
            return "ElevenLabs TTS returned an empty audio stream."
        case .truncatedPCM:
            return "ElevenLabs TTS returned a truncated PCM audio stream."
        case .invalidVoiceID(let id):
            return "Invalid ElevenLabs voice ID: \(id)"
        case .invalidURL:
            return "Failed to build ElevenLabs TTS URL."
        case .httpError(let statusCode, let body):
            let preview = body.prefix(200)
            return "ElevenLabs TTS HTTP \(statusCode): \(preview)"
        case .invalidResponse(let detail):
            return "Invalid ElevenLabs TTS response: \(detail)"
        }
    }
}

// MARK: - ElevenLabs HTTP Streaming PCM 24 kHz TTS Client

/// Streams raw 24 kHz mono signed Int16 PCM audio from ElevenLabs Flash v2.5.
///
/// Feeding raw PCM directly into `AVAudioPlayerNode` inside `AVAudioEngine` gives
/// hardware Voice Processing AEC its exact reference signal for barge-in.
public actor ElevenTTSClient: TTSStreamClient {
    public static let defaultModelId = "eleven_flash_v2_5"
    public static let outputFormat = "pcm_24000"
    public static let sampleRate: Double = 24_000

    private let apiKey: String
    private let modelId: String
    private let optimizeStreamingLatency: Int?
    private let transport: any HTTPByteStreamTransport

    private var activeGeneration: UInt64 = 0
    private var activePullTasks: [UUID: Task<Data?, Error>] = [:]
    private var activePullStates: [UUID: TTSPullState] = [:]

    public init(
        apiKey: String,
        modelId: String = ElevenTTSClient.defaultModelId,
        optimizeStreamingLatency: Int? = nil,
        transport: any HTTPByteStreamTransport = URLSessionHTTPByteStreamTransport()
    ) {
        self.apiKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        self.modelId = modelId
        self.optimizeStreamingLatency = optimizeStreamingLatency
        self.transport = transport
    }

    public static func makeStreamURL(
        voiceId: String,
        optimizeStreamingLatency: Int? = nil
    ) throws -> URL {
        let trimmedVoice = voiceId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedVoice.isEmpty,
              let encodedVoice = trimmedVoice.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else {
            throw ElevenTTSError.invalidVoiceID(voiceId)
        }
        guard var components = URLComponents(
            string: "https://api.elevenlabs.io/v1/text-to-speech/\(encodedVoice)/stream"
        ) else {
            throw ElevenTTSError.invalidURL
        }
        var items = [URLQueryItem(name: "output_format", value: Self.outputFormat)]
        if let latency = optimizeStreamingLatency {
            items.append(URLQueryItem(name: "optimize_streaming_latency", value: String(latency)))
        }
        components.queryItems = items
        guard let url = components.url else {
            throw ElevenTTSError.invalidURL
        }
        return url
    }

    public func cancelAll() async {
        activeGeneration &+= 1
        await cancelTrackedStreams()
    }

    public func synthesizeStream(text: String, voiceId: String) async throws -> AsyncThrowingStream<Data, Error> {
        try await stream(text: text, voiceId: voiceId, timing: nil)
    }

    public func synthesizeReply(text: String, voiceId: String, timing: SpeechTiming) async throws -> AsyncThrowingStream<Data, Error> {
        try await stream(text: text, voiceId: voiceId, timing: timing)
    }

    private func stream(text: String, voiceId: String, timing: SpeechTiming?) async throws -> AsyncThrowingStream<Data, Error> {
        guard !apiKey.isEmpty else {
            throw ElevenTTSError.missingAPIKey
        }
        let cleanedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanedText.isEmpty else {
            throw ElevenTTSError.emptyText
        }

        var url = try Self.makeStreamURL(
            voiceId: voiceId,
            optimizeStreamingLatency: optimizeStreamingLatency
        )

        if timing != nil {
            url.appendPathComponent("with-timestamps")
        }
        let bodyDict: [String: Any] = [
            "text": cleanedText,
            "model_id": modelId,
        ]
        let bodyData = try JSONSerialization.data(withJSONObject: bodyDict, options: [.sortedKeys])

        let request = HTTPRequest(
            method: "POST",
            url: url,
            headers: [
                "xi-api-key": apiKey,
                "Content-Type": "application/json",
                "Accept": timing == nil ? "application/octet-stream" : "application/json",
            ],
            body: bodyData
        )

        // Supersede any stale in-flight TTS streams immediately.
        activeGeneration &+= 1
        let myGeneration = activeGeneration
        await cancelTrackedStreams()

        let response = try await transport.stream(request)

        guard activeGeneration == myGeneration, !Task.isCancelled else {
            response.cancel()
            throw CancellationError()
        }
        guard response.statusCode == 200 else {
            defer { response.cancel() }
            var errorBytes = Data()
            do {
                for try await chunk in response.chunks {
                    errorBytes.append(chunk)
                    if errorBytes.count >= 1024 { break }
                }
            } catch {
                // Best-effort error body read.
            }
            let message = String(decoding: errorBytes, as: UTF8.self)
            throw ElevenTTSError.httpError(statusCode: response.statusCode, body: message)
        }

        let streamID = UUID()
        let pullState = TTSPullState(response: response, timing: timing)
        activePullStates[streamID] = pullState

        // Pull-based unfolding stream guarantees zero buffered chunks can leak after `cancelAll()`
        // or a newer synthesis generation, tears down upstream immediately on cancel, and validates
        // non-empty / even-byte PCM completion.
        return AsyncThrowingStream<Data, Error>(unfolding: { [weak self] in
            guard let self else {
                await pullState.close()
                return nil
            }
            return try await self.pull(id: streamID, generation: myGeneration)
        })
    }

    private func pull(id: UUID, generation: UInt64) async throws -> Data? {
        guard !Task.isCancelled, generation == activeGeneration, let state = activePullStates[id] else {
            await closeStream(id: id)
            return nil
        }
        // Register before suspending so cancelAll() can always stop an unfinished record.
        let task = Task { try await state.nextChunk() }
        activePullTasks[id] = task
        defer { activePullTasks.removeValue(forKey: id) }
        do {
            let chunk = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
            guard !Task.isCancelled, generation == activeGeneration, let chunk else {
                await closeStream(id: id)
                return nil
            }
            return chunk
        } catch {
            await closeStream(id: id)
            if error is CancellationError || Task.isCancelled || generation != activeGeneration { return nil }
            throw error
        }
    }

    private func closeStream(id: UUID) async {
        if let task = activePullTasks.removeValue(forKey: id) {
            task.cancel()
        }
        if let state = activePullStates.removeValue(forKey: id) {
            await state.close()
        }
    }

    private func cancelTrackedStreams() async {
        let tasks = activePullTasks
        activePullTasks.removeAll()
        for task in tasks.values {
            task.cancel()
        }
        let states = activePullStates
        activePullStates.removeAll()
        for state in states.values {
            await state.close()
        }
    }
}

private actor TTSPullState {
    private var iterator: AsyncThrowingStream<Data, Error>.AsyncIterator?
    private var isClosed: Bool = false
    private var carryByte: UInt8?
    private var totalEmittedBytes: Int = 0

    private let timing: SpeechTiming?
    private var remainder = Data()
    private var pending = Data()

    private let cancelResponse: @Sendable () -> Void

    init(response: HTTPByteStreamResponse, timing: SpeechTiming?) {
        self.cancelResponse = response.cancel
        self.timing = timing
        self.iterator = response.chunks.makeAsyncIterator()
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        cancelResponse()
        iterator = nil
        remainder = Data()
        pending = Data()
    }

    func nextChunk() async throws -> Data? {
        while let raw = try await nextRawChunk() {
            if let aligned = alignChunk(raw) { return aligned }
        }
        guard !isClosed, !Task.isCancelled else { return nil }
        if carryByte != nil { throw ElevenTTSError.truncatedPCM }
        if totalEmittedBytes == 0 { throw ElevenTTSError.emptyAudio }
        timing?.finish()
        return nil
    }

    private func nextRawChunk() async throws -> Data? {
        guard !isClosed, var iter = iterator else { return nil }
        // Move iterator ownership out while awaiting so `close()` can never retain a stale reference.
        iterator = nil
        while !isClosed && !Task.isCancelled {
            if remainder.isEmpty {
                let bytes = try await iter.next()
                guard !isClosed, !Task.isCancelled else { return nil }
                guard let bytes else {
                    // The last JSON record need not have a trailing newline.
                    guard let timing, !pending.isEmpty else { return nil }
                    return try decodeLine(timing)
                }
                if timing == nil {
                    iterator = iter
                    return bytes
                }
                remainder = bytes
            }
            // Scan only new bytes, even when a large record arrives one byte at a time.
            let newline = remainder.firstIndex(of: 10)
            let part = remainder[..<(newline ?? remainder.endIndex)]
            guard pending.count + part.count <= 8_388_608 else {
                throw ElevenTTSError.invalidResponse("Oversized speech record")
            }
            pending.append(part)
            remainder = remainder.dropFirst(part.count + (newline == nil ? 0 : 1))
            if newline != nil, let timing, let audio = try decodeLine(timing) {
                iterator = iter
                return audio
            }
        }
        return nil
    }

    private func decodeLine(_ timing: SpeechTiming) throws -> Data? {
        defer { pending.removeAll(keepingCapacity: true) }
        guard pending.contains(where: { $0 != 13 && $0 != 32 && $0 != 9 }) else { return nil }
        let audio = try timing.decode(pending)
        return audio.isEmpty ? nil : audio
    }

    private func alignChunk(_ rawChunk: Data) -> Data? {
        guard !rawChunk.isEmpty else { return nil }
        var aligned = Data()
        if let carry = carryByte {
            aligned.reserveCapacity(rawChunk.count + 1)
            aligned.append(carry)
            aligned.append(rawChunk)
            carryByte = nil
        } else {
            aligned = rawChunk
        }
        if aligned.count % 2 != 0 {
            carryByte = aligned.removeLast()
        }
        guard !aligned.isEmpty else { return nil }
        totalEmittedBytes += aligned.count
        return aligned
    }
}

/// One timeline per reply. Only rendered source samples count, even if synthesis runs ahead.
public final class SpeechTiming: @unchecked Sendable {
    private struct Record: Decodable {
        let audio: Data
        let alignment: Result<Alignment?, Error>

        private enum CodingKeys: String, CodingKey { case audio_base64, alignment }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            audio = try fields.decodeIfPresent(Data.self, forKey: .audio_base64) ?? Data()
            // Optional metadata must never turn playable PCM into a synthesis failure.
            alignment = Result { try fields.decodeIfPresent(Alignment.self, forKey: .alignment) }
        }
    }

    private struct Alignment: Decodable {
        let characters: [String]
        let character_end_times_seconds: [Double]
    }

    private struct Word {
        let text: String
        let end: Double
    }

    private let lock = NSLock()
    private var words: [Word] = []
    private var partial = ""
    private var lastEnd = 0.0
    private var valid = true

    public init() {}

    func decode(_ line: Data) throws -> Data {
        let record = try JSONDecoder().decode(Record.self, from: line)
        switch record.alignment {
        case .success(let alignment?):
            lock.withLock { append(alignment) }
        case .success(nil):
            break
        case .failure:
            // Don't join word fragments across a corrupt alignment.
            lock.withLock { valid = false }
        }
        return record.audio
    }

    // Times are absolute within the reply. An alignment can span many later PCM
    // records, and the next alignment can continue a word from this one.
    private func append(_ alignment: Alignment) {
        guard valid else { return }
        let ends = alignment.character_end_times_seconds
        guard ends.count == alignment.characters.count else {
            valid = false
            return
        }
        for (text, end) in zip(alignment.characters, ends) {
            guard end.isFinite, end >= lastEnd else {
                valid = false
                return
            }
            if text.isEmpty { lastEnd = end }
            for character in text {
                if character.isWhitespace {
                    finishWord()
                } else {
                    partial.append(character)
                }
                lastEnd = end
            }
        }
    }

    private func finishWord() {
        guard !partial.isEmpty else { return }
        words.append(Word(text: partial, end: lastEnd))
        partial = ""
    }

    fileprivate func finish() {
        lock.withLock { finishWord() }
    }

    /// Only whole words ending in the last four seconds of rendered audio.
    func playedExcerpt(at seconds: Double) -> String? {
        lock.withLock {
            guard valid, seconds.isFinite, seconds > 0 else { return nil }
            let recent = words.reversed().lazy.drop { $0.end > seconds }
                .prefix { $0.end > seconds - 4 }
            let text = Self.excerpt(recent, limit: 160, reverse: true, escape: false)
            return text.isEmpty ? nil : text
        }
    }

    func interruption(at seconds: Double) -> String? {
        lock.withLock {
            guard valid, seconds.isFinite, seconds > 0, seconds <= lastEnd else { return nil }
            let cut = words.firstIndex { $0.end > seconds } ?? words.endIndex
            let before = Self.excerpt(words[..<cut].reversed(), limit: 160, reverse: true, escape: true)
            let after = Self.excerpt(words[cut...], limit: 80, reverse: false, escape: true)
            guard !before.isEmpty || !after.isEmpty else { return nil }
            let excerpt = [before, "⟦interrupted⟧", after].filter { !$0.isEmpty }.joined(separator: " ")
            return "Previous answer interrupted near \(String(format: "%.2f", seconds))s of source audio. The marker estimates where playback stopped. The next word may have started. \(excerpt)"
        }
    }

    private static func excerpt(_ words: some Sequence<Word>, limit: Int, reverse: Bool, escape: Bool) -> String {
        var parts: [String] = []
        var remaining = limit
        for word in words {
            guard word.text.utf8.count <= remaining else { break }
            let text = escape ? word.text
                .replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
                .replacingOccurrences(of: "⟦", with: "&#10214;") : word.text
            guard text.utf8.count <= remaining else { break }
            parts.append(text)
            remaining -= text.utf8.count + 1
        }
        if reverse { parts.reverse() }
        return parts.joined(separator: " ")
    }
}
