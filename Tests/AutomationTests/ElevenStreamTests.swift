import XCTest
@testable import Automation

private typealias Message = URLSessionWebSocketTask.Message

private final class ElevenSocket: FunctionSocket, @unchecked Sendable {
    var response: URLResponse?
    var closeCode = URLSessionWebSocketTask.CloseCode.invalid
    var resumed = false
    var cancelled = false
    var messages: [[String: Any]] = []
    var audio = Data()
    var commits: [Int] = []
    private var reader: (@Sendable (Result<Message, Error>) -> Void)?
    private var writer: (@Sendable (Error?) -> Void)?

    func resume() { resumed = true }
    func cancel() { cancelled = true }

    func send(_ message: Message, completionHandler: @escaping @Sendable (Error?) -> Void) {
        XCTAssertNil(writer, "Overlapping writes")
        writer = completionHandler
        guard case .string(let text) = message,
              let json = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else {
            return XCTFail("Expected a JSON text frame")
        }
        messages.append(json)
        if json["message_type"] as? String == "input_audio_chunk" {
            XCTAssertEqual(json["sample_rate"] as? Int, 16_000)
            guard let encoded = json["audio_base_64"] as? String,
                  let frame = Data(base64Encoded: encoded), let commit = json["commit"] as? Bool else {
                return XCTFail("Invalid audio frame")
            }
            audio.append(frame)
            if commit { commits.append(audio.count) }
        }
    }

    func receive(completionHandler: @escaping @Sendable (Result<Message, Error>) -> Void) {
        XCTAssertNil(reader, "Overlapping reads")
        reader = completionHandler
    }

    func sent(_ error: Error? = nil) {
        let callback = writer
        writer = nil
        XCTAssertNotNil(callback)
        callback?(error)
    }

    func emit(_ result: Result<Message, Error>) {
        let callback = reader
        reader = nil
        XCTAssertNotNil(callback)
        callback?(result)
    }

