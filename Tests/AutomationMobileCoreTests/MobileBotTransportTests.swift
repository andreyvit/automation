import ImageIO
import XCTest
@testable import AutomationMobileCore

private final class BotProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    static let lock = NSLock()
    static let historyTexts = [
        "<mobile_voice>quoted</mobile_voice>",
        "<voice_mode>quoted</voice_mode>\n\nKeep",
        "<voice_context>quoted</voice_context>\nKeep",
        "$mobile-voice-message 2026-02-30T10:00+04:00\n\nKeep",
        "$mobile-voice-message 2026-12-25T10:00+04:00\n\nLiteral example",
        "Explain <screen_only>quoted</screen_only>",
    ]
    static let testJPEG: Data = {
        let canvas = CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 0,
                               space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, canvas.makeImage()!, nil)
        precondition(CGImageDestinationFinalize(destination))
        return data as Data
    }()
    static var connections = 0
    static var pending: [BotProtocol] = []
    override func stopLoading() {}
    func finishSharedReply() {
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"type":"completed","text":"Together"}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func startLoading() {
        let url = request.url!
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture")
        let body: String
        switch (request.httpMethod, url.path) {
        case ("GET", "/v1/mobile/bots/legacy/messages/live"):
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
            return
        case ("GET", "/v1/mobile/bots/demo/messages/live"):
            let attempt = Self.lock.withLock { Self.connections += 1; return Self.connections }
            let user = #"{"id":"user","role":"user","text":"<mobile_voice>quoted</mobile_voice>","createdAt":"2026-12-19T23:59:59Z"}"#
            let old = #"{"id":"old","role":"assistant","text":"First","createdAt":"2026-12-20T00:00:00Z","runId":"shared"}"#
            let new = #"{"id":"new","role":"assistant","text":"Second","createdAt":"2026-12-20T00:00:01Z","runId":"shared","openURL":"https://example.org/"}"#
            // Exercise a single NDJSON record much larger than a network buffer.
            let text = String(repeating: "Sample ", count: 1200)
            let rows = (0..<18).map { index in
                #"{"id":"row\#(index)","role":"user","text":"\#(text)","createdAt":"2026-12-20T00:00:00Z"}"#
            }.joined(separator: ",")
            let baseline = """
            {}
            {"type":"snapshot","working":true,"question":{"requestId":"q1","text":"When?"},"messages":[\(user),\(rows),\(old)],"newAssistantIds":["old"]}

            """
            body = attempt == 1 ? baseline : baseline + """
            {}
            {"type":"snapshot","messages":[\(old),\(new),\(new)],"newAssistantIds":[]}
            {"type":"snapshot","messages":[\(old),\(new),\(new)],"newAssistantIds":["old","new","missing"]}
            {"type":"snapshot","messages":[\(old),\(new),\(new)],"newAssistantIds":["old","new","missing"]}

            """
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            if attempt == 1 { client?.urlProtocolDidFinishLoading(self) }
            return
        case ("GET", "/v1/mobile/bots/demo/messages"), ("GET", "/v1/mobile/bots/other/messages"):
            let row = #"{"id":"same","role":"assistant","text":"Hello<screen_only> details</screen_only>","createdAt":"2026-12-20T00:00:00Z"}"#
            body = "{\"messages\":[\(row),\(row)]}"
        case ("GET", "/v1/mobile/bots/history/messages"):
            let rows = Self.historyTexts.enumerated().map { index, text in
                ["id": String(index), "role": "user", "text": text, "createdAt": "2026-12-20T00:00:00Z"]
            }
            body = String(decoding: try! JSONEncoder().encode(["messages": rows]), as: UTF8.self)
        case ("POST", "/v1/mobile/bots/voice/messages"), ("POST", "/v1/mobile/bots/rejected/messages"),
             ("POST", "/v1/mobile/bots/malformed/messages"), ("POST", "/v1/mobile/bots/acceptedPhoto/messages"):
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Mobile-Accepted-Receipt"), "1")
            let stream = request.httpBodyStream ?? InputStream(data: request.httpBody ?? Data())
            stream.open()
            defer { stream.close() }
            var bytes = [UInt8](repeating: 0, count: 4096)
            let count = stream.read(&bytes, maxLength: bytes.count)
            let fields = try? JSONDecoder().decode([String: String].self, from: Data(bytes.prefix(max(0, count))))
            XCTAssertEqual(fields?["text"], "wrapped\ntext")
            XCTAssertEqual(fields?["commandId"], "cmd")
            XCTAssertEqual(fields?["messageId"], "local")
            XCTAssertEqual(fields?["routeId"], "pinned")
            let rejected = url.path.contains("/rejected/")
            let malformed = url.path.contains("/malformed/")
            let payload = rejected ? #"{"error":{"code":"dispatch_rejected"}}"#
                : malformed ? #"{"accepted":true,"userMessageId":""}"#
                : #"{"accepted":true,"userMessageId":"canonical"}"#
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: rejected ? 503 : 202,
                httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(payload.utf8))
            client?.urlProtocolDidFinishLoading(self)
            return
        case ("POST", "/v1/mobile/bots/photo/messages"):
            XCTAssertEqual(request.networkServiceType, .background)
            let data: Data
            if let stream = request.httpBodyStream {
                stream.open()
                defer { stream.close() }
                var buffer = [UInt8](repeating: 0, count: 4096)
                var bytes = Data()
                while true {
                    let count = stream.read(&buffer, maxLength: buffer.count)
                    guard count > 0 else { break }
                    bytes.append(contentsOf: buffer.prefix(count))
                }
                data = bytes
            } else {
                data = request.httpBody ?? Data()
            }
            let fields = try? JSONDecoder().decode([String: String].self, from: data)
            XCTAssertEqual(fields?["text"], "Photo attached.")
            XCTAssertEqual(fields?["messageId"], "photo-message")
            XCTAssertEqual(fields?["routeId"], "AbC")
            XCTAssertEqual(fields?["commandId"], "photo-command")
            XCTAssertTrue(fields?["imageJPEGBase64"] == Self.testJPEG.base64EncodedString())
            body = #"{"runId":"picture","queued":false,"userMessageId":"photo-canonical"}"#
        case ("GET", "/v1/mobile/bots/photo/runs/picture"):
            body = #"{"type":"completed","text":"Photo received"}"#
        case ("POST", "/v1/mobile/bots/steer/messages"):
            body = #"{"runId":"shared","queued":false}"#
        case ("GET", "/v1/mobile/bots/steer/runs/shared"):
            Self.lock.withLock { Self.pending.append(self) }
            return
        case ("POST", "/v1/mobile/bots/demo/messages"):
            body = #"{"runId":"opaque","queued":true,"userMessageId":"canonical"}"#
        case ("POST", "/v1/mobile/bots/demo/answer"), ("POST", "/v1/mobile/bots/expired/answer"):
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
            let stream = request.httpBodyStream ?? InputStream(data: request.httpBody ?? Data())
            stream.open()
            defer { stream.close() }
            var bytes = [UInt8](repeating: 0, count: 4096)
            let count = stream.read(&bytes, maxLength: bytes.count)
            XCTAssertEqual(try? JSONDecoder().decode([String: String].self, from: Data(bytes.prefix(max(count, 0)))),
                           ["requestId": "q1", "text": "Neither. Try tomorrow."])
            let result = url.path.contains("expired") ? 409 : 204
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: result, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
            return
        case ("GET", "/v1/mobile/bots/demo/runs/opaque"):
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Mobile-Questions"), "1")
            body = """
            {"type":"progress","text":""}
            {"type":"progress","text":"Internal status"}
            {"type":"progress","messageId":"update","text":"Checking flights."}
            {"type":"completed","messageId":"final","text":"Hello","openURL":"https://example.org/"}

            """
        default:
            XCTFail("Unexpected route")
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

final class MobileBotTransportTests: XCTestCase {
    func testRoutedVoiceWireAndAcceptanceWithoutRun() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [BotProtocol.self]
        let client = MobileBotTransport(origin: URL(string: "https://example.test")!, token: "fixture", configuration: config)
        let item = VoiceOutboxItem(commandId: "cmd", messageId: "local", text: "text", wrappedText: "wrapped\ntext",
                                   routeId: "pinned", createdAt: Date())
        let receipt = try await client.dispatchVoice(item, threadId: "voice")
        XCTAssertEqual(receipt, T3DispatchResult(commandId: "cmd", messageId: "local", sequence: 0,
                                                 userMessageId: "canonical"))
        let photo = try await client.dispatchPhoto(threadId: "acceptedPhoto", routeID: item.routeId, text: item.wrappedText,
                                                   commandId: item.commandId, messageId: item.messageId, jpeg: BotProtocol.testJPEG)
        XCTAssertEqual(photo, receipt)
        do {
            _ = try await client.dispatchVoice(item, threadId: "malformed")
            XCTFail("Missing canonical ID")
        } catch URLError.cannotParseResponse {}
        do {
            _ = try await client.dispatchVoice(item, threadId: "rejected")
            XCTFail("Missing rejection")
        } catch let failure as MessageHTTPFailure {
            XCTAssertEqual(failure.status, 503)
            XCTAssertTrue(failure.rejected)
        }
        await client.disconnect()
    }

    func testPhotoTransferReportsActualBytesAndReservesReceipt() {
        final class Samples: @unchecked Sendable {
            let lock = NSLock()
            var values = [Double]()
        }
        let samples = Samples()
        let delegate = PhotoTransferDelegate(bytes: 1000) { value in
            samples.lock.withLock { samples.values.append(value) }
        }
        let session = URLSession.shared
        let task = session.dataTask(with: URL(string: "https://example.org")!)
        delegate.urlSession(session, didCreateTask: task)
        XCTAssertEqual(task.priority, URLSessionTask.lowPriority)
        for count: Int64 in [100, 100, 50, 1000, 1100] {
            delegate.urlSession(session, task: task, didSendBodyData: 1, totalBytesSent: count,
                                totalBytesExpectedToSend: 1000)
        }
        XCTAssertEqual(samples.values, [0.095, 0.95])
    }

    func testPhotoDispatchWireAndLimits() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [BotProtocol.self]
        let client = MobileBotTransport(origin: URL(string: "https://example.test")!, token: "fixture", configuration: config)
        var events = await client.makeEventStream().makeAsyncIterator()
        for invalid in [Data([1]), Data(count: 4 * 1024 * 1024 + 1)] {
            do {
                _ = try await client.dispatchPhoto(threadId: "invalid", routeID: "AbC", text: "", commandId: "", messageId: "", jpeg: invalid)
                XCTFail("Invalid image")
            } catch PhotoSendError.invalidImage {}
        }
        let result = try await client.dispatchPhoto(threadId: "photo", routeID: "AbC", text: "Photo attached.", commandId: "photo-command",
                                                    messageId: "photo-message", jpeg: BotProtocol.testJPEG)
        XCTAssertEqual(result.userMessageId, "photo-canonical")
        let working = await events.next()
        let completed = await events.next()
        XCTAssertEqual(working, .working(threadId: "photo", runId: "picture", userMessageId: "photo-message"))
        XCTAssertEqual(completed, .completed(threadId: "photo", runId: "picture", userMessageId: "photo-message",
                                             answerText: "Photo received"))
        await client.disconnect()
    }

    func testLiveHistoryReconnectAndCancellation() async {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [BotProtocol.self]
        let client = MobileBotTransport(origin: URL(string: "https://example.test")!, token: "fixture", configuration: config)
        BotProtocol.lock.withLock { BotProtocol.connections = 0 }
        let received = expectation(description: "Two baselines, a visible reply, then two late notifications")
        received.expectedFulfillmentCount = 5
        let stopped = expectation(description: "Cancelled while waiting for more bytes")
        let failed = expectation(description: "EOF reported before reconnect")
        let (snapshots, sink) = AsyncStream<BotHistorySnapshot>.makeStream()
        let reader = Task {
            await client.observeHistory(botId: "demo", onFailure: { failed.fulfill() }) { snapshot in
                sink.yield(snapshot)
                received.fulfill()
            }
            sink.finish()
            stopped.fulfill()
        }
        await fulfillment(of: [failed, received], timeout: 4, enforceOrder: true)
        reader.cancel()
        await fulfillment(of: [stopped], timeout: 2)
        sink.finish()
        var frames: [BotHistorySnapshot] = []
        for await snapshot in snapshots { frames.append(snapshot) }
        XCTAssertEqual(frames.first?.question, BotQuestion(requestId: "q1", text: "When?"))
        XCTAssertEqual(frames.first?.working, true)
        XCTAssertNil(frames.last?.working)
        XCTAssertNil(frames.last?.question)
        XCTAssertEqual(frames.first?.turns.count, 20)
        XCTAssertEqual(frames.first?.turns.first?.fullText, "<mobile_voice>quoted</mobile_voice>")
        XCTAssertEqual(frames.map(\.isBaseline), [true, true, false, false, false])
        XCTAssertEqual(frames.map(\.newAssistantIds), [[], [], [], ["new"], []])
        XCTAssertEqual(frames.last?.turns.compactMap(\.canonicalMessageId), ["old", "new"])
        XCTAssertEqual(frames.last?.turns.compactMap(\.runId), ["shared", "shared"])
    }

    func testAnswerOnlyTargetsOriginalQuestion() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [BotProtocol.self]
        let client = MobileBotTransport(origin: URL(string: "https://example.test")!, token: "fixture", configuration: config)
        try await client.answerQuestion(botId: "demo", requestId: "q1", text: "Neither. Try tomorrow.")
        do {
            try await client.answerQuestion(botId: "expired", requestId: "q1", text: "Neither. Try tomorrow.")
            XCTFail("Stale question accepted")
        } catch BotQuestionError.stale {}
    }

    func testQuestionDraftSurvivesRestartWithoutReinterpretingPlainText() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = VoiceDraftStore(directory: folder, server: "test", installation: "one")
        let bot = BotProfile(id: "a", name: "A", threadId: "a", environmentId: "e", voiceId: "a",
                             accentHex: "#000000", turnPolicy: .brisk, pinned: false, routeId: "A")
        let text = #"{"requestId":"no","text":"example"}"#
        try store.save(text, for: bot)
        XCTAssertNil(try store.loadDraft(bot).requestId)
        try store.save(text, for: bot, requestId: "q1")
        let restored = try VoiceDraftStore(directory: folder, server: "test", installation: "one").loadDraft(bot)
        XCTAssertEqual(restored.requestId, "q1")
        XCTAssertEqual(restored.text, text)
        try store.save("", for: bot)
        XCTAssertNil(try store.loadDraft(bot).requestId)
    }

    func testLiveHistoryStopsOn404() async {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [BotProtocol.self]
        let client = MobileBotTransport(origin: URL(string: "https://example.test")!, token: "fixture", configuration: config)
        let stopped = expectation(description: "Unsupported route")
        let reader = Task {
            await client.observeHistory(botId: "legacy") { _ in XCTFail("Unexpected snapshot") }
            stopped.fulfill()
        }
        defer { reader.cancel() }
        await fulfillment(of: [stopped], timeout: 2)
    }

    func testSteerReusesStreamAndTransfersReply() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [BotProtocol.self]
        let client = MobileBotTransport(origin: URL(string: "https://example.test")!, token: "fixture", configuration: config)
        let events = await client.makeEventStream()
        let done = expectation(description: "Latest message receives combined answer")
        let reader = Task {
            for await event in events {
                if case .completed(_, _, let id, _, _, _, _) = event {
                    XCTAssertEqual(id, "second")
                    done.fulfill()
                    return
                }
            }
        }
        defer { reader.cancel() }
        for id in ["first", "second"] {
            _ = try await client.dispatchUserMessage(threadId: "steer", text: id, commandId: id, messageId: id)
        }
        for _ in 0..<100 where BotProtocol.lock.withLock({ BotProtocol.pending.isEmpty }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        let streams = BotProtocol.lock.withLock {
            defer { BotProtocol.pending.removeAll() }
            return BotProtocol.pending
        }
        XCTAssertEqual(streams.count, 1)
        streams.first?.finishSharedReply()
        await fulfillment(of: [done], timeout: 2)
        await client.disconnect()
    }

    func testHistoryPreservesServerUserText() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [BotProtocol.self]
        let client = MobileBotTransport(origin: URL(string: "https://example.test")!, token: "fixture", configuration: config)
        let history = try await client.history(botId: "history")
        XCTAssertEqual(history.map(\.fullText), BotProtocol.historyTexts)
        XCTAssertEqual(history.map(\.spokenText), history.map(\.fullText))
    }

    func testHistoryScopesMessageIDsAndSplitsReplayText() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [BotProtocol.self]
        let client = MobileBotTransport(origin: URL(string: "https://example.test")!, token: "fixture", configuration: config)
        let demo = try await client.history(botId: "demo")
        let other = try await client.history(botId: "other")
        XCTAssertEqual(demo.map(\.botId), ["demo"])
        XCTAssertEqual(demo.first?.spokenText, "Hello")
        XCTAssertNotEqual(demo.first?.id, other.first?.id)
    }

    func testDeviceOnlyConfigAndReply() async throws {
        let bundle = try SetupBundle.decodeJSON(##"{"skirosBaseURL":"https://example.test","skirosToken":"fixture","bots":[{"id":"demo","name":"Demo","voiceId":"voice","accentHex":"#ff0000","turnPolicy":"patient","pinned":true}]}"##)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [BotProtocol.self]
        let client = MobileBotTransport(origin: URL(string: bundle.skirosBaseURL)!, token: bundle.skirosToken, configuration: config)
        var events = await client.makeEventStream().makeAsyncIterator()
        let result = try await client.dispatchUserMessage(threadId: bundle.mobileBots[0].threadId, text: "Hi", commandId: "cmd", messageId: "msg")
        XCTAssertEqual(result.messageId, "msg")
        XCTAssertEqual(result.userMessageId, "canonical")
        XCTAssertEqual(result.runId, "opaque")
        let first = await events.next()
        let update = await events.next()
        XCTAssertEqual(update, .commentary(threadId: "demo", runId: "opaque", userMessageId: "msg", messageId: "update", text: "Checking flights."))
        let final = await events.next()
        XCTAssertEqual(first, .working(threadId: "demo", runId: "opaque", userMessageId: "msg"))
        XCTAssertEqual(final, .completed(threadId: "demo", runId: "opaque", userMessageId: "msg", answerText: "Hello", openURL: "https://example.org/", messageId: "final"))
        await client.disconnect()
    }
}

