import CryptoKit
import os
import XCTest
@testable import Automation

private typealias JSON = [String: Any]

private struct MockResponse {
    let status: Int
    let headers: [String: String]
    let body: String

    init(_ body: String = "", status: Int = 200, type: String = "application/json", session: String? = nil) {
        self.body = body
        self.status = status
        var headers = ["Content-Type": type]
        headers["Mcp-Session-Id"] = session
        self.headers = headers
    }
}

private final class MeetingURLProtocol: URLProtocol {
    typealias Handler = (URLRequest) throws -> MockResponse
    static let handler = OSAllocatedUnfairLock<Handler?>(uncheckedState: nil)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        do {
            let handler = try XCTUnwrap(Self.handler.withLockUnchecked { $0 })
            let reply = try handler(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: nil,
                                           headerFields: reply.headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(reply.body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

private final class FakeCredentials: T3MCPClient.CredentialStore {
    private let value = OSAllocatedUnfairLock<T3MCPClient.Credentials?>(initialState:
        .init(clientId: "client", bearer: "test-token", expiresAt: nil))
    func read() -> T3MCPClient.Credentials? { value.withLock { $0 } }
    func save(_ credentials: T3MCPClient.Credentials?) { value.withLock { $0 = credentials } }
}

private extension URLRequest {
    func bodyData() throws -> Data {
        if let httpBody { return httpBody }
        let stream = try XCTUnwrap(httpBodyStream)
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { return data }
            data.append(contentsOf: buffer.prefix(count))
        }
    }

    func json() throws -> JSON {
        try XCTUnwrap(JSONSerialization.jsonObject(with: bodyData()) as? JSON)
    }
}

private let speech = #"{"text":"Hello","language_code":"eng","words":[{"text":"Hello","type":"word","start":1.2,"end":1.6,"speaker_id":"speaker_9"},{"text":" ","type":"spacing"}]}"#
private let initialized = #"{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-06-18"}}"#
private let launched = #"{"jsonrpc":"2.0","id":2,"result":{"structuredContent":{"threadId":"thread-123"}}}"#

final class MeetingPipelineTests: XCTestCase {
    private var folder: URL!
    private var session: URLSession!
    private let credentials = FakeCredentials()
    private let stages = OSAllocatedUnfairLock(initialState: [MeetingProcessingStage]())
    private var metadataURL: URL { folder.appendingPathComponent("metadata.json") }
    private var runtime: URL { folder.appendingPathComponent("server-runtime.json") }
    private var transcript: URL { folder.appendingPathComponent("transcript.md") }
    private var t3: T3MCPClient { T3MCPClient(session: session, runtimeURL: runtime, credentials: credentials) }
    private var scribe: ScribeBatchClient { ScribeBatchClient(session: session, readKey: { "mock-key" }, readKeyterms: { ["Bubblehouse", "Привет"] }) }
    private var pipeline: MeetingPipeline { MeetingPipeline(scribe: scribe, t3MCP: t3) }

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try writeRuntime()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MeetingURLProtocol.self]
        session = URLSession(configuration: config)
        respond { request in
            XCTFail("Unexpected request to \(request.url!.path)")
            return MockResponse(status: 400)
        }
    }

    override func tearDownWithError() throws {
        session.invalidateAndCancel()
        MeetingURLProtocol.handler.withLockUnchecked { $0 = nil }
        try FileManager.default.removeItem(at: folder)
    }

    private func writeRuntime(port: Int = 3789, pid: Int32 = getpid()) throws {
        try Data(#"{"origin":"http://127.0.0.1:\#(port)","port":\#(port),"pid":\#(pid)}"#.utf8).write(to: runtime)
    }

    private func respond(_ handler: @escaping MeetingURLProtocol.Handler) {
        MeetingURLProtocol.handler.withLockUnchecked { $0 = handler }
    }

    private func metadata() throws -> MeetingMetadata {
        try MeetingStorage.readJSON(MeetingMetadata.self, from: metadataURL)
    }

    private func update(_ folder: URL, _ change: (inout MeetingMetadata) -> Void) -> MeetingMetadata? {
        XCTAssertEqual(folder, self.folder)
        do {
            var current = try metadata()
            change(&current)
            try MeetingStorage.writeAtomicJSON(current, to: metadataURL)
            return current
        } catch {
            XCTFail(error.localizedDescription)
            return nil
        }
    }

    private var progress: MeetingPipeline.Progress { { [stages] stage in stages.withLock { $0.append(stage) } } }

    private func prepare(duration: Double = 60) throws {
        try MeetingStorage.writeAtomicJSON(MeetingMetadata(startedAt: Date(), durationSeconds: duration), to: metadataURL)
    }

    private func word(_ text: String, _ start: Double, _ end: Double, _ speaker: String? = nil) -> ScribeWord {
        ScribeWord(text: text, type: "word", start: start, end: end, speakerId: speaker)
    }

    func testMergeOverlapsChangingSpeakersPauseAndAlignedTimestamps() throws {
        let mic = ScribeBatchResponse(text: "", languageCode: "eng", words: [
            word("One", 1, 2, "a"), word("two.", 3.5, 4, "b"),
            ScribeWord(text: " ", type: "spacing", start: 4, end: 6, speakerId: nil),
            word("Three", 6, 7), word("Later", 3661.2, 3662)
        ])
        let remote = ScribeBatchResponse(text: "", languageCode: "rus", words: [
            word("Да.", 1, 1.5, "z"), word("Нет.", 1.5, 2, "b"), word("Ага.", 2, 2.5, "z"),
            word("Ещё.", 5, 6, "z")
        ])
        let merged = TranscriptMerger.merge(mic: mic, remote: remote)
        XCTAssertEqual(merged.map(\.speaker), ["Andrey", "Remote 1", "Remote 2", "Remote 1", "Remote 1", "Andrey", "Andrey"])
        XCTAssertEqual(merged.map(\.start), [1, 1, 1.5, 2, 5, 6, 3661.2])
        XCTAssertEqual(merged.first?.text, "One two.")
        let metadata = MeetingMetadata(startedAt: Date(), durationSeconds: 3700, appName: "Zoom",
                                       meetingTitle: "Check-in", speakers: ["Alice"],
                                       calendarInvitees: [CalendarInvitee(name: "Invited Only", email: "guest@example.org", status: "pending")],
                                       micDelaySeconds: 15)
        let markdown = TranscriptMerger.markdown(folder: folder, metadata: metadata,
                                                audioFiles: [folder.appendingPathComponent("mic.flac")], mic: mic, remote: remote)
        XCTAssertFalse(markdown.contains("Invited Only"))
        XCTAssertFalse(markdown.contains("guest@example.org"))
        for expected in ["Recording: \(folder.lastPathComponent)", "Duration: 01:01:40", "App: Zoom", "Title: Check-in",
                         "Participants: Alice", "mic.flac", metadataURL.path, "[00:01] **Andrey:** One two.",
                         "[00:01] **Remote 1:** Да.", "[01:01:01] **Andrey:** Later"] {
            XCTAssertTrue(markdown.contains(expected), expected)
        }
    }

    func testScribeMultipartAndDecodedWords() async throws {
        let file = folder.appendingPathComponent("remote.flac")
        let bytes = Data(repeating: 0xf9, count: 530000)
        try bytes.write(to: file)
        let output = folder.appendingPathComponent("multipart")
        try ScribeBatchClient.writeMultipart(file: file, diarize: true, boundary: "test", to: output)
        let data = try Data(contentsOf: output)
        let range = try XCTUnwrap(data.range(of: bytes))
        let prefix = String(decoding: data[..<range.lowerBound], as: UTF8.self)
        for (field, value) in ["model_id": "scribe_v3", "no_verbatim": "true", "tag_audio_events": "false",
                               "timestamps_granularity": "word", "use_multi_channel": "false", "diarize": "true"] {
            XCTAssertTrue(prefix.contains("name=\"\(field)\"\r\n\r\n\(value)\r\n"))
        }
        XCTAssertFalse(prefix.contains("language_code"))
        XCTAssertFalse(prefix.contains("keyterms"))
        XCTAssertTrue(prefix.hasSuffix("Content-Type: audio/flac\r\n\r\n"))
        XCTAssertEqual(data[range.upperBound...], Data("\r\n--test--\r\n".utf8))
        let outputWithTerms = folder.appendingPathComponent("multipart-terms")
        try ScribeBatchClient.writeMultipart(
            file: file, diarize: true,
            keyterms: ["  Bubblehouse ", "bubblehouse", "Привет", "one two three four five six", String(repeating: "a", count: 51)],
            boundary: "test", to: outputWithTerms
        )
        let termBody = String(decoding: try Data(contentsOf: outputWithTerms), as: UTF8.self)
        XCTAssertTrue(termBody.contains("name=\"keyterms\"\r\n\r\nBubblehouse\r\n"))
        XCTAssertTrue(termBody.contains("name=\"keyterms\"\r\n\r\nПривет\r\n"))
        XCTAssertFalse(termBody.contains("one two three four five six"))
        XCTAssertFalse(termBody.contains(String(repeating: "a", count: 51)))
        respond { request in
            XCTAssertEqual(request.url?.absoluteString, "https://api.elevenlabs.io/v1/speech-to-text")
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.value(forHTTPHeaderField: "xi-api-key"), "mock-key")
            XCTAssertTrue(request.value(forHTTPHeaderField: "Content-Type")!.hasPrefix("multipart/form-data; boundary="))
            return MockResponse(speech)
        }
        let result = try await scribe.transcribe(file: file, diarize: true)
        XCTAssertEqual(result.languageCode, "eng")
        XCTAssertEqual(result.words.first?.speakerId, "speaker_9")
        XCTAssertEqual(result.words.first?.start, 1.2)
        XCTAssertNil(result.words.last?.start)
    }

    func testScribeWrapsPCMAndRetriesTransientFailures() async throws {
        let file = folder.appendingPathComponent("mic.pcm")
        let samples = Data(repeating: 1, count: 8000)
        try samples.write(to: file)
        let output = folder.appendingPathComponent("multipart")
        try ScribeBatchClient.writeMultipart(file: file, diarize: false, boundary: "test", to: output)
        let body = try Data(contentsOf: output)
        let start = try XCTUnwrap(body.range(of: Data("RIFF".utf8))).lowerBound
        XCTAssertEqual(body[(start + 44)..<(start + 44 + samples.count)], samples)
        XCTAssertTrue(String(decoding: body[..<start], as: UTF8.self).contains("name=\"diarize\"\r\n\r\nfalse"))
        var calls = 0
        respond { _ in
            calls += 1
            if calls == 1 { throw URLError(.networkConnectionLost) }
            if calls == 2 { return MockResponse(status: 503) }
            return MockResponse(speech)
        }
        let response = try await scribe.transcribe(file: file, diarize: false)
        XCTAssertEqual(response.text, "Hello")
        XCTAssertEqual(calls, 3)
    }

    func testMCPHandshakeStreamAndLaunch() async throws {
        let metadata = MeetingMetadata(startedAt: Date())
        let requestId = UUID().uuidString
        let client = t3
        XCTAssertEqual(client.connectionStatus(), .connected)
        try writeRuntime(port: 3876)
        var sequence: [String] = []
        respond { request in
            XCTAssertEqual(request.url?.absoluteString, "http://127.0.0.1:3876/mcp")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-token")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/json, text/event-stream")
            XCTAssertNil(request.value(forHTTPHeaderField: "Origin"))
            if !sequence.isEmpty {
                XCTAssertEqual(request.value(forHTTPHeaderField: "Mcp-Session-Id"), "abc")
                XCTAssertEqual(request.value(forHTTPHeaderField: "MCP-Protocol-Version"), "2025-06-18")
            }
            if request.httpMethod == "DELETE" {
                sequence.append("DELETE")
                return MockResponse(status: 204)
            }
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
            let rpc = try request.json()
            let method = try XCTUnwrap(rpc["method"] as? String)
            let params = try XCTUnwrap(rpc["params"] as? JSON)
            sequence.append(method)
            switch method {
            case "initialize":
                XCTAssertEqual(params["protocolVersion"] as? String, "2025-06-18")
                XCTAssertEqual(params["clientInfo"] as? [String: String], ["name": "Automation", "version": "1.0"])
                XCTAssertEqual((params["capabilities"] as? JSON)?.count, 0)
                return MockResponse(initialized, session: "abc")
            case "notifications/initialized":
                XCTAssertNil(rpc["id"])
                return MockResponse(status: 202)
            default:
                XCTAssertEqual(params["name"] as? String, "t3_thread_launch")
                let args = try XCTUnwrap(params["arguments"] as? JSON)
                XCTAssertEqual(args["projectId"] as? String, MeetingPaths.defaultMeProjectId)
                XCTAssertEqual(args["clientRequestId"] as? String, requestId)
                XCTAssertEqual(args["title"] as? String, "Meeting \(TranscriptMerger.localDate(metadata.startedAt))")
                XCTAssertEqual(args["generateTitle"] as? Bool, false)
                XCTAssertEqual(args["interactionMode"] as? String, "default")
                XCTAssertEqual(args["runtimeMode"] as? String, "full-access")
                XCTAssertEqual(args["workspaceStrategy"] as? [String: String], ["type": "root"])
                XCTAssertEqual(args["message"] as? String, "Use the ingest-meeting skill on \"\(self.folder.path)\".")
                let model = try XCTUnwrap(args["modelSelection"] as? JSON)
                XCTAssertEqual(model["instanceId"] as? String, "antigravity")
                XCTAssertEqual(model["model"] as? String, "gemini-4-neon")
                XCTAssertEqual(model["options"] as? [String: String], ["thought_level": "high"])
                let stream = ": heartbeat\r\n\r\ndata: {\"method\":\"progress\"}\r\n\r\nevent: message\r\ndata: {\"id\":2,\r\ndata: \"result\":{\"structuredContent\":{\"threadId\":\"thread-123\"}}}\r\n\r\n"
                return MockResponse(stream, type: "text/event-stream; charset=utf-8")
            }
        }
        let thread = try await client.launchMeetingIngestion(folder: folder, metadata: metadata, clientRequestId: requestId)
        XCTAssertEqual(thread, "thread-123")
        XCTAssertEqual(sequence, ["initialize", "notifications/initialized", "tools/call", "DELETE"])
    }