    func event(_ json: String) { emit(.success(.string(json))) }
    func started() { event(#"{"message_type":"session_started"}"#) }
    func committed(_ text: String) {
        emit(.success(.data(Data(#"{"message_type":"committed_transcript","text":"\#(text)"}"#.utf8))))
    }
    func drop() { emit(.failure(URLError(.networkConnectionLost))) }
}

final class ElevenStreamTests: XCTestCase {
    private let queue = DispatchQueue(label: "ElevenStreamTests")
    private var requests: [URLRequest] = []
    private var results: [Result<String, Error>] = []
    private let frame = Data(repeating: 3, count: 3_200)

    private func stream(_ sockets: [ElevenSocket], terms: [String] = [], timeout: TimeInterval = 30,
                        onCaption: ((String) -> Void)? = nil, completed: XCTestExpectation? = nil) -> ElevenStream {
        ElevenStream(apiKey: "test-token", terms: terms, timeout: timeout, queue: queue, onCaption: onCaption,
                     makeSocket: { [self] request in
            requests.append(request)
            guard requests.count <= sockets.count else {
                XCTFail("Unexpected connection")
                return ElevenSocket()
            }
            return sockets[requests.count - 1]
        }, completion: { [self] result in
            results.append(result)
            completed?.fulfill()
        })
    }

    func testDiscardBeforeStartNeverConnects() {
        let stream = stream([], terms: ["secret"])
        stream.append(frame)
        queue.sync { XCTAssertTrue(requests.isEmpty) }
        stream.cancel()
        stream.start()
        stream.finish()
        queue.sync {
            XCTAssertTrue(requests.isEmpty)
            XCTAssertEqual(results.count, 1)
            guard case .failure(let error) = results.first else { return XCTFail() }
            XCTAssertTrue(error is CancellationError)
        }
    }

    func testFastStopWaitsForKeytermsAndSendsExactPCMOnce() throws {
        let socket = ElevenSocket()
        let terms = ["A & B", "Тбилиси"]
        let stream = stream([socket], terms: terms)
        stream.append(frame.prefix(37))
        stream.start()
        stream.start()
        stream.append(frame.dropFirst(37) + Data([7, 8]))
        stream.finish()
        stream.append(frame)
        stream.finish()
        try queue.sync {
            let request = try XCTUnwrap(requests.first)
            XCTAssertTrue(socket.resumed)
            XCTAssertEqual(request.url?.absoluteString,
                           "wss://api.elevenlabs.io/v1/speech-to-text/realtime?model_id=scribe_v3_live&audio_format=pcm_16000&language_code=en&no_verbatim=true&commit_strategy=manual")
            XCTAssertEqual(request.value(forHTTPHeaderField: "xi-api-key"), "test-token")
            XCTAssertTrue(socket.messages.isEmpty)
            socket.started()
        }
        queue.sync {
            XCTAssertEqual(socket.messages.first?["message_type"] as? String, "update_keyterms")
            XCTAssertEqual(socket.messages.first?["keyterms"] as? [String], terms)
            socket.event(#"{"message_type":"keyterms_updated","keyterm_count":2}"#)
        }
        queue.sync {
            XCTAssertTrue(socket.audio.isEmpty)
            socket.sent()
        }
        queue.sync {
            XCTAssertEqual(socket.audio, frame)
            XCTAssertTrue(socket.commits.isEmpty)
            socket.sent()
        }
        queue.sync {
            XCTAssertEqual(socket.audio, frame + Data([7, 8]))
            XCTAssertEqual(socket.commits, [3_202])
            socket.event(#"{"message_type":"partial_transcript","text":"draft"}"#)
        }
        queue.sync {
            XCTAssertTrue(results.isEmpty)
            socket.committed("Done.")
            socket.sent(URLError(.networkConnectionLost))
        }
        stream.cancel()
        queue.sync {
            XCTAssertEqual(requests.count, 1)
            XCTAssertTrue(socket.cancelled)
            XCTAssertEqual(results.count, 1)
            XCTAssertEqual(try? results.first?.get(), "Done.")
        }
    }

    func testRejectedKeytermsAreOptionalAndFitBothLimits() {
        let socket = ElevenSocket()
        let terms = (0..<101).map { String(format: "%010d", $0) }
        let stream = stream([socket], terms: [" ", String(repeating: "x", count: 1_001)] + terms)
        stream.append(Data([5, 6]))
        stream.finish()
        queue.sync { socket.started() }
        queue.sync {
            XCTAssertEqual(socket.messages.first?["keyterms"] as? [String], Array(terms.prefix(100)))
            socket.sent()
        }
        queue.sync {
            XCTAssertTrue(socket.audio.isEmpty)
            socket.event(#"{"message_type":"keyterms_update_rejected","detail":"private value"}"#)
        }
        queue.sync {
            XCTAssertEqual(socket.commits, [2])
            socket.sent()
            socket.committed("")
        }
        queue.sync { XCTAssertEqual(try? results.first?.get(), "") }
    }

    func testCaptionsReplaceDraftAndPreserveCommittedSegments() {
        let socket = ElevenSocket()
        var captions: [String] = []
        let stream = stream([socket], onCaption: { captions.append($0) })
        stream.start()
        queue.sync { socket.started() }
        stream.append(frame)
        queue.sync { socket.sent() }
        queue.sync { socket.event(#"{"message_type":"partial_transcript","text":"One"}"#) }
        queue.sync { socket.event(#"{"message_type":"partial_transcript","text":"Won"}"#) }
        queue.sync { socket.event(#"{"message_type":"partial_transcript","text":"Won"}"#) }
        queue.sync { socket.committed("Won.") }
        stream.append(frame)
        queue.sync { socket.sent() }
        queue.sync { socket.event(#"{"message_type":"partial_transcript","text":" Next"}"#) }
        queue.sync {
            XCTAssertEqual(captions, ["One", "One", "Won", "Won.", "Won. Next"])
            XCTAssertTrue(results.isEmpty)
        }
        stream.finish()
        queue.sync { socket.sent(); socket.committed("Done.") }
        queue.sync {
            let completed = try? results.first?.get()
            XCTAssertEqual(completed, "Won. Done.")
            XCTAssertEqual(completed?.utf8.map { $0 }, "Won. Done.".utf8.map { $0 })
        }
    }

    func testAutomaticCommitsAccumulateAndOnlyFinalCompletes() {
        let socket = ElevenSocket()
        let stream = stream([socket])
        stream.start()
        queue.sync { socket.started() }
        for text in [" First ", "", "second."] {
            stream.append(frame)
            queue.sync {
                socket.sent()
                socket.committed(text)
            }
            queue.sync { XCTAssertTrue(results.isEmpty) }
        }
        stream.append(frame)
        queue.sync { socket.sent() }
        stream.finish()
        queue.sync {
            XCTAssertEqual(socket.commits, [4 * frame.count])
            XCTAssertEqual(socket.messages.last?["audio_base_64"] as? String, "")
            socket.sent()
            socket.event(#"{"message_type":"committed_transcript_with_timestamps","text":"duplicate"}"#)
        }
        queue.sync {
            XCTAssertTrue(results.isEmpty)
            socket.committed("Third.")
        }
        queue.sync { XCTAssertEqual(try? results.first?.get(), "First second. Third.") }
    }

    func testStopDuringSecondSegmentCommitWaitsForLastReply() {
        let socket = ElevenSocket()
        let stream = stream([socket])
        let audio = Data(repeating: 1, count: 51 * 32_000) + Data([7, 8])
        stream.start()
        stream.append(audio)
        queue.sync { socket.started() }
        for _ in 0..<250 { queue.sync { socket.sent() } }
        queue.sync {
            XCTAssertEqual(socket.commits, [25 * 32_000])
            XCTAssertEqual(socket.audio.count, 25 * 32_000)
            socket.committed("Opening.")
        }
        for _ in 0..<250 { queue.sync { socket.sent() } }
        stream.finish()
        queue.sync {
            XCTAssertEqual(socket.audio.count, 50 * 32_000)
            XCTAssertTrue(results.isEmpty)
            socket.committed("Middle.")
        }
        for _ in 0..<11 { queue.sync { socket.sent() } }
        queue.sync {
            XCTAssertEqual(socket.commits, [25 * 32_000, 50 * 32_000, audio.count])
            XCTAssertEqual(socket.audio, audio)
            XCTAssertTrue(results.isEmpty)
            socket.committed("Tail.")
        }
        queue.sync { XCTAssertEqual(try? results.first?.get(), "Opening. Middle. Tail.") }
    }

    func testNearSegmentBoundaryKeepsShortTailInOneCommit() {
        let socket = ElevenSocket()
        let stream = stream([socket])
        let audio = Data(repeating: 2, count: 25 * 32_000 + 2)
        stream.start()
        stream.append(audio)
        queue.sync { socket.started() }
        for _ in 0..<249 { queue.sync { socket.sent() } }
        queue.sync { XCTAssertEqual(socket.messages.count, 249) }
        stream.finish()
        queue.sync { socket.sent() }
        queue.sync {
            XCTAssertEqual(socket.audio, audio)
            XCTAssertEqual(socket.commits, [audio.count])
            socket.sent()
            socket.committed("Done")
        }
        queue.sync { XCTAssertEqual(try? results.first?.get(), "Done") }
    }

    func testRetriesOnceBeforeCommitAndIgnoresOldSocket() {
        let first = ElevenSocket(), second = ElevenSocket()
        let stream = stream([first, second])
        stream.start()
        stream.append(frame)
        queue.sync { first.started() }
        queue.sync { first.drop() }
        stream.finish()
        queue.sync {
            XCTAssertTrue(first.cancelled)
            first.sent(URLError(.networkConnectionLost))
            second.started()
        }
        queue.sync {
            XCTAssertEqual(first.audio, frame)
            XCTAssertEqual(second.audio, frame)
            XCTAssertEqual(second.commits, [frame.count])
            second.sent()
            second.committed("Once")
        }
        queue.sync {
            XCTAssertEqual(results.count, 1)
            XCTAssertEqual(try? results.first?.get(), "Once")
        }
    }

    func testCommitFailureNeverReplaysOrReturnsPartial() {
        let socket = ElevenSocket()
        let stream = stream([socket])
        stream.append(frame)
        stream.finish()
        queue.sync { socket.started() }
        queue.sync {
            socket.event(#"{"message_type":"partial_transcript","text":"draft"}"#)
            socket.sent(URLError(.networkConnectionLost))
        }
        queue.sync { socket.committed("late") }
        queue.sync {
            XCTAssertEqual(requests.count, 1)
            XCTAssertEqual(results.count, 1)
            guard case .failure = results.first else { return XCTFail() }
        }
    }

    func testCancelDuringUploadIgnoresLateEvents() {
        let socket = ElevenSocket()
        let stream = stream([socket])
        stream.start()
        stream.append(frame + frame)
        queue.sync { socket.started() }
        stream.cancel()
        stream.finish()
        queue.sync {
            XCTAssertTrue(socket.cancelled)
            socket.sent()
            socket.committed("late")
        }
        queue.sync {
            XCTAssertEqual(socket.audio, frame)
            XCTAssertTrue(socket.commits.isEmpty)
            XCTAssertEqual(results.count, 1)
            guard case .failure(let error) = results.first else { return XCTFail() }
            XCTAssertTrue(error is CancellationError)
        }
    }

    func testServiceErrorIsSanitized() {
        let socket = ElevenSocket()
        let stream = stream([socket])
        stream.start()
        queue.sync { socket.event(#"{"message_type":"auth_error","error":"test-token private term"}"#) }
        queue.sync {
            XCTAssertTrue(socket.cancelled)
            guard case .failure(let error) = results.first else { return XCTFail() }
            XCTAssertEqual(error.localizedDescription, "ElevenLabs rejected the recording.")
        }
    }

    func testEmptyAndIncompleteAudioNeverConnect() {
        let empty = stream([])
        empty.finish()
        let odd = stream([])
        odd.append(Data([1]))
        odd.finish()
        queue.sync {
            XCTAssertTrue(requests.isEmpty)
            XCTAssertEqual(try? results.first?.get(), "")
            guard case .failure = results.last else { return XCTFail() }
        }
    }

    func testFinishBoundsHandshakeEvenAfterCallerReleasesStream() {
        let socket = ElevenSocket()
        let done = expectation(description: "timeout")
        var stream: ElevenStream? = self.stream([socket], timeout: 0.1, completed: done)
        stream?.start()
        stream?.append(frame)
        stream?.finish()
        stream = nil
        wait(for: [done], timeout: 2)
        queue.sync {
            XCTAssertTrue(socket.cancelled)
            guard case .failure(let error) = results.first else { return XCTFail() }
            XCTAssertEqual(error.localizedDescription, "ElevenLabs timed out.")
        }
    }

    func testStalledCommitDoesNotReturnEarlierSegmentsOrLateSuccess() {
        let socket = ElevenSocket()
        let done = expectation(description: "timeout")
        let stream = stream([socket], timeout: 0.1, completed: done)
        stream.start()
        stream.append(frame)
        queue.sync { socket.started() }
        queue.sync {
            socket.sent()
            socket.committed("Earlier")
        }
        stream.append(Data([1, 2]))
        stream.finish()
        queue.sync { socket.sent() }
        wait(for: [done], timeout: 2)
        queue.sync { socket.committed("late") }
        queue.sync {
            XCTAssertTrue(socket.cancelled)
            XCTAssertEqual(results.count, 1)
            guard case .failure(let error) = results.first else { return XCTFail() }
            XCTAssertEqual(error.localizedDescription, "ElevenLabs timed out.")
        }
    }
}
