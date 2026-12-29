import Foundation
import XCTest
@testable import AutomationMobileCore

private actor MockSkirosTransport: HTTPTransport {
    typealias Handler = @Sendable (HTTPRequest) async throws -> HTTPResponse

    private(set) var requests: [HTTPRequest] = []
    private let handler: Handler

    init(handler: @escaping Handler) {
        self.handler = handler
    }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        requests.append(request)
        return try await handler(request)
    }
}

private final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.unknown))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

final class SkirosAPIClientTests: XCTestCase {
    private let baseURL = URL(string: "https://server.example.ts.net")!
    private let token = "synthetic-mobile-device-token"

    private func makeURLProtocolClient() throws -> SkirosAPIClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        let session = URLSession(configuration: config)
        let transport = URLSessionHTTPTransport(session: session)
        return try SkirosAPIClient(baseURL: baseURL, bearerToken: token, http: transport)
    }

    private func sampleDocument(day: String = "2026-06-15", dayComplete: Bool = true) -> HealthDayDocument {
        HealthDayDocument(
            schemaVersion: 1,
            day: day,
            timeZone: "UTC",
            exportedAt: "2026-06-16T00:05:00Z",
            queriedThrough: "2026-06-16T00:04:55Z",
            dayComplete: dayComplete,
            metricLastSampleAt: ["step_count": "2026-06-15T23:50:00Z"],
            data: HealthDayData(metrics: [
                HealthExportMetric(
                    name: "step_count",
                    units: "count",
                    data: .quantity([
                        HealthQuantityRow(date: "2026-06-15 12:00:00 +0000", qty: 120.5, source: "Synthetic Watch"),
                    ])
                ),
            ])
        )
    }

    // MARK: - Transport Security & Auth Validation

    func testRejectsPlainHTTPSchemeUnlessExplicitlyAllowedForTesting() throws {
        XCTAssertThrowsError(
            try SkirosAPIClient(baseURLString: "http://server.example.ts.net", bearerToken: token)
        ) { error in
            XCTAssertEqual(error as? SkirosAPIError, .insecureScheme("http"))
            XCTAssertTrue((error as? SkirosAPIError)?.isPermanentClientError == true)
        }

        // Explicit test override permits HTTP for local test harnesses only.
        let allowed = try SkirosAPIClient(
            baseURLString: "http://127.0.0.1:8080",
            bearerToken: token,
            allowInsecureHTTPForTesting: true
        )
        XCTAssertEqual(allowed.baseURL.scheme, "http")
    }

    func testRejectsEmptyBearerTokenOnAuthenticatedRoutes() async throws {
        let transport = MockSkirosTransport { _ in
            XCTFail("Transport should not be invoked when Bearer token is missing")
            return HTTPResponse(statusCode: 500, body: Data())
        }
        let client = try SkirosAPIClient(baseURL: baseURL, bearerToken: "   ", http: transport)

        do {
            _ = try await client.uploadHealthDay(day: "2026-06-15", payload: sampleDocument())
            XCTFail("Expected missingBearerToken error")
        } catch let error as SkirosAPIError {
            XCTAssertEqual(error, .missingBearerToken)
            XCTAssertTrue(error.isPermanentClientError)
        }

        let regRequest = DeviceRegistrationRequest(
            deviceToken: "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
            apnsEnvironment: .production,
            bundleId: "com.tarantsov.automation.mobile",
            deviceName: "Test iPhone",
            appVersion: "0.1.0"
        )
        do {
            _ = try await client.registerDevice(installationID: "inst-1", request: regRequest)
            XCTFail("Expected missingBearerToken error")
        } catch let error as SkirosAPIError {
            XCTAssertEqual(error, .missingBearerToken)
        }
    }

    // MARK: - URLProtocol Stub Tests for Device Registration & Health Upload

    func testRegisterDeviceViaURLProtocolValidatesAckAndRejectsMalformedBody() async throws {
        let client = try makeURLProtocolClient()
        let request = DeviceRegistrationRequest(
            deviceToken: "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
            apnsEnvironment: .production,
            bundleId: "com.tarantsov.automation.mobile",
            deviceName: "Test iPhone",
            appVersion: "0.1.0",
            updatedAtRFC3339: "2026-06-16T00:05:00Z"
        )

        StubURLProtocol.handler = { urlRequest in
            XCTAssertEqual(urlRequest.httpMethod, "PUT")
            XCTAssertEqual(urlRequest.url?.absoluteString, "https://server.example.ts.net/v1/mobile/devices/inst-1234")
            XCTAssertEqual(urlRequest.value(forHTTPHeaderField: "Authorization"), "Bearer \(self.token)")
            let response = HTTPURLResponse(url: urlRequest.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
            let body = #"{"installationID":"inst-1234","apnsEnvironment":"production","registeredAt":"2026-06-16T00:05:01Z"}"#
            return (response, Data(body.utf8))
        }
        let result = try await client.registerDevice(installationID: "inst-1234", request: request)
        guard case .registered(let ack) = result else {
            XCTFail("Expected .registered, got \(result)")
            return
        }
        XCTAssertEqual(ack.installationID, "inst-1234")
        XCTAssertEqual(ack.apnsEnvironment, .production)

        // Malformed 200 body must fail rather than silently succeed.
        StubURLProtocol.handler = { urlRequest in
            let response = HTTPURLResponse(url: urlRequest.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
            return (response, Data("<html>ok</html>".utf8))
        }
        do {
            _ = try await client.registerDevice(installationID: "inst-1234", request: request)
            XCTFail("Expected invalidResponse on malformed 200")
        } catch let error as SkirosAPIError {
            if case .invalidResponse = error {} else { XCTFail("Wrong error: \(error)") }
        }
    }

    func testOversizedHealthDayStaysLocalWithoutPermanentFailure() async throws {
        let transport = MockSkirosTransport { _ in throw URLError(.notConnectedToInternet) }
        let client = try SkirosAPIClient(baseURL: baseURL, bearerToken: token, http: transport)
        let sample = sampleDocument()
        let oversized = HealthDayDocument(schemaVersion: 1, day: sample.day, timeZone: sample.timeZone,
            exportedAt: sample.exportedAt, queriedThrough: sample.queriedThrough, dayComplete: true,
            metricLastSampleAt: ["running_speed": sample.queriedThrough], data: .init(metrics: [
                .init(name: "running_speed", units: "mi/hr", data: .quantity([
                    .init(date: "2026-06-15 12:00:00 +0000", qty: 6, source: String(repeating: "x", count: 16 << 20))
                ]))
            ]))
        do {
            _ = try await client.uploadHealthDay(day: sample.day, payload: oversized)
            XCTFail("Oversized upload succeeded")
        } catch is HealthDayTooLarge {}
        let sent = await transport.requests
        XCTAssertTrue(sent.isEmpty)
    }

    func testHealthSyncContextOnlyChangesHeaders() async throws {
        let transport = MockSkirosTransport { _ in
            throw URLError(.notConnectedToInternet)
        }
        let client = try SkirosAPIClient(baseURL: baseURL, bearerToken: token, http: transport)
        let id = UUID()
        let context = HealthUploadContext(build: 13, syncID: id, trigger: .hk_observer, state: .background)
        let day = try XCTUnwrap(HealthCalendarDay(isoString: "2026-06-15"))
        _ = try? await client.uploadHealthDay(day: day, payload: sampleDocument(), context: context)
        _ = try? await client.uploadHealthDay(day: day, payload: sampleDocument())
        let requests = await transport.requests
        XCTAssertEqual(requests.count, 2)
        let first = try XCTUnwrap(requests.first)
        let second = try XCTUnwrap(requests.last)
        XCTAssertEqual(first.headers["X-Health-Sync"], "13:\(id.uuidString):hk_observer:background")
        XCTAssertNil(second.headers["X-Health-Sync"])
        XCTAssertEqual(first.body, second.body)
    }

    func testUploadHealthDayViaURLProtocolStrictValidationAnd409Reconciliation() async throws {
        let client = try makeURLProtocolClient()
        let expectedExportedAt = try XCTUnwrap(HealthTimestampFormatter.parseRFC3339("2026-06-16T00:05:00Z"))

        // 1. Valid 200 ACK
        StubURLProtocol.handler = { urlRequest in
            XCTAssertEqual(urlRequest.httpMethod, "PUT")
            XCTAssertEqual(urlRequest.url?.absoluteString, "https://server.example.ts.net/v1/health/days/2026-06-15")
            XCTAssertEqual(urlRequest.value(forHTTPHeaderField: "Authorization"), "Bearer \(self.token)")
            let response = HTTPURLResponse(url: urlRequest.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
            let body = #"{"day":"2026-06-15","exportedAt":"2026-06-16T00:05:00Z","dayComplete":true,"metricsCount":1,"stored":true}"#
            return (response, Data(body.utf8))
        }
        let okResult = try await client.uploadHealthDay(day: "2026-06-15", payload: sampleDocument())
        XCTAssertEqual(okResult, .uploaded(day: "2026-06-15", exportedAt: expectedExportedAt, dayComplete: true))

        // 2. Malformed / empty 200 body MUST throw invalidResponse (never false success!)
        StubURLProtocol.handler = { urlRequest in
            let response = HTTPURLResponse(url: urlRequest.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
            return (response, Data("not json".utf8))
        }
        do {
            _ = try await client.uploadHealthDay(day: "2026-06-15", payload: sampleDocument())
            XCTFail("Expected invalidResponse for malformed 200 body")
        } catch let error as SkirosAPIError {
            if case .invalidResponse = error {} else { XCTFail("Wrong error: \(error)") }
            XCTAssertFalse(error.isPermanentClientError)
        }

        // 3. Valid 204 empty body succeeds
        StubURLProtocol.handler = { urlRequest in
            let response = HTTPURLResponse(url: urlRequest.url!, statusCode: 204, httpVersion: "HTTP/1.1", headerFields: nil)!
            return (response, Data())
        }
        let ncResult = try await client.uploadHealthDay(day: "2026-06-15", payload: sampleDocument())
        XCTAssertEqual(ncResult, .uploaded(day: "2026-06-15", exportedAt: expectedExportedAt, dayComplete: true))

        // 4. Valid typed 409 Conflict parses server's currentExportedAt & currentDayComplete
        let serverCurrentAt = try XCTUnwrap(HealthTimestampFormatter.parseRFC3339("2026-06-16T02:30:00Z"))
        StubURLProtocol.handler = { urlRequest in
            let response = HTTPURLResponse(url: urlRequest.url!, statusCode: 409, httpVersion: "HTTP/1.1", headerFields: nil)!
            let body = """
            {
              "error": {
                "code": "stale_snapshot",
                "message": "Server already holds a newer snapshot.",
                "currentExportedAt": "2026-06-16T02:30:00Z",
                "currentDayComplete": true
              }
            }
            """
            return (response, Data(body.utf8))
        }
        let conflictResult = try await client.uploadHealthDay(day: "2026-06-15", payload: sampleDocument())
        XCTAssertEqual(
            conflictResult,
            .alreadyNewerOnServer(
                day: "2026-06-15",
                code: "stale_snapshot",
                message: "Server already holds a newer snapshot.",
                currentExportedAt: serverCurrentAt,
                currentDayComplete: true
            )
        )

        // 5. Malformed 409 (e.g. proxy HTML or missing metadata) MUST throw invalidResponse (never silent convergence!)
        StubURLProtocol.handler = { urlRequest in
            let response = HTTPURLResponse(url: urlRequest.url!, statusCode: 409, httpVersion: "HTTP/1.1", headerFields: nil)!
            return (response, Data(#"{"error":{"code":"stale_snapshot"}}"#.utf8))
        }
        do {
            _ = try await client.uploadHealthDay(day: "2026-06-15", payload: sampleDocument())
            XCTFail("Expected invalidResponse for 409 missing currentExportedAt/currentDayComplete")
        } catch let error as SkirosAPIError {
            if case .invalidResponse = error {} else { XCTFail("Wrong error: \(error)") }
        }
    }

    func testPermanentVsTransientErrorClassification() async throws {
        // 401 -> permanent
        let unauthClient = try SkirosAPIClient(
            baseURL: baseURL,
            bearerToken: "bad-token",
            http: MockSkirosTransport { _ in
                HTTPResponse(
                    statusCode: 401,
                    body: Data(#"{"error":{"code":"unauthorized","message":"Invalid token"}}"#.utf8)
                )
            }
        )
        do {
            _ = try await unauthClient.uploadHealthDay(day: "2026-06-15", payload: sampleDocument())
            XCTFail("Expected 401")
        } catch let error as SkirosAPIError {
            XCTAssertEqual(error, .unauthorized(statusCode: 401, message: "Invalid token"))
            XCTAssertTrue(error.isPermanentClientError)
        }

        // 403 -> permanent (wrong scope)
        let forbiddenClient = try SkirosAPIClient(
            baseURL: baseURL,
            bearerToken: token,
            http: MockSkirosTransport { _ in
                HTTPResponse(
                    statusCode: 403,
                    body: Data(#"{"error":{"code":"forbidden","message":"Missing mobile:device scope"}}"#.utf8)
                )
            }
        )
        do {
            _ = try await forbiddenClient.uploadHealthDay(day: "2026-06-15", payload: sampleDocument())
            XCTFail("Expected 403")
        } catch let error as SkirosAPIError {
            XCTAssertEqual(error, .unauthorized(statusCode: 403, message: "Missing mobile:device scope"))
            XCTAssertTrue(error.isPermanentClientError)
        }

        // 422 -> permanent
        let validationClient = try SkirosAPIClient(
            baseURL: baseURL,
            bearerToken: token,
            http: MockSkirosTransport { _ in
                HTTPResponse(
                    statusCode: 422,
                    body: Data(#"{"error":{"code":"invalid_payload","message":"Unknown unit"}}"#.utf8)
                )
            }
        )
        do {
            _ = try await validationClient.uploadHealthDay(day: "2026-06-15", payload: sampleDocument())
            XCTFail("Expected 422")
        } catch let error as SkirosAPIError {
            XCTAssertEqual(error, .validationFailed(message: "Unknown unit"))
            XCTAssertTrue(error.isPermanentClientError)
        }

        // 500 -> transient
        let serverErrorClient = try SkirosAPIClient(
            baseURL: baseURL,
            bearerToken: token,
            http: MockSkirosTransport { _ in
                HTTPResponse(statusCode: 500, body: Data("internal failure".utf8))
            }
        )
        do {
            _ = try await serverErrorClient.uploadHealthDay(day: "2026-06-15", payload: sampleDocument())
            XCTFail("Expected 500")
        } catch let error as SkirosAPIError {
            XCTAssertEqual(error, .serverError(statusCode: 500, message: "internal failure"))
            XCTAssertFalse(error.isPermanentClientError)
        }
    }

    func testCheckReachabilityEnforces3SecondTimeoutViaURLProtocol() async throws {
        let client = try makeURLProtocolClient()

        StubURLProtocol.handler = { request in
            XCTAssertEqual(request.url?.path, "/healthz")
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.timeoutInterval, 3.0, accuracy: 0.001)
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, Data(#"{"status":"ok"}"#.utf8))
        }
        let reachable = await client.checkReachability()
        XCTAssertEqual(reachable, .reachable)
        XCTAssertTrue(reachable.isReachable)

        StubURLProtocol.handler = { _ in
            throw URLError(.timedOut)
        }
        let unreachable = await client.checkReachability()
        XCTAssertFalse(unreachable.isReachable)
    }

    func testStrictACKValidationRejectsStoredFalseOlderTimestampContradictoryCompleteAndBadDevice409() async throws {
        let doc = sampleDocument(dayComplete: true)

        // 1. Health 200 with stored: false -> invalidResponse
        let storedFalseClient = try SkirosAPIClient(
            baseURL: baseURL,
            bearerToken: token,
            http: MockSkirosTransport { _ in
                HTTPResponse(
                    statusCode: 200,
                    body: Data(#"{"day":"2026-06-15","exportedAt":"2026-06-16T00:05:00Z","dayComplete":true,"stored":false}"#.utf8)
                )
            }
        )
        do {
            _ = try await storedFalseClient.uploadHealthDay(day: "2026-06-15", payload: doc)
            XCTFail("Expected invalidResponse for stored:false")
        } catch SkirosAPIError.invalidResponse {}

        // 2. Health 200 with older exportedAt -> invalidResponse
        let olderTimestampClient = try SkirosAPIClient(
            baseURL: baseURL,
            bearerToken: token,
            http: MockSkirosTransport { _ in
                HTTPResponse(
                    statusCode: 200,
                    body: Data(#"{"day":"2026-06-15","exportedAt":"2026-06-15T12:00:00Z","dayComplete":true,"stored":true}"#.utf8)
                )
            }
        )
        do {
            _ = try await olderTimestampClient.uploadHealthDay(day: "2026-06-15", payload: doc)
            XCTFail("Expected invalidResponse for older exportedAt")
        } catch SkirosAPIError.invalidResponse {}

        // 3. Health 200 contradicting dayComplete: true -> false -> invalidResponse
        let downgradeCompleteClient = try SkirosAPIClient(
            baseURL: baseURL,
            bearerToken: token,
            http: MockSkirosTransport { _ in
                HTTPResponse(
                    statusCode: 200,
                    body: Data(#"{"day":"2026-06-15","exportedAt":"2026-06-16T00:05:00Z","dayComplete":false,"stored":true}"#.utf8)
                )
            }
        )
        do {
            _ = try await downgradeCompleteClient.uploadHealthDay(day: "2026-06-15", payload: doc)
            XCTFail("Expected invalidResponse for contradictory dayComplete")
        } catch SkirosAPIError.invalidResponse {}

        // 4. Device registration 409 with unknown code / missing currentUpdatedAt -> invalidResponse
        let bad409Client = try SkirosAPIClient(
            baseURL: baseURL,
            bearerToken: token,
            http: MockSkirosTransport { _ in
                HTTPResponse(
                    statusCode: 409,
                    body: Data(#"{"error":{"code":"unknown_conflict","message":"nope"}}"#.utf8)
                )
            }
        )
        do {
            _ = try await bad409Client.registerDevice(
                installationID: "install-1",
                request: DeviceRegistrationRequest(
                    deviceToken: "aabbcc",
                    apnsEnvironment: .sandbox,
                    bundleId: "com.tarantsov.automation.mobile",
                    deviceName: "Test",
                    appVersion: "1.0",
                    updatedAt: Date()
                )
            )
            XCTFail("Expected invalidResponse for unrecognized 409 device conflict")
        } catch SkirosAPIError.invalidResponse {}
    }
}

extension SkirosAPIClientTests {
    func testPageDecisionRequiresExactReceiptAndReplaysIdentically() async throws {
        let id = String(repeating: "f", count: 32)
        for decision in [PageDecision.accepted, .declined] {
            let body = ["pageId": id, "state": decision.rawValue]
            let transport = MockSkirosTransport { request in
                XCTAssertEqual(request.method, "POST")
                XCTAssertEqual(request.url.absoluteString, "https://server.example.ts.net/v1/mobile/page/respond")
                XCTAssertEqual(request.headers["Authorization"], "Bearer synthetic-mobile-device-token")
                XCTAssertEqual(request.headers["Content-Type"], "application/json")
                XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: XCTUnwrap(request.body)), body)
                return HTTPResponse(statusCode: 200, body: try JSONEncoder().encode(body))
            }
            let client = try SkirosAPIClient(baseURL: baseURL, bearerToken: token, http: transport)
            for _ in 0..<2 {
                let result = await client.respondToPage(id, decision: decision)
                XCTAssertEqual(result, .confirmed)
            }
            for bad in ["bad", id.uppercased()] {
                let result = await client.respondToPage(bad, decision: decision)
                guard case .terminal = result else { return XCTFail("Invalid attempt sent") }
            }
            let requests = await transport.requests
            XCTAssertEqual(requests.count, 2)
        }
    }

    func testPageDecisionAmbiguousAndTerminalFailures() async throws {
        let id = String(repeating: "a", count: 32)
        func send(_ status: Int, _ json: String) async throws -> PageResponseResult {
            let transport = MockSkirosTransport { _ in
                if status == 0 { throw URLError(.timedOut) }
                return HTTPResponse(statusCode: status, body: Data(json.utf8))
            }
            let client = try SkirosAPIClient(baseURL: baseURL, bearerToken: token, http: transport)
            return await client.respondToPage(id, decision: .accepted)
        }
        for (status, body) in [(0, ""), (500, ""), (204, ""), (200, "bad"),
            (200, #"{"pageId":"other","state":"accepted"}"#),
            (200, #"{"pageId":"\#(id)","state":"declined"}"#), (404, "unknown"),
            (409, #"{"pageId":"other","state":"expired","error":{"code":"page_conflict"}}"#)] {
            let result = try await send(status, body)
            XCTAssertEqual(result, .retry)
        }
        for state in ["accepted", "declined", "expired", "canceled"] {
            let result = try await send(409, #"{"pageId":"\#(id)","state":"\#(state)","error":{"code":"page_conflict"}}"#)
            guard case .terminal(let message) = result else { return XCTFail(state) }
            XCTAssertTrue(message.contains(state))
        }
        for (status, body) in [(302, ""), (422, ""), (404, #"{"error":{"code":"page_not_found"}}"#)] {
            let result = try await send(status, body)
            guard case .terminal = result else { return XCTFail("Unexpected retry for \(status)") }
        }
    }
}
