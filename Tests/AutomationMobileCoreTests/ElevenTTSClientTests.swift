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

    func testTimestampedReplyStreamsSparseAbsoluteAlignmentAndFragmentedPCM() async throws {
        // The first alignment ends at 0.43s, well ahead of the first ~0.1s of PCM.
        // The next alignment arrives on its own and continues "latte" at 0.46s.
        let head = Data(repeating: 1, count: 4_801)
        let middle = Data(repeating: 2, count: 4_800)
        let tail = Data(repeating: 3, count: 23_999)
        let audioOnly = #"{"audio_base64":"\#(middle.base64EncodedString())","alignment":null,"normalized_alignment":null}"#
        let fixture = """
         \r
        {"audio_base64":"\(head.base64EncodedString())","alignment":{"characters":["C","a","f","é"," ","l","a"],"character_start_times_seconds":[0,0.08,0.14,0.21,0.30,0.33,0.38],"character_end_times_seconds":[0.08,0.14,0.21,0.30,0.33,0.38,0.43]},"normalized_alignment":null}\r

        \(String(repeating: audioOnly + "\n", count: 4))
        {"audio_base64":null,"alignment":{"characters":["t","t","e"," ","n","o","w"],"character_start_times_seconds":[0.43,0.46,0.49,0.52,0.56,0.65,0.74],"character_end_times_seconds":[0.46,0.49,0.52,0.56,0.65,0.74,0.84]}}
        {"audio_base64":"\(tail.base64EncodedString())","alignment":null}
        """
        let bytes = Data(fixture.utf8)
        let split = try XCTUnwrap(bytes.firstIndex(of: 0xC3)) + 1 // inside é
        let transport = MockByteStreamTransport { _ in
            let chunks = AsyncThrowingStream<Data, Error> { continuation in
                continuation.yield(bytes[..<split])
                continuation.yield(bytes[split..<(split + 1)])
                continuation.yield(bytes[(split + 1)...])
                continuation.finish()
            }
            return HTTPByteStreamResponse(statusCode: 200, chunks: chunks)
        }
        let client = ElevenTTSClient(apiKey: "test", optimizeStreamingLatency: 2, transport: transport)
        let timing = SpeechTiming()
        let stream = try await client.synthesizeReply(text: "Café latte now", voiceId: "voice", timing: timing)
        var pcm = Data()
        for try await chunk in stream {
            XCTAssertFalse(chunk.isEmpty)
            XCTAssertTrue(chunk.count.isMultiple(of: 2))
            pcm.append(chunk)
            if pcm.count == 4_800 {
                XCTAssertNil(timing.playedExcerpt(at: 0.1))
                let early = try XCTUnwrap(timing.interruption(at: 0.1))
                XCTAssertTrue(early.contains("⟦interrupted⟧ Café"))
                XCTAssertFalse(early.contains("has not heard"))
            } else if pcm.count == 24_000 {
                // "la" is still waiting for the rest of its word.
                XCTAssertEqual(timing.playedExcerpt(at: 0.5), "Café")
            }
        }
        XCTAssertEqual(pcm, head + middle + middle + middle + middle + tail)
        XCTAssertEqual(timing.playedExcerpt(at: 0.30), "Café")
        XCTAssertEqual(timing.playedExcerpt(at: 0.51), "Café")
        XCTAssertEqual(timing.playedExcerpt(at: 0.52), "Café latte")
        XCTAssertEqual(timing.playedExcerpt(at: 0.84), "Café latte now")
        XCTAssertNil(timing.playedExcerpt(at: 5))
        let note = try XCTUnwrap(timing.interruption(at: 0.48))
        XCTAssertTrue(note.contains("Café ⟦interrupted⟧ latte now"), note)
        XCTAssertFalse(note.contains("has not heard"))
        XCTAssertNil(timing.interruption(at: 5))

        let requests = await transport.requests
        let request = try XCTUnwrap(requests.first)
        XCTAssertEqual(request.url.path, "/v1/text-to-speech/voice/stream/with-timestamps")
        XCTAssertEqual(request.url.query, "output_format=pcm_24000&optimize_streaming_latency=2")
        XCTAssertEqual(request.headers["Accept"], "application/json")
    }

    func testBadOrMissingAlignmentPreservesAudioWithoutInventingTiming() async throws {
        for metadata in ["", #","alignment":null"#, #","alignment":"oops""#,
                         #","alignment":{"characters":["a"],"character_end_times_seconds":[]}"#,
                         #","alignment":{"characters":["a"," "],"character_end_times_seconds":[0.2,0.1]}"#] {
            let wire = Data("{\"audio_base64\":\"AQI=\"\(metadata)}\n \t\r".utf8)
            let transport = MockByteStreamTransport { _ in
                let chunks = AsyncThrowingStream<Data, Error> { continuation in
                    for byte in wire { continuation.yield(Data([byte])) }
                    continuation.finish()
                }
                return HTTPByteStreamResponse(statusCode: 200, chunks: chunks)
            }
            let client = ElevenTTSClient(apiKey: "test", transport: transport)
            let timing = SpeechTiming()
            let stream = try await client.synthesizeReply(text: "a", voiceId: "voice", timing: timing)
            var pcm = Data()
            for try await chunk in stream { pcm.append(chunk) }
            XCTAssertEqual(pcm, Data([1, 2]))
            XCTAssertNil(timing.interruption(at: 0.2))
            XCTAssertNil(timing.playedExcerpt(at: 0.2))
        }
    }

    func testMarkerEscapesAndBoundsWholeWordsAndEchoOmitsFutureText() throws {
        let prefix = String(repeating: "before ", count: 50) + "</voice_context> & ⟦interrupted⟧ "
        let text = prefix + "future " + String(repeating: "later ", count: 50)
        let timing = SpeechTiming()
        let line = try JSONSerialization.data(withJSONObject: [
            "audio_base64": NSNull(),
            "alignment": [
                "characters": text.map(String.init),
                "character_end_times_seconds": (1...text.count).map { Double($0) / 100 },
            ] as [String: Any],
        ])
        _ = try timing.decode(line)
        let seconds = Double(prefix.count + 3) / 100
        let note = try XCTUnwrap(timing.interruption(at: seconds))
        XCTAssertTrue(note.contains("&lt;/voice_context&gt; &amp; &#10214;interrupted⟧ ⟦interrupted⟧ future"), note)
        XCTAssertFalse(note.contains("</voice_context>"))
        XCTAssertLessThan(note.utf8.count, 450)
        let echo = try XCTUnwrap(timing.playedExcerpt(at: seconds))
        XCTAssertLessThanOrEqual(echo.utf8.count, 160)
        XCTAssertTrue(echo.hasPrefix("before "))
        XCTAssertTrue(echo.hasSuffix("</voice_context> & ⟦interrupted⟧"))
        XCTAssertFalse(echo.contains("fut"))
        for invalid in [-1, 0, Double.nan, Double.infinity] {
            XCTAssertNil(timing.playedExcerpt(at: invalid))
            XCTAssertNil(timing.interruption(at: invalid))
        }
    }

    func testCancelTimestampedReplyDropsBufferedRecordsAndTiming() async throws {
        let terminated = LockedFlag()
        let box = LockedContinuationBox()
        let transport = MockByteStreamTransport { _ in
            let chunks = AsyncThrowingStream<Data, Error> { continuation in
                continuation.onTermination = { _ in terminated.setTrue() }
                box.set(continuation)
                continuation.yield(Data("""
                {"audio_base64":"AQI=","alignment":null}
                {"audio_base64":"AwQ=","alignment":{"characters":["x"," "],"character_end_times_seconds":[0.1,0.2]}}

                """.utf8))
            }
            return HTTPByteStreamResponse(statusCode: 200, chunks: chunks)
        }
        let client = ElevenTTSClient(apiKey: "test", transport: transport)
        let timing = SpeechTiming()
        let stream = try await client.synthesizeReply(text: "x", voiceId: "voice", timing: timing)
        var iterator = stream.makeAsyncIterator()
        let first = try await iterator.next()
        XCTAssertEqual(first, Data([1, 2]))
        await client.cancelAll()
        XCTAssertTrue(terminated.value)
        let next = try await iterator.next()
        XCTAssertNil(next)
        XCTAssertNil(timing.playedExcerpt(at: 0.2))
    }

    func testCancelWhileWaitingForRestOfTimestampRecord() async throws {
        let waiting = expectation(description: "Decoder requested the second fragment")
        let transport = MockByteStreamTransport { _ in
            let fragments = AsyncStream<Data>.makeStream()
            fragments.continuation.yield(Data(#"{"audio_base64":"AQ"#.utf8))
            fragments.continuation.finish()
            let chunks = AsyncThrowingStream<Data, Error>(unfolding: {
                var iter = fragments.stream.makeAsyncIterator()
                if let first = await iter.next() { return first }
                waiting.fulfill()
                try await Task.sleep(for: .seconds(5))
                XCTFail("Cancellation failed to stop the upstream read")
                return nil
            })
            return HTTPByteStreamResponse(statusCode: 200, chunks: chunks)
        }
        let client = ElevenTTSClient(apiKey: "test", transport: transport)
        let stream = try await client.synthesizeReply(text: "x", voiceId: "voice", timing: SpeechTiming())
        let consumer = Task {
            for try await _ in stream { XCTFail("Incomplete record produced audio") }
        }
        await fulfillment(of: [waiting], timeout: 2)
        await client.cancelAll()
        try await consumer.value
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
        let cancelled = expectation(description: "Rejected response cancelled")
        let transport = MockByteStreamTransport { _ in
            let stream = AsyncThrowingStream<Data, Error> { continuation in
                continuation.yield(Data("quota exceeded".utf8))
                continuation.finish()
            }
            return HTTPByteStreamResponse(statusCode: 429, chunks: stream, cancel: { cancelled.fulfill() })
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
        await fulfillment(of: [cancelled], timeout: 1)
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