    func testMCPUnauthorizedClearsBearerAndCleansUp() async throws {
        var deleted = false
        respond { request in
            if request.httpMethod == "DELETE" { deleted = true; return MockResponse(status: 204) }
            if try request.json()["method"] as? String == "initialize" { return MockResponse(initialized, session: "abc") }
            return MockResponse(status: 401)
        }
        do {
            _ = try await t3.callTool(name: "example", arguments: [:])
            XCTFail("Expected 401")
        } catch T3MCPClient.Failure.needsAuthorization {}
        XCTAssertTrue(deleted)
        XCTAssertNil(credentials.read())
        XCTAssertEqual(t3.connectionStatus(), .needsAuthorization)
        try writeRuntime(pid: Int32.max)
        guard case .unavailable = t3.connectionStatus() else { return XCTFail("Stale runtime accepted") }
    }

    func testOAuthPKCEWithRealLoopbackCallback() async throws {
        credentials.save(nil)
        let issuer = "http://127.0.0.1:3789"
        let callbackDone = expectation(description: "Loopback HTML received")
        let challenge = OSAllocatedUnfairLock(initialState: "")
        let redirect = OSAllocatedUnfairLock(initialState: "")
        let client = T3MCPClient(session: session, runtimeURL: runtime, credentials: credentials) { url in
            XCTAssertEqual(url.path, "/oauth/mcp/authorize")
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
            @Sendable func get(_ key: String) -> String? { items.first { $0.name == key }?.value }
            XCTAssertEqual(get("client_id"), "client")
            XCTAssertEqual(get("code_challenge_method"), "S256")
            XCTAssertEqual(get("resource"), issuer + "/mcp")
            XCTAssertEqual(get("redirect_uri"), redirect.withLock { $0 })
            challenge.withLock { $0 = get("code_challenge")! }
            let callback = URL(string: get("redirect_uri")!)!
            XCTAssertEqual(callback.host, "127.0.0.1")
            XCTAssertEqual(callback.path, "/callback")
            let state = get("state")!
            Task {
                defer { callbackDone.fulfill() }
                do {
                    for nonce in ["invalid", state] {
                        let url = callback.appending(queryItems: [
                            URLQueryItem(name: "code", value: "callback-code"), URLQueryItem(name: "state", value: nonce),
                            URLQueryItem(name: "iss", value: issuer)
                        ])
                        let (data, response) = try await URLSession.shared.data(from: url)
                        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, nonce == state ? 200 : 400)
                        XCTAssertEqual(String(decoding: data, as: UTF8.self).contains("Connected to T3 Code"), nonce == state)
                    }
                } catch { XCTFail(error.localizedDescription) }
            }
            return true
        }
        respond { request in
            switch request.url!.path {
            case "/.well-known/oauth-protected-resource/mcp":
                return MockResponse(#"{"resource":"\#(issuer)/mcp","authorization_servers":["\#(issuer)"]}"#)
            case "/.well-known/oauth-authorization-server":
                return MockResponse(#"{"issuer":"\#(issuer)","authorization_endpoint":"\#(issuer)/oauth/mcp/authorize","token_endpoint":"\#(issuer)/oauth/mcp/token","registration_endpoint":"\#(issuer)/oauth/mcp/register","code_challenge_methods_supported":["S256"]}"#)
            case "/oauth/mcp/register":
                let registration = try request.json()
                let uri = try XCTUnwrap((registration["redirect_uris"] as? [String])?.first)
                redirect.withLock { $0 = uri }
                return MockResponse(#"{"client_id":"client"}"#, status: 201)
            case "/oauth/mcp/token":
                XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/x-www-form-urlencoded")
                let query = try String(decoding: request.bodyData(), as: UTF8.self)
                let items = try XCTUnwrap(URLComponents(string: "?\(query)")?.queryItems)
                func get(_ key: String) -> String? { items.first { $0.name == key }?.value }
                XCTAssertEqual(get("redirect_uri"), redirect.withLock { $0 })
                XCTAssertEqual(get("code"), "callback-code")
                XCTAssertEqual(get("client_id"), "client")
                XCTAssertEqual(get("grant_type"), "authorization_code")
                let verifier = try XCTUnwrap(get("code_verifier"))
                XCTAssertEqual(verifier.count, 43)
                let digest = Data(SHA256.hash(data: Data(verifier.utf8))).base64EncodedString()
                    .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
                    .replacingOccurrences(of: "=", with: "")
                XCTAssertEqual(challenge.withLock { $0 }, digest)
                return MockResponse(#"{"access_token":"fresh","token_type":"Bearer","expires_in":3600}"#)
            default:
                XCTFail("Unexpected OAuth request")
                return MockResponse(status: 404)
            }
        }
        try await client.authorize()
        await fulfillment(of: [callbackDone], timeout: 5)
        XCTAssertEqual(client.connectionStatus(), .connected)
        XCTAssertEqual(credentials.read()?.clientId, "client")
        XCTAssertEqual(credentials.read()?.bearer, "fresh")
    }

    private func respondToLaunch(_ launch: @escaping (JSON) throws -> MockResponse) {
        respond { request in
            if request.httpMethod == "DELETE" { return MockResponse(status: 204) }
            let rpc = try request.json()
            switch rpc["method"] as? String {
            case "initialize": return MockResponse("data: \(initialized)\n\n", type: "text/event-stream", session: "session")
            case "notifications/initialized": return MockResponse(status: 202)
            case "tools/call":
                let params = try XCTUnwrap(rpc["params"] as? JSON)
                return try launch(XCTUnwrap(params["arguments"] as? JSON))
            default:
                XCTFail("Unexpected request")
                return MockResponse(status: 400)
            }
        }
    }

    func testCacheAndShortRecordingManualRetryNeverLaunchesTwice() async throws {
        try prepare(duration: 59)
        try Data(repeating: 1, count: 4000).write(to: folder.appendingPathComponent("mic.pcm"))
        var uploads = 0
        respond { request in
            XCTAssertEqual(request.url?.host, "api.elevenlabs.io")
            uploads += 1
            return MockResponse(speech)
        }
        await pipeline.process(folder: folder, metadataUpdater: update, onProgress: progress)
        XCTAssertEqual(try metadata().rawTranscriptFile, "transcript.md")
        XCTAssertNil(try metadata().t3ClientRequestId)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent(".scribe-mic.json").path))
        try FileManager.default.removeItem(at: transcript)
        await pipeline.process(folder: folder, metadataUpdater: update, onProgress: progress)
        XCTAssertTrue(try String(contentsOf: transcript).contains("**Andrey:** Hello"))
        XCTAssertEqual(uploads, 1)
        var calls = 0
        respondToLaunch { _ in calls += 1; return MockResponse(launched) }
        await pipeline.process(folder: folder, forceT3: true, metadataUpdater: update, onProgress: progress)
        await pipeline.launchT3Only(folder: folder, metadataUpdater: update, onProgress: progress)
        await pipeline.process(folder: folder, forceT3: true, metadataUpdater: update, onProgress: progress)
        XCTAssertEqual(try metadata().t3ThreadId, "thread-123")
        XCTAssertNotNil(try metadata().t3LaunchedAt)
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(stages.withLock { $0 }, [.transcribing, .transcribing, .launchingT3])
    }

    func testLostLaunchResponseReplaysPersistedIDAndPreservesTranscript() async throws {
        try prepare()
        try Data("Existing".utf8).write(to: transcript)
        var ids: [String] = []
        respondToLaunch { args in
            let id = try XCTUnwrap(args["clientRequestId"] as? String)
            XCTAssertNotNil(UUID(uuidString: id))
            XCTAssertEqual(id, try self.metadata().t3ClientRequestId)
            ids.append(id)
            if ids.count == 1 { throw URLError(.networkConnectionLost) }
            return MockResponse(launched)
        }
        await pipeline.process(folder: folder, metadataUpdater: update, onProgress: progress)
        XCTAssertNotNil(try metadata().lastError)
        XCTAssertNil(try metadata().t3ThreadId)
        XCTAssertTrue(stages.withLock { $0.last?.isFailure == true })
        await pipeline.launchT3Only(folder: folder, metadataUpdater: update, onProgress: progress)
        XCTAssertEqual(ids.count, 2)
        XCTAssertEqual(Set(ids).count, 1)
        XCTAssertEqual(try metadata().t3ThreadId, "thread-123")
        XCTAssertNil(try metadata().lastError)
        XCTAssertEqual(try String(contentsOf: transcript), "Existing")
    }

    func testIngestSidecarAndFailedMetadataWriteBlockAutoLaunch() async throws {
        try prepare()
        try Data("Existing".utf8).write(to: transcript)
        let ingest = folder.appendingPathComponent("ingest.json")
        try Data("{}".utf8).write(to: ingest)
        await pipeline.process(folder: folder, metadataUpdater: update, onProgress: progress)
        XCTAssertNil(try metadata().t3ClientRequestId)
        XCTAssertTrue(stages.withLock { $0.isEmpty })
        try FileManager.default.removeItem(at: ingest)
        await pipeline.process(folder: folder, metadataUpdater: { _, _ in nil }, onProgress: progress)
        XCTAssertTrue(stages.withLock { $0.last?.isFailure == true })
        XCTAssertNil(try metadata().t3ClientRequestId)
    }

    func testPartialTrackFailureWritesTranscriptAndDoesNotRetry400() async throws {
        try prepare(duration: 120)
        for track in ["mic", "remote"] {
            try Data(repeating: 1, count: 4000).write(to: folder.appendingPathComponent(track + ".pcm"))
        }
        let uploads = OSAllocatedUnfairLock(initialState: 0)
        var t3Calls = 0
        respond { request in
            if request.url?.host == "127.0.0.1" {
                if request.httpMethod == "DELETE" { return MockResponse(status: 204) }
                t3Calls += 1
                let rpc = try request.json()
                switch rpc["method"] as? String {
                case "initialize": return MockResponse(initialized, session: "s")
                case "notifications/initialized": return MockResponse(status: 202)
                default: return MockResponse(launched)
                }
            }
            let count = uploads.withLock { $0 += 1; return $0 }
            return count == 1 ? MockResponse(status: 400) : MockResponse(speech)
        }
        await pipeline.process(folder: folder, metadataUpdater: update, onProgress: progress)
        XCTAssertEqual(uploads.withLock { $0 }, 2)
        XCTAssertEqual(t3Calls, 0)
        XCTAssertNotNil(try metadata().lastError)
        XCTAssertNil(try metadata().t3ThreadId)
        XCTAssertEqual(try metadata().warnings.count, 1)
        XCTAssertTrue(try metadata().warnings[0].contains("HTTP 400"))
        XCTAssertTrue(try String(contentsOf: transcript).contains("Hello"))

        // Retry uploads only the failed track using the cached successful track, clears lastError, and launches T3.
        respond { request in
            if request.url?.host == "127.0.0.1" {
                if request.httpMethod == "DELETE" { return MockResponse(status: 204) }
                t3Calls += 1
                let rpc = try request.json()
                switch rpc["method"] as? String {
                case "initialize": return MockResponse(initialized, session: "s")
                case "notifications/initialized": return MockResponse(status: 202)
                default: return MockResponse(launched)
                }
            }
            uploads.withLock { $0 += 1 }
            return MockResponse(speech)
        }
        await pipeline.process(folder: folder, metadataUpdater: update, onProgress: progress)
        XCTAssertEqual(uploads.withLock { $0 }, 3)
        XCTAssertGreaterThan(t3Calls, 0)
        XCTAssertEqual(try metadata().t3ThreadId, "thread-123")
        XCTAssertNil(try metadata().lastError)
        let merged = try String(contentsOf: transcript)
        XCTAssertTrue(merged.contains("**Andrey:** Hello"))
        XCTAssertTrue(merged.contains("**Remote 1:** Hello"))
    }

    func testMissingShortAndSilentTracksFailWithoutUploading() async throws {
        try prepare()
        await pipeline.process(folder: folder, metadataUpdater: update, onProgress: progress)
        XCTAssertNotNil(try metadata().lastError)
        try Data(repeating: 1, count: 3198).write(to: folder.appendingPathComponent("mic.pcm"))
        try Data(repeating: 0, count: 6000).write(to: folder.appendingPathComponent("remote.pcm"))
        await pipeline.process(folder: folder, metadataUpdater: update, onProgress: progress)
        XCTAssertNotNil(try metadata().lastError)
        XCTAssertFalse(FileManager.default.fileExists(atPath: transcript.path))
        XCTAssertEqual(stages.withLock { $0.filter(\.isFailure).count }, 2)
    }

    func testCaptureStatsSkipSilentAudioAndKeepOneRemoteSpeakerNumbered() async throws {
        try prepare(duration: 30)
        let mic = TrackCaptureInfo(filename: "mic.flac", frameCount: 32000, sampleRate: 16000,
                                   durationSeconds: 2, peakLevel: 0, hadAudio: true)
        let remote = TrackCaptureInfo(filename: "remote.flac", frameCount: 32000, sampleRate: 16000,
                                      durationSeconds: 2, peakLevel: 0.8, hadAudio: false)
        for track in [mic, remote] {
            try Data(repeating: 1, count: 4000).write(to: folder.appendingPathComponent(track.filename))
        }
        _ = update(folder) { $0.micTrack = mic; $0.remoteTrack = remote }
        await pipeline.process(folder: folder, metadataUpdater: update, onProgress: progress)
        XCTAssertNotNil(try metadata().lastError)
        _ = update(folder) { $0.remoteTrack?.hadAudio = true }
        respond { _ in MockResponse(speech) }
        await pipeline.process(folder: folder, metadataUpdater: update, onProgress: progress)
        XCTAssertNil(try metadata().lastError)
        let text = try String(contentsOf: transcript)
        XCTAssertTrue(text.contains("[00:01] **Remote 1:** Hello"))
        XCTAssertFalse(text.contains("**Andrey:**"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent(".scribe-remote.json").path))
    }

    func testBothTrackErrorsRetainAudioAndReportFailure() async throws {
        try prepare()
        let tracks = ["mic.pcm", "remote.pcm"].map { folder.appendingPathComponent($0) }
        let samples = Data(repeating: 1, count: 4000)
        for file in tracks { try samples.write(to: file) }
        respond { _ in MockResponse(status: 422) }
        await pipeline.process(folder: folder, metadataUpdater: update, onProgress: progress)
        let message = try XCTUnwrap(metadata().lastError)
        XCTAssertTrue(message.contains("mic"))
        XCTAssertTrue(message.contains("remote"))
        XCTAssertTrue(message.contains("422"))
        XCTAssertEqual(stages.withLock { $0.last }, .failed(message))
        XCTAssertFalse(FileManager.default.fileExists(atPath: transcript.path))
        for file in tracks { XCTAssertEqual(try Data(contentsOf: file), samples) }
    }

    func testT3OnlyRequiresTranscriptAndReportsUnavailableServer() async throws {
        try prepare()
        await pipeline.launchT3Only(folder: folder, metadataUpdater: update, onProgress: progress)
        XCTAssertTrue(try metadata().lastError?.contains("transcript.md") == true)
        XCTAssertNil(try metadata().t3ClientRequestId)
        try Data("Hello".utf8).write(to: transcript)
        try FileManager.default.removeItem(at: runtime)
        await pipeline.launchT3Only(folder: folder, metadataUpdater: update, onProgress: progress)
        XCTAssertTrue(try metadata().lastError?.contains("T3 Code is not running") == true)
        XCTAssertNotNil(try metadata().t3ClientRequestId)
        XCTAssertEqual(try String(contentsOf: transcript), "Hello")
    }

    func testT3CredentialFileMissingReturnsNil() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("t3-mcp-\(UUID().uuidString).json")
        XCTAssertNil(try T3CredentialFileStore(url: url).read())
    }

