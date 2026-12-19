import Foundation

// MARK: - Injectable HTTP Byte-Stream Transport

public struct HTTPByteStreamResponse: Sendable {
    public let statusCode: Int
    public let headers: [String: String]
    public let chunks: AsyncThrowingStream<Data, Error>

    public init(
        statusCode: Int,
        headers: [String: String] = [:],
        chunks: AsyncThrowingStream<Data, Error>
    ) {
        self.statusCode = statusCode
        self.headers = headers
        self.chunks = chunks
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
                        if buffer.count >= targetChunkSize {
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
            chunks: chunks
        )
    }
}

// MARK: - TTS Client Protocol & Errors

public protocol TTSStreamClient: Sendable {
    func synthesizeStream(text: String, voiceId: String) async throws -> AsyncThrowingStream<Data, Error>
    func cancelAll() async
}

public extension TTSStreamClient {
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
        guard !apiKey.isEmpty else {
            throw ElevenTTSError.missingAPIKey
        }
        let cleanedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanedText.isEmpty else {
            throw ElevenTTSError.emptyText
        }

        let url = try Self.makeStreamURL(
            voiceId: voiceId,
            optimizeStreamingLatency: optimizeStreamingLatency
        )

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
                "Accept": "application/octet-stream",
            ],
            body: bodyData
        )

        // Supersede any stale in-flight TTS streams immediately.
        activeGeneration &+= 1
        let myGeneration = activeGeneration
        await cancelTrackedStreams()

        let response = try await transport.stream(request)

        guard response.statusCode == 200 else {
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

        guard activeGeneration == myGeneration, !Task.isCancelled else {
            throw CancellationError()
        }

        let streamID = UUID()
        let pullState = TTSPullState(upstream: response.chunks)
        activePullStates[streamID] = pullState

        // Pull-based unfolding stream guarantees zero buffered chunks can leak after `cancelAll()`
        // or a newer synthesis generation, tears down upstream immediately on cancel, and validates
        // non-empty / even-byte PCM completion.
        return AsyncThrowingStream<Data, Error>(unfolding: { [weak self] in
            guard let self else {
                await pullState.close()
                return nil
            }
            while true {
                guard !Task.isCancelled, await self.isCurrentGeneration(myGeneration) else {
                    await self.closeStream(id: streamID)
                    return nil
                }

                let pullTask = Task<Data?, Error> {
                    try await pullState.nextRawChunk()
                }
                await self.registerPullTask(id: streamID, task: pullTask)

                let rawChunk: Data?
                do {
                    rawChunk = try await withTaskCancellationHandler {
                        try await pullTask.value
                    } onCancel: {
                        pullTask.cancel()
                    }
                } catch is CancellationError {
                    await self.closeStream(id: streamID)
                    return nil
                } catch {
                    await self.closeStream(id: streamID)
                    if await self.isCurrentGeneration(myGeneration) {
                        throw error
                    }
                    return nil
                }

                await self.removePullTask(id: streamID)

                guard !Task.isCancelled, await self.isCurrentGeneration(myGeneration) else {
                    await self.closeStream(id: streamID)
                    return nil
                }

                guard let rawChunk else {
                    await self.closeStream(id: streamID)
                    try await pullState.validateEndOfStream()
                    return nil
                }

                if let aligned = await pullState.alignChunk(rawChunk) {
                    return aligned
                }
            }
        })
    }

    private func isCurrentGeneration(_ generation: UInt64) -> Bool {
        activeGeneration == generation
    }

    private func registerPullTask(id: UUID, task: Task<Data?, Error>) {
        activePullTasks[id] = task
    }

    private func removePullTask(id: UUID) {
        activePullTasks.removeValue(forKey: id)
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

    init(upstream: AsyncThrowingStream<Data, Error>) {
        self.iterator = upstream.makeAsyncIterator()
    }

    func close() {
        isClosed = true
        iterator = nil
    }

    func nextRawChunk() async throws -> Data? {
        guard !isClosed, var iter = iterator else { return nil }
        // Move iterator ownership out while awaiting so `close()` can never retain a stale reference.
        iterator = nil
        let next = try await iter.next()
        if !isClosed && !Task.isCancelled && next != nil {
            iterator = iter
        }
        return next
    }

    func alignChunk(_ rawChunk: Data) -> Data? {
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

    func validateEndOfStream() throws {
        if carryByte != nil {
            throw ElevenTTSError.truncatedPCM
        }
        if totalEmittedBytes == 0 {
            throw ElevenTTSError.emptyAudio
        }
    }
}