final class MobileLinkTests: XCTestCase {
    func testAbsoluteAppAndWebLinks() {
        for invalid in ["https:///empty", "bad scheme://", "https://a@b.com", "/maps"] {
            XCTAssertNil(VoicePromptBuilder.mobileLink(invalid))
        }
        for url in ["tg://", "shortcuts://run-shortcut?name=Hello", "mailto:a@example.org", "http://example.org", "xyz:123"] {
            XCTAssertEqual(VoicePromptBuilder.mobileLink(url)?.absoluteString, url)
        }
        XCTAssertNotNil(VoicePromptBuilder.mobileLink("https://yandex.ru/maps/?rtext=~41.7,44.8&rtt=auto"))
    }
}

private actor PhotoFixture: MobilePhotoSource {
    var requests: [String] = []
    func reply(to request: MobilePhotoRequest) -> MobilePhotoReply {
        requests.append(request.requestId)
        XCTAssertEqual(request.count, 10)
        XCTAssertEqual(request.pixels, request.assetId == nil ? 320 : 1600)
        return .init(request, assets: [.init(id: "opaque", createdAt: "2026-12-20T12:00:00Z",
            screenshot: true, jpeg: Data([1, 2, 3]))])
    }
}

private final class PhotoProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private static var responses = 0
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture")
        let url = request.url!
        var code = 200
        let body: String
        switch url.lastPathComponent {
        case "messages": body = #"{"runId":"test123","queued":false}"#
        case "test123": return // Keep run open until disconnect.
        case "photo-requests":
            XCTAssertEqual(url.query, "device=1")
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Mobile-Probes"), "1")
            switch Self.lock.withLock({ Self.responses }) {
            case 0: body = #"{"requestId":"list","limit":50,"maxPixel":9999}"#
            case 1: body = #"{"requestId":"detail","assetId":"opaque","limit":50,"maxPixel":9999}"#
            default: code = 404; body = ""
            }
        case "photo-replies":
            guard let stream = request.httpBodyStream else { XCTFail("No body"); return }
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            let count = stream.read(&buffer, maxLength: buffer.count)
            let reply = try? JSONDecoder().decode(MobilePhotoReply.self, from: Data(buffer.prefix(max(0,count))))
            XCTAssertEqual(reply?.assets.first?.jpegBase64, "AQID")
            Self.lock.withLock { Self.responses += 1 }
            code = 204; body = ""
        default: XCTFail("Unexpected request"); return
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    static func count() -> Int { lock.withLock { responses } }
}

