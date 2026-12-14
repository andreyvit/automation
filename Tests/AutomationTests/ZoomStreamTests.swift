import XCTest
@testable import Automation

private typealias ZoomMessage = URLSessionWebSocketTask.Message

private final class ZoomSocket: FunctionSocket, @unchecked Sendable {
    var response: URLResponse?
    var closeCode = URLSessionWebSocketTask.CloseCode.invalid
    var resumed = false
    var cancelled = false
    var payloads = [[String: Any]]()
    var frames = [Data]()
    private var reader: (@Sendable (Result<ZoomMessage, Error>) -> Void)?
    private var writer: (@Sendable (Error?) -> Void)?

    func resume() { resumed = true }
    func cancel() { cancelled = true }

    func send(_ message: ZoomMessage, completionHandler: @escaping @Sendable (Error?) -> Void) {
        XCTAssertNil(writer, "Overlapping writes")
        writer = completionHandler
        switch message {
        case .data(let pcm): frames.append(pcm)
        case .string(let text):
            guard let payload = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else {
                return XCTFail("Invalid control frame")
            }
            payloads.append(payload)
        @unknown default: XCTFail("Unknown message")
        }
    }

    func receive(completionHandler: @escaping @Sendable (Result<ZoomMessage, Error>) -> Void) {
        XCTAssertNil(reader, "Overlapping reads")
        reader = completionHandler
    }

    func sent(_ error: Error? = nil) {
        let callback = writer
        writer = nil
        XCTAssertNotNil(callback)
        callback?(error)
    }

    func emit(_ result: Result<ZoomMessage, Error>) {
        let callback = reader
        reader = nil
        XCTAssertNotNil(callback)
        callback?(result)
    }

