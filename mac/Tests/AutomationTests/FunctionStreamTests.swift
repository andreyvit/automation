import XCTest
@testable import Automation

private typealias Message = URLSessionWebSocketTask.Message

// The test drives each event and write completion separately on the stream's serial queue.
private final class Socket: FunctionSocket, @unchecked Sendable {
    var response: URLResponse?
    var closeCode = URLSessionWebSocketTask.CloseCode.invalid
    var cancelled = false
    var frames: [Data] = []
    var commands: [String] = []
    var reader: (@Sendable (Result<Message, Error>) -> Void)?
    var writer: (@Sendable (Error?) -> Void)?

    func resume() {}
    func cancel() { cancelled = true }

    func send(_ message: Message, completionHandler: @escaping @Sendable (Error?) -> Void) {
        XCTAssertNil(writer, "Overlapping writes")
        writer = completionHandler
        switch message {
        case .data(let frame): frames.append(frame)
        case .string(let command): commands.append(command)
        @unknown default: XCTFail()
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

    func created() { emit(.success(.string(#"{"type":"session.created"}"#))) }
    func drop() { emit(.failure(URLError(.networkConnectionLost))) }
    func done() { emit(.success(.data(Data(#"{"type":"transcript.text.done","text":"Hello!"}"#.utf8)))) }
}

final class FunctionStreamTests: XCTestCase {
    private let queue = DispatchQueue(label: "FunctionStreamTests")
    private let commit = #"{"type":"input_audio_buffer.commit"}"#
    private var requests: [URLRequest] = []
    private var results: [Result<String, Error>] = []

    private func stream(_ sockets: [Socket], terms: [String] = [], timeout: TimeInterval = 30,
                        completed: XCTestExpectation? = nil) -> FunctionStream {
        FunctionStream(apiKey: "test-token", model: "function/transcribe-1.2", terms: terms,
                       timeout: timeout, queue: queue, makeSocket: { [self] request in
            requests.append(request)
            guard requests.count <= sockets.count else {
                XCTFail("Unexpected connection")
                return Socket()
            }
            return sockets[requests.count - 1]
        }, completion: { [self] result in
            results.append(result)
            completed?.fulfill()
        })
    }

    func testAutoLanguageLeavesBothRequestsUnpinned() {
        for model in ["function/transcribe-1.2", "function/dictate-1.2"] {
            let stream = FunctionStream(apiKey: "test", model: model, terms: [], timeout: 30,
                                        autoLanguage: true, queue: queue, makeSocket: { [self] request in
                requests.append(request)
                return Socket()
            }, completion: { _ in })
            stream.start()
            queue.sync { XCTAssertEqual(requests.last?.url?.query, "model=\(model)&sample_rate=16000") }
            stream.cancel()
        }
    }

    func testTentativeAudioStaysLocalUntilStart() {
        let socket = Socket()
        let tap = stream([])
        let audio = Data(repeating: 1, count: 3200)
        tap.append(audio)
        tap.cancel()
        queue.sync { XCTAssertTrue(requests.isEmpty) }
        let hold = stream([socket])
        hold.append(audio)
        queue.sync { XCTAssertTrue(requests.isEmpty) }
        hold.start()
        queue.sync { socket.created() }
        queue.sync { XCTAssertEqual(socket.frames, [audio]) }
        hold.cancel()
        queue.sync {
            XCTAssertTrue(socket.cancelled)
            XCTAssertTrue(socket.commands.isEmpty)
        }
    }

    func testFastStopWaitsForSettingsThenSendsTailAndCommitInOrder() throws {
        let socket = Socket()
        let stream = stream([socket], terms: ["A & B", "Тбилиси"])
        stream.start()
        stream.start()
        stream.append(Data([1, 2]))
        stream.finish()
        stream.finish()
        stream.append(Data([3, 4]))
        try queue.sync {
            let request = try XCTUnwrap(requests.first)
            XCTAssertEqual(request.url?.absoluteString,
                           "wss://functionvoice.ai/api/v1/audio/transcriptions?model=function/transcribe-1.2&language=en&sample_rate=16000")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-token")
            XCTAssertTrue(socket.frames.isEmpty)
            XCTAssertTrue(socket.commands.isEmpty)
            socket.created()
        }
        try queue.sync {
            let command = try XCTUnwrap(socket.commands.first)
            let json = try JSONSerialization.jsonObject(with: Data(command.utf8)) as? [String: Any]
            XCTAssertEqual(json?["type"] as? String, "session.update")
            XCTAssertEqual((json?["session"] as? [String: [String]])?["keyterms"], ["A & B", "Тбилиси"])
            socket.emit(.success(.string(#"{"type":"session.updated"}"#)))
        }
        queue.sync {
            XCTAssertTrue(socket.frames.isEmpty)
            socket.sent()
        }
        queue.sync {
            XCTAssertEqual(socket.frames, [Data([1, 2])])
            XCTAssertEqual(socket.commands.count, 1)
            socket.sent()
        }
        queue.sync {
            XCTAssertEqual(socket.commands.last, commit)
            socket.emit(.success(.string(#"{"type":"input_audio_buffer.committed"}"#)))
        }
        queue.sync {
            XCTAssertTrue(results.isEmpty)
            socket.done()
            socket.sent(URLError(.networkConnectionLost))
        }
        stream.cancel()
        queue.sync {
            XCTAssertTrue(socket.cancelled)
            XCTAssertEqual(results.count, 1)
            XCTAssertEqual(try? results.first?.get(), "Hello!")
        }
    }

    func testLiveFramesAndReplayAfterReadFailureWithWriteInFlight() {
        let first = Socket(), second = Socket()
        let stream = stream([first, second])
        let frame = Data(repeating: 1, count: 3_200)
        let tail = Data([7, 8])
        stream.append(frame.prefix(100))
        stream.start()
        queue.sync { first.created() }
        queue.sync { XCTAssertTrue(first.frames.isEmpty) }
        stream.append(frame.dropFirst(100))
        queue.sync {
            XCTAssertEqual(first.frames, [frame])
            first.sent()
        }
        stream.append(frame + tail)
        queue.sync {
            XCTAssertEqual(first.frames, [frame, frame])
            first.drop()
        }
        stream.finish()
        queue.sync {
            XCTAssertTrue(first.cancelled)
            first.sent(URLError(.networkConnectionLost))
            second.created()
        }
        for _ in 0..<3 { queue.sync { second.sent() } }
        queue.sync {
            XCTAssertEqual(second.frames, [frame, frame, tail])
            XCTAssertTrue(first.commands.isEmpty)
            XCTAssertEqual(second.commands, [commit])
            second.sent()
            second.done()
        }
        queue.sync {
            XCTAssertEqual(requests.count, 2)
            XCTAssertEqual(results.count, 1)
            XCTAssertEqual(try? results.first?.get(), "Hello!")
        }
    }

    func testOnlyOneRetryOnFailedAudioWrite() {
        let first = Socket(), second = Socket()
        let stream = stream([first, second])
        stream.start()
        stream.append(Data([1, 2]))
        stream.finish()
        queue.sync { first.created() }
        queue.sync { first.sent(URLError(.networkConnectionLost)) }
        queue.sync {
            first.drop()
            second.created()
        }
        queue.sync {
            XCTAssertEqual(second.frames, [Data([1, 2])])
            second.drop()
            second.sent()
        }
        queue.sync {
            XCTAssertEqual(requests.count, 2)
            XCTAssertTrue(second.commands.isEmpty)
            XCTAssertEqual(results.count, 1)
            guard case .failure = results.first else { return XCTFail() }
        }
    }

    func testCommitFailureNeverReplaysEvenWithoutAcknowledgement() {
        let socket = Socket()
        let stream = stream([socket])
        stream.start()
        stream.append(Data([1, 2]))
        stream.finish()
        queue.sync { socket.created() }
        queue.sync { socket.sent() }
        queue.sync {
            XCTAssertEqual(socket.commands, [commit])
            socket.sent(URLError(.networkConnectionLost))
            socket.drop()
        }
        queue.sync {
            XCTAssertEqual(requests.count, 1)
            XCTAssertEqual(results.count, 1)
            guard case .failure = results.first else { return XCTFail() }
        }
    }

    func testHTTPRefusalOverridesTransportError() {
        let socket = Socket()
        socket.response = HTTPURLResponse(url: URL(string: "https://example.com")!, statusCode: 401,
                                          httpVersion: nil, headerFields: nil)
        let stream = stream([socket])
        stream.start()
        queue.sync { socket.drop() }
        queue.sync {
            XCTAssertEqual(requests.count, 1)
            guard case .failure(let error) = results.first else { return XCTFail() }
            XCTAssertEqual(error.localizedDescription, "Function returned HTTP 401.")
        }
    }

    func testEmptyRecordingClosesWithoutCommit() {
        let socket = Socket()
        let stream = stream([socket])
        stream.start()
        stream.finish()
        queue.sync {
            XCTAssertTrue(socket.cancelled)
            XCTAssertTrue(socket.commands.isEmpty)
            XCTAssertEqual(try? results.first?.get(), "")
        }
    }

    func testStalledTranscriptTimesOutAndIgnoresLateSuccess() {
        let socket = Socket()
        let completed = expectation(description: "timeout")
        let stream = stream([socket], timeout: 0.1, completed: completed)
        stream.start()
        stream.append(Data([1, 2]))
        stream.finish()
        queue.sync { socket.created() }
        queue.sync { socket.sent() }
        queue.sync {
            XCTAssertEqual(socket.commands, [commit])
            socket.sent()
        }
        wait(for: [completed], timeout: 2)
        queue.sync { socket.done() }
        queue.sync {
            XCTAssertEqual(requests.count, 1)
            XCTAssertEqual(results.count, 1)
            guard case .failure(let error) = results.first else { return XCTFail() }
            XCTAssertEqual(error.localizedDescription, "Function timed out.")
        }
    }

    func testServiceErrorIsSanitizedAndDoesNotRetry() {
        let socket = Socket()
        let stream = stream([socket])
        stream.start()
        queue.sync {
            socket.emit(.success(.string(#"{"type":"error","error":{"message":"private text"}}"#)))
        }
        queue.sync {
            guard case .failure(let error) = results.first else { return XCTFail() }
            XCTAssertEqual(error.localizedDescription, "Function rejected the recording.")
            XCTAssertEqual(requests.count, 1)
        }
    }

    func testCancelIgnoresLateEventsAndFinishesOnce() {
        let socket = Socket()
        let stream = stream([socket])
        stream.start()
        stream.cancel()
        stream.finish()
        stream.cancel()
        queue.sync { socket.drop() }
        queue.sync {
            XCTAssertTrue(socket.cancelled)
            XCTAssertEqual(results.count, 1)
            guard case .failure(let error) = results.first else { return XCTFail() }
            XCTAssertTrue(error is CancellationError)
        }
    }

    func testFinishBoundsStalledHandshakeAfterCallerReleasesStream() {
        let socket = Socket()
        let completed = expectation(description: "timeout")
        var stream: FunctionStream? = stream([socket], timeout: 0.05, completed: completed)
        stream?.start()
        stream?.append(Data([1, 2]))
        stream?.finish()
        stream = nil
        wait(for: [completed], timeout: 2)
        queue.sync {
            XCTAssertTrue(socket.cancelled)
            guard case .failure(let error) = results.first else { return XCTFail() }
            XCTAssertEqual(error.localizedDescription, "Function timed out.")
        }
    }
}