    func testT3CredentialFileSaveReadModeAndRemoval() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("t3-mcp-\(UUID().uuidString)", isDirectory: true)
        let url = dir.appendingPathComponent("t3-mcp-credentials.json")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = T3CredentialFileStore(url: url)
        let saved = T3MCPClient.Credentials(
            clientId: "client-id", bearer: "secret-token",
            expiresAt: Date(timeIntervalSinceReferenceDate: 780_000_000)
        )
        try store.save(saved)
        let loaded = try XCTUnwrap(try store.read())
        XCTAssertEqual(loaded.clientId, saved.clientId)
        XCTAssertEqual(loaded.bearer, saved.bearer)
        XCTAssertEqual(loaded.expiresAt, saved.expiresAt)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int, 0o600)
        try store.save(nil)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        try store.save(nil)
        XCTAssertNil(try store.read())
    }

    func testT3CredentialFileReadRejectsSymlink() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("t3-mcp-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let real = dir.appendingPathComponent("real.json")
        let link = dir.appendingPathComponent("link.json")
        try T3CredentialFileStore(url: real).save(
            T3MCPClient.Credentials(clientId: "client-id", bearer: "secret-token", expiresAt: nil)
        )
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: real.path)
        XCTAssertThrowsError(try T3CredentialFileStore(url: link).read()) { error in
            guard case T3MCPClient.Failure.unavailable(let message) = error else {
                return XCTFail("Expected unavailable, got \(error)")
            }
            XCTAssertTrue(message.localizedCaseInsensitiveContains("symlink"), message)
        }
    }

    func testT3CredentialFileReadRejectsWorldReadableFile() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("t3-mcp-\(UUID().uuidString)", isDirectory: true)
        let url = dir.appendingPathComponent("t3-mcp-credentials.json")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = T3CredentialFileStore(url: url)
        try store.save(T3MCPClient.Credentials(clientId: "client-id", bearer: "secret-token", expiresAt: nil))
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int, 0o644)
        XCTAssertThrowsError(try store.read()) { error in
            guard case T3MCPClient.Failure.unavailable = error else {
                return XCTFail("Expected unavailable, got \(error)")
            }
        }
    }
}