    func event(_ json: String) { emit(.success(.string(json))) }
    func ready() { event(#"{"type":"session.updated"}"#) }
    func closed() { event(#"{"type":"session.closed"}"#) }
    func drop() { emit(.failure(URLError(.networkConnectionLost))) }
}

final class ZoomStreamTests: XCTestCase {
    private let queue = DispatchQueue(label: "ZoomStreamTests")
    private let frame = Data(repeating: 3, count: 3_200)
    private var requests = [URLRequest]()
    private var results = [Result<String, Error>]()

    private func make(_ sockets: [ZoomSocket], terms: [String] = [], timeout: TimeInterval = 30,
                      onCaption: ((String) -> Void)? = nil, completed: XCTestExpectation? = nil) -> ZoomStream {
        ZoomStream(apiKey: "test-token", terms: terms, timing: VoiceTiming(), timeout: timeout,
                   queue: queue, onCaption: onCaption, makeSocket: { [self] request in
            requests.append(request)
            guard sockets.count >= requests.count else {
                XCTFail("Unexpected connection")
                return ZoomSocket()
            }
            return sockets[requests.count - 1]
        }, completion: { [self] result in
            results.append(result)
            completed?.fulfill()
        })
    }

    func testLiveCaptionsReplaceEachItemAndNeverEnterTheFinalResult() throws {
        let socket = ZoomSocket()
        var previews = [String]()
        let stream = make([socket], onCaption: { previews.append($0) })
        stream.start()
        stream.append(frame)
        queue.sync {
            let config = socket.payloads.first?["config"] as? [String: Any]
            XCTAssertEqual(config?["interim_results"] as? Bool, true)
            socket.sent()
            socket.ready()
        }
        queue.sync {
            socket.sent()
            socket.event(#"{"type":"transcription.delta","item_id":"a","delta":"Four"}"#)
        }
        queue.sync { socket.event(#"{"type":"transcription.delta","item_id":"a","delta":"Five pears"}"#) }
        queue.sync { socket.event(#"{"type":"transcription.delta","item_id":"b","delta":"Tomorrow"}"#) }
        queue.sync { socket.event(#"{"type":"transcription.completed","item_id":"a","transcript":"Five pears."}"#) }
        queue.sync { socket.event(#"{"type":"transcription.delta","item_id":"a","delta":"stale"}"#) }
        queue.sync {
            XCTAssertEqual(previews, ["Four", "Five pears", "Five pears Tomorrow", "Five pears. Tomorrow"])
            XCTAssertTrue(results.isEmpty)
        }
        stream.finish()
        queue.sync { socket.event(#"{"type":"transcription.completed","item_id":"b","transcript":"Today."}"#) }
        queue.sync { socket.closed() }
        try queue.sync {
            XCTAssertEqual(try XCTUnwrap(results.first).get(), "Five pears. Today.")
        }
    }

    func testLongCaptionsRetainOpeningAcrossFinalizedItems() {
        let socket = ZoomSocket()
        var last = ""
        let stream = make([socket], onCaption: { last = $0 })
        stream.start()
        stream.append(frame)
        queue.sync { socket.sent(); socket.ready() }
        queue.sync { socket.sent() }
        let items = ["First.", "Second.", String(repeating: "Long sentence. ", count: 70) + "End."]
        for (index, text) in items.enumerated() {
            queue.sync {
                socket.event(#"{"type":"transcription.completed","item_id":"\#(index)","transcript":"\#(text)"}"#)
            }
        }
        queue.sync { XCTAssertEqual(last, items.joined(separator: " ")) }
        stream.cancel()
    }

    func testTranscriptGrowsUpWithoutMovingMeter() {
        let screen = CGRect(x: -1800, y: 40, width: 1800, height: 1000)
        let center = CaptionPlacement.meter(screen: screen)
        XCTAssertEqual(center, CGRect(x: -1001, y: 48, width: 202, height: 36))
        for h: CGFloat in [22, 44, 800, 10000] {
            let frame = CaptionPlacement.transcript(screen: screen, textHeight: h)
            XCTAssertEqual(frame.maxX, screen.maxX - 16)
            XCTAssertEqual(frame.minY, center.minY)
            XCTAssertEqual(frame.height, min(976, h + 14))
        }
    }

    func testTranscriptDefaultAndLegacyPreference() throws {
        let id = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: id))
        defer { defaults.removePersistentDomain(forName: id) }
        XCTAssertEqual(TranscriptMode.allCases, [.split, .hidden])
        XCTAssertEqual(TranscriptMode.selected(defaults), .split)
        defaults.set(false, forKey: "ZoomCaptions")
        XCTAssertEqual(TranscriptMode.selected(defaults), .hidden)
        defaults.set("Show Transcript", forKey: "TranscriptMode")
        XCTAssertEqual(TranscriptMode.selected(defaults), .split)
        for mode in TranscriptMode.allCases {
            defaults.set(mode.rawValue, forKey: "TranscriptMode")
            XCTAssertEqual(TranscriptMode.selected(defaults), mode)
        }
    }

    func testCancellationNeverOpensBufferedAudio() {
        let stream = make([])
        stream.append(frame)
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

    func testEarlyStopWaitsForConfigurationAndDrainsBinaryFrames() throws {
        let socket = ZoomSocket()
        let stream = make([socket], terms: ["  UIs ", "", "Тбилиси"])
        stream.append(frame.prefix(9))
        stream.start()
        stream.start()
        stream.append(frame.dropFirst(9) + Data([5, 6]))
        stream.finish()
        stream.finish()
        stream.append(frame)
        try queue.sync {
            let request = try XCTUnwrap(requests.first)
            XCTAssertEqual(request.url?.absoluteString, "wss://api.zoom.us/v2/aiservices/scribe/live")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-token")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Sec-WebSocket-Protocol"), "live-asr")
            XCTAssertTrue(socket.resumed)
            let update = try XCTUnwrap(socket.payloads.first)
            XCTAssertEqual(update["type"] as? String, "session.update")
            XCTAssertEqual(update["audio"] as? [String: String], ["format": "pcm16"])
            let config = try XCTUnwrap(update["config"] as? [String: Any])
            XCTAssertEqual(config["model"] as? String, "zoom-scribe-en-pro")
            XCTAssertEqual(config["language"] as? String, "en-US")
            XCTAssertNil(config["interim_results"])
            XCTAssertEqual(config["vocabulary"] as? [String: [String]], ["phrases": ["UIs", "Тбилиси"]])
            XCTAssertNil(update["outputs"])
            socket.event(#"{"type":"session.created"}"#)
        }
        queue.sync { socket.ready() }
        queue.sync {
            XCTAssertTrue(socket.frames.isEmpty)
            socket.sent()
        }
        queue.sync {
            XCTAssertEqual(socket.frames, [frame])
            socket.sent()
        }
        queue.sync {
            XCTAssertEqual(socket.frames, [frame, Data([5, 6])])
            XCTAssertEqual(socket.payloads.count, 1)
            socket.sent()
        }
        queue.sync {
            XCTAssertEqual(socket.payloads.count, 2)
            XCTAssertEqual(socket.payloads.last?["type"] as? String, "session.close")
            socket.event(#"{"type":"transcription.delta","delta":"ignore"}"#)
        }
        queue.sync {
            socket.event(#"{"type":"transcription.completed","transcript":"Well, hi."}"#)
        }
        queue.sync {
            socket.event(#"{"type":"transcription.completed","transcript":"Um, bye."}"#)
        }
        queue.sync {
            XCTAssertTrue(results.isEmpty)
            socket.closed()
            socket.sent(URLError(.networkConnectionLost))
        }
        stream.cancel()
        try queue.sync {
            XCTAssertEqual(requests.count, 1)
            XCTAssertTrue(socket.cancelled)
            XCTAssertEqual(results.count, 1)
            let result = try XCTUnwrap(results.first).get()
            XCTAssertEqual(result, "Well, hi. Um, bye.")
        }
    }

    func testAccumulatesEarlyItems() throws {
        let socket = ZoomSocket()
        let stream = make([socket])
        stream.start()
        stream.append(frame)
        try queue.sync {
            let update = try XCTUnwrap(socket.payloads.first)
            XCTAssertNil(update["outputs"])
            let config = try XCTUnwrap(update["config"] as? [String: Any])
            XCTAssertEqual(config["model"] as? String, "zoom-scribe-en-pro")
            XCTAssertNil(config["vocabulary"])
            socket.sent()
            socket.ready()
        }
        queue.sync {
            XCTAssertEqual(socket.frames, [frame])
            socket.sent()
            socket.event(#"{"type":"transcription.completed","transcript":"Hi!"}"#)
        }
        stream.finish()
        queue.sync {
            XCTAssertTrue(results.isEmpty)
            XCTAssertEqual(socket.frames.count, 1)
            socket.sent()
            socket.emit(.success(.data(Data(#"{"type":"transcription.completed","transcript":" Hello! "}"#.utf8))))
        }
        queue.sync { socket.closed() }
        try queue.sync {
            let transcript = try XCTUnwrap(results.first).get()
            XCTAssertEqual(transcript, "Hi! Hello!")
        }
    }

    func testRetryReplaysBeforeFirstResultOnly() {
        let first = ZoomSocket(), second = ZoomSocket()
        let stream = make([first, second])
        stream.start()
        stream.append(frame)
        queue.sync { first.sent(); first.ready() }
        queue.sync { XCTAssertEqual(first.frames, [frame]); first.drop() }
        queue.sync {
            XCTAssertTrue(first.cancelled)
            first.sent()
            second.sent()
            second.ready()
        }
        queue.sync {
            XCTAssertEqual(second.frames, [frame])
            second.event(#"{"type":"transcription.completed","transcript":"Hi."}"#)
        }
        queue.sync { second.drop() }
        queue.sync {
            XCTAssertEqual(requests.count, 2)
            guard case .failure = results.first else { return XCTFail() }
        }
    }

    func testNoReplayAfterCloseSent() {
        let socket = ZoomSocket()
        let stream = make([socket])
        stream.append(frame)
        stream.finish()
        queue.sync { socket.sent(); socket.ready() }
        queue.sync { socket.sent() }
        queue.sync {
            XCTAssertEqual(socket.payloads.last?["type"] as? String, "session.close")
            socket.drop()
        }
        queue.sync {
            XCTAssertEqual(requests.count, 1)
            guard case .failure = results.first else { return XCTFail() }
        }
    }

    func testServerFailureHidesDetails() {
        let socket = ZoomSocket()
        let stream = make([socket])
        stream.start()
        queue.sync { socket.event(#"{"type":"error","error":{"message":"sensitive message"}}"#) }
        queue.sync {
            guard case .failure(let error) = results.first else { return XCTFail() }
            XCTAssertFalse(error.localizedDescription.contains("sensitive"))
            XCTAssertTrue(socket.cancelled)
        }
    }

    func testTimeoutReleasesPendingSocket() {
        let socket = ZoomSocket()
        let done = expectation(description: "Timeout")
        let stream = make([socket], timeout: 0.1, completed: done)
        stream.append(frame)
        stream.finish()
        wait(for: [done], timeout: 2)
        queue.sync {
            XCTAssertTrue(socket.cancelled)
            guard case .failure = results.first else { return XCTFail() }
        }
    }
}
