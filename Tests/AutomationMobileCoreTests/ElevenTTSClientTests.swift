import Foundation
import XCTest
@testable import AutomationMobileCore

private actor MockByteStreamTransport: HTTPByteStreamTransport {
    private(set) var requests: [HTTPRequest] = []
    private var handler: @Sendable (HTTPRequest) async throws -> HTTPByteStreamResponse

    init(handler: @escaping @Sendable (HTTPRequest) async throws -> HTTPByteStreamResponse) {
        self.handler = handler
    }

    func stream(_ request: HTTPRequest) async throws -> HTTPByteStreamResponse {
        requests.append(request)
        return try await handler(request)
    }
}

final class ElevenTTSClientTests: XCTestCase {
    func testSynthesizeStreamBuildsExpectedRequestAndAlignsPCM24kChunks() async throws {
        // Odd-sized chunks (3 bytes + 5 bytes + 4 bytes = 12 bytes) must be emitted as even-byte PCM16 chunks.
        let chunk1 = Data([0x01, 0x02, 0x03])
        let chunk2 = Data([0x04, 0x05, 0x06, 0x07, 0x08])
        let chunk3 = Data([0x09, 0x0A, 0x0B, 0x0C])

        let transport = MockByteStreamTransport { _ in
            let stream = AsyncThrowingStream<Data, Error> { continuation in
                continuation.yield(chunk1)
                continuation.yield(chunk2)
                continuation.yield(chunk3)
                continuation.finish()
            }
            return HTTPByteStreamResponse(statusCode: 200, chunks: stream)
        }

        let client = ElevenTTSClient(
            apiKey: "el-synthetic-tts-key",
            optimizeStreamingLatency: 3,
            transport: transport
        )

        let pcmStream = try await client.synthesizeStream(
            text: "Your afternoon is clear after three.",
            voiceId: "voice-synthetic-chief"
        )

        var receivedChunks: [Data] = []
        for try await chunk in pcmStream {
            XCTAssertEqual(chunk.count % 2, 0, "Every PCM16 chunk must be 2-byte aligned")
            receivedChunks.append(chunk)
        }

        let combined = receivedChunks.reduce(into: Data()) { $0.append($1) }
        XCTAssertEqual(combined, chunk1 + chunk2 + chunk3)

        let requests = await transport.requests
        XCTAssertEqual(requests.count, 1)
        let req = try XCTUnwrap(requests.first)
        XCTAssertEqual(req.method, "POST")
        XCTAssertEqual(req.headers["xi-api-key"], "el-synthetic-tts-key")
        XCTAssertEqual(req.headers["Content-Type"], "application/json")

        let comps = try XCTUnwrap(URLComponents(url: req.url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(comps.scheme, "https")
        XCTAssertEqual(comps.host, "api.elevenlabs.io")
        XCTAssertEqual(comps.path, "/v1/text-to-speech/voice-synthetic-chief/stream")
        let query = Dictionary(uniqueKeysWithValues: (comps.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(query["output_format"], "pcm_24000")
        XCTAssertEqual(query["optimize_streaming_latency"], "3")

        let bodyObj = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(req.body)) as? [String: Any])
        XCTAssertEqual(bodyObj["model_id"] as? String, "eleven_flash_v2_5")
        XCTAssertEqual(bodyObj["text"] as? String, "Your afternoon is clear after three.")
    }

    func testCancelAllDropsStaleTTSChunksImmediately() async throws {
        let streamHolder = LockedContinuationBox()

        let transport = MockByteStreamTransport { _ in
            let stream = AsyncThrowingStream<Data, Error> { continuation in
                streamHolder.set(continuation)
            }
            return HTTPByteStreamResponse(statusCode: 200, chunks: stream)
        }

        let client = ElevenTTSClient(apiKey: "el-synthetic-tts-key", transport: transport)
        let pcmStream = try await client.synthesizeStream(text: "Long spoken answer", voiceId: "voice-1")

        let consumerTask = Task<[Data], Error> {
            var chunks: [Data] = []
            for try await chunk in pcmStream {
                chunks.append(chunk)
            }
            return chunks
        }

        // Wait briefly for continuation to be registered, emit first chunk, then cancelAll().
        while !streamHolder.hasContinuation {
            await Task.yield()
        }
        streamHolder.yield(Data([0x10, 0x20, 0x30, 0x40]))
        await Task.yield()
        await Task.yield()

        await client.cancelAll()

        // Any subsequent chunk pushed by the old transport must be dropped!
        streamHolder.yield(Data([0xAA, 0xBB, 0xCC, 0xDD]))
        streamHolder.finish()

        let received = try await consumerTask.value
        XCTAssertFalse(received.contains(Data([0xAA, 0xBB, 0xCC, 0xDD])), "Stale chunks after cancelAll must be dropped")
    }

    func testNon200ResponseThrowsElevenTTSError() async {
        let transport = MockByteStreamTransport { _ in
            let stream = AsyncThrowingStream<Data, Error> { continuation in
                continuation.yield(Data("quota exceeded".utf8))
                continuation.finish()
            }
            return HTTPByteStreamResponse(statusCode: 429, chunks: stream)
        }

        let client = ElevenTTSClient(apiKey: "el-synthetic-key", transport: transport)
        do {
            _ = try await client.synthesizeStream(text: "Hello", voiceId: "voice-1")
            XCTFail("Expected HTTP 429 error")
        } catch let error as ElevenTTSError {
            XCTAssertEqual(error, .httpError(statusCode: 429, body: "quota exceeded"))
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }
    }

    func testEmptyAndTruncatedPCMStreamsThrowErrors() async throws {
        // 0-byte 200 OK stream must throw .emptyAudio rather than silently succeeding!
        let emptyTransport = MockByteStreamTransport { _ in
            let stream = AsyncThrowingStream<Data, Error> { continuation in
                continuation.finish()
            }
            return HTTPByteStreamResponse(statusCode: 200, chunks: stream)
        }
        let emptyClient = ElevenTTSClient(apiKey: "el-synthetic-key", transport: emptyTransport)
        let emptyStream = try await emptyClient.synthesizeStream(text: "Hello", voiceId: "voice-1")
        do {
            for try await _ in emptyStream {}
            XCTFail("Expected ElevenTTSError.emptyAudio")
        } catch let error as ElevenTTSError {
            XCTAssertEqual(error, .emptyAudio)
        }

        // Odd-byte (truncated Int16 PCM) stream must throw .truncatedPCM!
        let truncatedTransport = MockByteStreamTransport { _ in
            let stream = AsyncThrowingStream<Data, Error> { continuation in
                continuation.yield(Data([0x01, 0x02, 0x03]))
                continuation.finish()
            }
            return HTTPByteStreamResponse(statusCode: 200, chunks: stream)
        }
        let truncatedClient = ElevenTTSClient(apiKey: "el-synthetic-key", transport: truncatedTransport)
        let truncatedStream = try await truncatedClient.synthesizeStream(text: "Hello", voiceId: "voice-1")
        do {
            for try await _ in truncatedStream {}
            XCTFail("Expected ElevenTTSError.truncatedPCM")
        } catch let error as ElevenTTSError {
            XCTAssertEqual(error, .truncatedPCM)
        }
    }

    func testCancelAllDropsAlreadyBufferedUpstreamChunksImmediately() async throws {
        // Pre-fill upstream stream with 5 chunks BEFORE consumer pulls anything.
        let transport = MockByteStreamTransport { _ in
            let stream = AsyncThrowingStream<Data, Error> { continuation in
                for i in 1...5 {
                    continuation.yield(Data([UInt8(i), UInt8(i)]))
                }
                continuation.finish()
            }
            return HTTPByteStreamResponse(statusCode: 200, chunks: stream)
        }

        let client = ElevenTTSClient(apiKey: "el-synthetic-key", transport: transport)
        let pcmStream = try await client.synthesizeStream(text: "Buffered audio", voiceId: "voice-1")

        // Cancel BEFORE pulling -> ZERO buffered chunks may be yielded!
        await client.cancelAll()

        var received: [Data] = []
        for try await chunk in pcmStream {
            received.append(chunk)
        }
        XCTAssertTrue(received.isEmpty, "Already-buffered chunks must never be yielded after cancelAll()")
    }

    func testRecheck6_CancelAllTerminatesUpstreamStreamBetweenPulls() async throws {
        let terminated = LockedFlag()
        let box = LockedContinuationBox()

        let transport = MockByteStreamTransport { _ in
            let stream = AsyncThrowingStream<Data, Error> { continuation in
                continuation.onTermination = { _ in
                    terminated.setTrue()
                }
                box.set(continuation)
                continuation.yield(Data([0x01, 0x02]))
            }
            return HTTPByteStreamResponse(statusCode: 200, chunks: stream)
        }

        let client = ElevenTTSClient(apiKey: "el-synthetic-key", transport: transport)
        let pcmStream = try await client.synthesizeStream(text: "Hello", voiceId: "voice-1")
        var iterator = pcmStream.makeAsyncIterator()

        // Pull first chunk so consumer is now paused BETWEEN pulls.
        let first = try await iterator.next()
        XCTAssertEqual(first, Data([0x01, 0x02]))
        XCTAssertFalse(terminated.value)

        // Calling `cancelAll()` between pulls MUST immediately terminate upstream without waiting for another pull!
        await client.cancelAll()
        XCTAssertTrue(terminated.value, "Upstream stream onTermination must fire immediately on cancelAll() between pulls")

        let nextChunk = try await iterator.next()
        XCTAssertNil(nextChunk)
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false

    var value: Bool {
        lock.withLock { flag }
    }

    func setTrue() {
        lock.withLock { flag = true }
    }
}

private final class LockedContinuationBox: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: AsyncThrowingStream<Data, Error>.Continuation?

    var hasContinuation: Bool {
        lock.withLock { continuation != nil }
    }

    func set(_ cont: AsyncThrowingStream<Data, Error>.Continuation) {
        lock.withLock { continuation = cont }
    }

    func yield(_ data: Data) {
        let cont = lock.withLock { continuation }
        cont?.yield(data)
    }

    func finish() {
        let cont = lock.withLock { continuation }
        cont?.finish()
    }
}