extension MeetingPipelineTests {
    func testVoiceMissingModelsFailureAndTimeoutStillLaunchT3() async throws {
        let store = VoiceprintStore(url: try VoiceprintStore.resolvedPath(folder).appendingPathComponent("private/voices.json"))
        let session = VoiceSession(recordingId: "other", centroid: Array(repeating: 0.0625, count: 256),
                                   cleanTurnCount: 5, cleanSeconds: 15, sourceTurnIndices: Array(0..<5),
                                   sourceRemoteNumbers: [1])
        try store.update { try $0.upsert(name: "A", session: session) }
        let cache = VoiceEvidenceCache(folder: folder, store: store)
        try Data(speech.utf8).write(to: cache.scribe)
        try Data("Existing".utf8).write(to: transcript)
        try Data().write(to: cache.audio)
        let helper = folder.appendingPathComponent("helper")
        let models = folder.appendingPathComponent("models")
        let marker = folder.appendingPathComponent("called")
        let runner = VoiceprintRunner(store: store, models: models, executable: helper, timeout: .milliseconds(300))
        let pipeline = MeetingPipeline(scribe: scribe, t3MCP: t3, voiceprints: runner)
        for scenario in ["missing", "failure", "timeout"] {
            try prepare()
            if scenario == "failure" {
                for path in VoiceModels.manifest.keys {
                    let url = models.appendingPathComponent(path)
                    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try Data().write(to: url)
                }
            }
            let action = scenario == "timeout" ? "exec /bin/sleep 15" : "exit 12"
            let script = "#!/bin/sh\n[ \"$1\" = --voice-match ] || exit 3\necho called > \"$2/called\"\n\(action)\n"
            try Data(script.utf8).write(to: helper, options: .atomic)
            XCTAssertEqual(chmod(helper.path, 0o700), 0)
            try Data("old".utf8).write(to: cache.file)
            respondToLaunch { _ in
                XCTAssertFalse(FileManager.default.fileExists(atPath: cache.file.path))
                XCTAssertEqual(FileManager.default.fileExists(atPath: marker.path), scenario != "missing")
                return MockResponse(launched)
            }
            let start = ContinuousClock.now
            if scenario == "failure" {
                await pipeline.process(folder: folder, metadataUpdater: update, onProgress: progress)
            } else {
                await pipeline.launchT3Only(folder: folder, metadataUpdater: update, onProgress: progress)
            }
            XCTAssertLessThan(start.duration(to: .now), .seconds(5))
            XCTAssertEqual(try metadata().t3ThreadId, "thread-123")
            XCTAssertNil(try metadata().lastError)
            if scenario != "missing" { try FileManager.default.removeItem(at: marker) }
        }
    }
}