final class MobilePhotoTests: XCTestCase {
    func testRejectsStalePhotoRun() throws {
        let request = try JSONDecoder().decode(MobilePhotoRequest.self,
            from: Data(#"{"requestId":"detail","runId":"old"}"#.utf8))
        XCTAssertFalse(request.matches(run: "new"))
        XCTAssertTrue(request.matches(run: "old"))
    }

    func testAuthenticatedPhotoListAndDetailWithoutVoiceRun() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PhotoProtocol.self]
        let fixture = PhotoFixture()
        let client = MobileBotTransport(origin: URL(string: "https://example.test")!, token: "fixture",
                                        configuration: config, photos: { fixture }, probeHandler: { _ in "unknown" })
        let poll = Task { await client.serveDeviceRequests() }
        defer { poll.cancel() }
        for _ in 0..<100 where PhotoProtocol.count() < 2 { try await Task.sleep(for: .milliseconds(10)) }
        await client.disconnect()
        let requests = await fixture.requests
        XCTAssertEqual(requests, ["list","detail"])
        XCTAssertEqual(PhotoProtocol.count(), 2)
    }
}

final class NavigatorTests: XCTestCase {
    func testDedicatedRouteOnly() throws {
        func decode(_ json: String) throws -> MobileBotTransport.Update {
            try JSONDecoder().decode(MobileBotTransport.Update.self, from: Data("""
            {"type":"completed","text":"OK","openURL":"https://example.org","navigation":\(json)}
            """.utf8))
        }
        let route = try decode(#"{"latitude":41.72,"longitude":44.78}"#)
        XCTAssertNil(route.openURL)
        let link = try XCTUnwrap(route.navigation?.url)
        XCTAssertEqual(link.absoluteString, "yandexnavi://build_route_on_map?lat_to=41.72&lon_to=44.78")
        XCTAssertEqual(VoicePromptBuilder.mobileLink(link.absoluteString), link)
        for bad in ["{}", "null", #"{"latitude":"1&x=2","longitude":1}"#, #"{"latitude":91,"longitude":0}"#, #"{"latitude":0,"longitude":-181}"#] {
            let event = try decode(bad)
            XCTAssertNil(event.navigation?.url)
            XCTAssertNil(event.openURL)
            XCTAssertEqual(event.text, "OK")
        }
        XCTAssertNotNil(NavigatorDestination(latitude: -90, longitude: 180).url)
        XCTAssertNil(NavigatorDestination(latitude: .nan, longitude: .infinity).url)
    }
}

extension MobileLinkTests {
    func testProbeDoesNotReadPhotos() async throws {
        let client = MobileBotTransport(origin: URL(string: "https://example.org")!, token: "fixture",
            probeHandler: { $0.scheme == "tg" ? "available" : "unknown" })
        let source = PhotoFixture()
        do {
            for (url, expected) in [("tg://", "available"), ("other://", "unknown"), ("/relative", "unknown")] {
                let query = try JSONDecoder().decode(MobilePhotoRequest.self, from: Data("""
                {"requestId":"a","type":"canOpenURL","url":"\(url)"}
                """.utf8))
                let data = try await client.deviceReply(query, source: source)
                let reply = try JSONDecoder().decode([String:String].self, from: XCTUnwrap(data))
                XCTAssertEqual(reply, ["requestId":"a","status":expected])
            }
        }
        let requests = await source.requests
        XCTAssertTrue(requests.isEmpty)
    }
}
