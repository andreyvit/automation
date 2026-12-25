import Foundation
import XCTest
@testable import AutomationMobileCore

private actor RecordingEnrollmentTransport: HTTPTransport {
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

    func requestCount() -> Int {
        requests.count
    }

    func recordedRequests() -> [HTTPRequest] {
        requests
    }
}

private final class EnrollmentRedirectURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var _requestedURLs: [String] = []
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?
    private let stateLock = NSLock()
    private var isStopped = false

    static func reset() {
        lock.withLock {
            _requestedURLs = []
        }
    }

    static func requestedURLs() -> [String] {
        lock.withLock { _requestedURLs }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        if let urlString = request.url?.absoluteString {
            Self.lock.withLock {
                Self._requestedURLs.append(urlString)
            }
        }
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.unknown))
            return
        }
        do {
            let (response, data) = try handler(request)
            if (300...399).contains(response.statusCode),
               let location = response.value(forHTTPHeaderField: "Location"),
               let currentURL = request.url,
               let redirectURL = URL(string: location, relativeTo: currentURL)?.absoluteURL {
                var redirectRequest = URLRequest(url: redirectURL)
                redirectRequest.httpMethod = (response.statusCode == 307 || response.statusCode == 308)
                    ? request.httpMethod
                    : "GET"
                if let auth = request.value(forHTTPHeaderField: "Authorization") {
                    redirectRequest.setValue(auth, forHTTPHeaderField: "Authorization")
                }
                // Trigger URLSession's real redirect pipeline so URLSessionTaskDelegate's
                // willPerformHTTPRedirection MUST fire. If the delegate allows the redirect,
                // URLSession cancels this protocol (stopLoading); if the delegate refuses it
                // via completionHandler(nil), this protocol finishes delivering the 3xx response.
                client?.urlProtocol(self, wasRedirectedTo: redirectRequest, redirectResponse: response)
                DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(25)) { [weak self] in
                    guard let self else { return }
                    let stopped = self.stateLock.withLock { self.isStopped }
                    guard !stopped else { return }
                    self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                    self.client?.urlProtocol(self, didLoad: data)
                    self.client?.urlProtocolDidFinishLoading(self)
                }
                return
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {
        stateLock.withLock {
            isStopped = true
        }
    }
}

final class MobileEnrollmentTests: XCTestCase {
    private let enrolledHost = "https://server.example.ts.net:8444"
    private let installationID = "550e8400-e29b-41d4-a716-446655440000"
    private let syntheticToken = "synthetic-enrolled-device-token-001"

    private func sampleSetupBundleJSON(
        skirosBaseURL: String = "https://server.example.ts.net:8444",
        skirosToken: String? = "synthetic-enrolled-device-token-001"
    ) -> Data {
        let tokenField: String
        if let skirosToken {
            tokenField = "\"skirosToken\": \"\(skirosToken)\","
        } else {
            tokenField = ""
        }
        let json = """
        {
          "t3BaseURL": "https://t3.example.ts.net",
          "skirosBaseURL": "\(skirosBaseURL)",
          \(tokenField)
          "elevenLabsKey": "synthetic-elevenlabs-key",
          "jevKey": "synthetic-jev-key",
          "bots": [
            {
              "id": "planner",
              "name": "Planner",
              "threadId": "thr_planner_01",
              "routeId": "CaseSensitive-A_b",
              "environmentId": "env_demo_01",
              "voiceId": "voice_planner_01",
              "accentHex": "#3B82F6",
              "turnPolicy": "brisk",
              "pinned": true
            },
            {
              "id": "journal",
              "name": "Journal",
              "threadId": "thr_journal_01",
              "environmentId": "env_demo_01",
              "voiceId": "voice_journal_01",
              "accentHex": "#10B981",
              "turnPolicy": "patient",
              "pinned": true
            },
            {
              "id": "support",
              "name": "Support",
              "threadId": "thr_support_01",
              "environmentId": "env_demo_01",
              "voiceId": "voice_support_01",
              "accentHex": "#F59E0B",
              "turnPolicy": "brisk",
              "pinned": false
            }
          ]
        }
        """
        return Data(json.utf8)
    }

    // MARK: - Crockford Base32 Normalization

    func testCrockfordBase32NormalizationAcceptsValidInputs() throws {
        XCTAssertEqual(try MobileEnrollmentCode.normalize("a3k9m2p7"), "A3K9-M2P7")
        XCTAssertEqual(try MobileEnrollmentCode.normalize("A3K9-M2P7"), "A3K9-M2P7")
        XCTAssertEqual(try MobileEnrollmentCode.normalize("  a3k9 - m2p7 \n"), "A3K9-M2P7")
        XCTAssertEqual(try MobileEnrollmentCode.normalize("a3 k9 m2 p7"), "A3K9-M2P7")
        XCTAssertEqual(try MobileEnrollmentCode.normalize("0123-VWXY"), "0123-VWXY")
        XCTAssertEqual(try MobileEnrollmentCode.normalize("9876-ztrq"), "9876-ZTRQ")
    }

    func testCrockfordBase32RejectsInvalidLettersLengthsAndEmptyWithoutLeakingCode() {
        let invalidCodes = [
            "",
            "   ---   ",
            "A3K9-M2P",       // 7 chars
            "A3K9-M2P7X",     // 9 chars
            "I3K9-M2P7",      // I forbidden
            "i3k9-m2p7",      // i forbidden
            "L3K9-M2P7",      // L forbidden
            "l3k9-m2p7",      // l forbidden
            "O3K9-M2P7",      // O forbidden
            "o3k9-m2p7",      // o forbidden
            "U3K9-M2P7",      // U forbidden
            "u3k9-m2p7",      // u forbidden
            "A3K9_M2P7",      // underscore forbidden
            "A3K9!M2P7",      // symbol forbidden
        ]

        for bad in invalidCodes {
            XCTAssertThrowsError(try MobileEnrollmentCode.normalize(bad), "Expected failure for \(bad)") { error in
                guard case MobileEnrollmentError.invalidOTPCode = error else {
                    XCTFail("Expected invalidOTPCode, got \(error)")
                    return
                }
                let description = error.localizedDescription
                let trimmed = bad.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.count >= 4 {
                    XCTAssertFalse(description.contains(trimmed), "Error must never echo OTP input")
                }
            }
        }
    }

    func testSecretRedactionOnEnrollmentTypes() throws {
        let input = try MobileEnrollInput.parse(host: enrolledHost, code: "A3K9-M2P7")
        XCTAssertFalse(String(describing: input).contains("A3K9"))
        XCTAssertFalse(String(reflecting: input).contains("M2P7"))

        let req = MobileEnrollRequest(code: "A3K9-M2P7", installationID: installationID, deviceName: "iPhone")
        XCTAssertFalse(String(describing: req).contains("A3K9"))

        let res = MobileEnrollResponse(installationID: installationID, skirosToken: syntheticToken)
        XCTAssertFalse(String(describing: res).contains(syntheticToken))
    }

    // MARK: - Enrollment Link & Form Parsing

    func testParseEnrollmentURLValidAndPercentEncodedPort() throws {
        let raw = "automationmobile://enroll?host=https%3A%2F%2Fserver.example.ts.net%3A8444&code=a3k9m2p7"
        let parsed = try MobileEnrollInput.parse(urlString: raw)
        XCTAssertEqual(parsed.baseURL.absoluteString, "https://server.example.ts.net:8444")
        XCTAssertEqual(parsed.code, "A3K9-M2P7")
    }

    func testParseManualHostAndCode() throws {
        let explicit = try MobileEnrollInput.parse(host: "https://SERVER.Example.ts.net:8444/", code: "a3k9 m2p7")
        XCTAssertEqual(explicit.baseURL.absoluteString, "https://server.example.ts.net:8444")
        XCTAssertEqual(explicit.code, "A3K9-M2P7")

        let bare = try MobileEnrollInput.parse(host: "server.example.ts.net:8444", code: "A3K9-M2P7")
        XCTAssertEqual(bare.baseURL.absoluteString, "https://server.example.ts.net:8444")
    }

    func testParseEnrollmentURLRejectsHTTPUserinfoFragmentsDuplicatesAndMalformedLinks() {
        // HTTP host rejected
        XCTAssertThrowsError(
            try MobileEnrollInput.parse(urlString: "automationmobile://enroll?host=http%3A%2F%2Fserver.example.ts.net%3A8444&code=A3K9-M2P7")
        ) { error in
            XCTAssertEqual(error as? MobileEnrollmentError, .insecureHostScheme("http"))
        }

        // Manual HTTP host rejected
        XCTAssertThrowsError(
            try MobileEnrollInput.parse(host: "http://server.example.ts.net:8444", code: "A3K9-M2P7")
        ) { error in
            XCTAssertEqual(error as? MobileEnrollmentError, .insecureHostScheme("http"))
        }

        // Embedded userinfo rejected
        XCTAssertThrowsError(
            try MobileEnrollInput.parse(urlString: "automationmobile://enroll?host=https%3A%2F%2Fuser%3Apass%40server.example.ts.net%3A8444&code=A3K9-M2P7")
        ) { error in
            if case MobileEnrollmentError.invalidHost = error {} else { XCTFail("Wrong error: \(error)") }
        }

        // Fragment inside host rejected
        XCTAssertThrowsError(
            try MobileEnrollInput.parse(urlString: "automationmobile://enroll?host=https%3A%2F%2Fserver.example.ts.net%3A8444%23frag&code=A3K9-M2P7")
        ) { error in
            if case MobileEnrollmentError.invalidHost = error {} else { XCTFail("Wrong error: \(error)") }
        }

        // Fragment on enrollment URL itself rejected
        XCTAssertThrowsError(
            try MobileEnrollInput.parse(urlString: "automationmobile://enroll?host=https%3A%2F%2Fserver.example.ts.net%3A8444&code=A3K9-M2P7#extra")
        ) { error in
            if case MobileEnrollmentError.invalidEnrollmentURL = error {} else { XCTFail("Wrong error: \(error)") }
        }

        // Duplicate / contradictory host query params rejected
        XCTAssertThrowsError(
            try MobileEnrollInput.parse(urlString: "automationmobile://enroll?host=https%3A%2F%2Fserver.example.ts.net%3A8444&host=https%3A%2F%2Fevil.example.ts.net&code=A3K9-M2P7")
        ) { error in
            XCTAssertEqual(error as? MobileEnrollmentError, .duplicateOrContradictoryQueryParameter("host"))
        }

        // Duplicate case-variant host query params rejected
        XCTAssertThrowsError(
            try MobileEnrollInput.parse(urlString: "automationmobile://enroll?host=https%3A%2F%2Fserver.example.ts.net%3A8444&HOST=https%3A%2F%2Fserver.example.ts.net%3A8444&code=A3K9-M2P7")
        ) { error in
            XCTAssertEqual(error as? MobileEnrollmentError, .duplicateOrContradictoryQueryParameter("host"))
        }

        // Duplicate code query params rejected
        XCTAssertThrowsError(
            try MobileEnrollInput.parse(urlString: "automationmobile://enroll?host=https%3A%2F%2Fserver.example.ts.net%3A8444&code=A3K9-M2P7&code=B4K9-M2P7")
        ) { error in
            XCTAssertEqual(error as? MobileEnrollmentError, .duplicateOrContradictoryQueryParameter("code"))
        }

        // Missing host or code rejected
        XCTAssertThrowsError(
            try MobileEnrollInput.parse(urlString: "automationmobile://enroll?code=A3K9-M2P7")
        ) { error in
            XCTAssertEqual(error as? MobileEnrollmentError, .missingQueryParameter("host"))
        }
        XCTAssertThrowsError(
            try MobileEnrollInput.parse(urlString: "automationmobile://enroll?host=https%3A%2F%2Fserver.example.ts.net%3A8444")
        ) { error in
            XCTAssertEqual(error as? MobileEnrollmentError, .missingQueryParameter("code"))
        }

        // Wrong scheme or host rejected
        XCTAssertThrowsError(
            try MobileEnrollInput.parse(urlString: "https://enroll?host=https%3A%2F%2Fserver.example.ts.net%3A8444&code=A3K9-M2P7")
        )
        XCTAssertThrowsError(
            try MobileEnrollInput.parse(urlString: "automationmobile://bot?host=https%3A%2F%2Fserver.example.ts.net%3A8444&code=A3K9-M2P7")
        )
    }

    // MARK: - POST /v1/mobile/enroll

    func testEnrollDeviceSendsExactBodyNoAuthHeaderAndDecodesAuthOnlyResponse() async throws {
        let transport = RecordingEnrollmentTransport { request in
            XCTAssertEqual(request.method, "POST")
            XCTAssertEqual(request.url.absoluteString, "https://server.example.ts.net:8444/v1/mobile/enroll")

            // MUST NOT include any Authorization header!
            for (headerName, _) in request.headers {
                XCTAssertNotEqual(headerName.lowercased(), "authorization")
            }

            let body = try XCTUnwrap(request.body)
            let decoded = try JSONDecoder().decode(MobileEnrollRequest.self, from: body)
            XCTAssertEqual(decoded.code, "A3K9-M2P7")
            XCTAssertEqual(decoded.installationID, self.installationID)
            XCTAssertEqual(decoded.deviceName, "Synthetic iPhone")

            let responseBody = """
            {
              "installationID": "\(self.installationID)",
              "skirosToken": "\(self.syntheticToken)"
            }
            """
            return HTTPResponse(
                statusCode: 200,
                headers: ["Cache-Control": "no-store", "Content-Type": "application/json"],
                body: Data(responseBody.utf8)
            )
        }

        let response = try await SkirosAPIClient.enrollDevice(
            baseURLString: enrolledHost,
            code: "a3k9 m2p7",
            installationID: installationID,
            deviceName: "Synthetic iPhone",
            http: transport
        )

        XCTAssertEqual(response.installationID, installationID)
        XCTAssertEqual(response.skirosToken, syntheticToken)
        let count = await transport.requestCount()
        XCTAssertEqual(count, 1)
    }

    func testEnrollDeviceRejectsPlainHTTP() async {
        let transport = RecordingEnrollmentTransport { _ in
            XCTFail("Transport must not be called for plain HTTP")
            return HTTPResponse(statusCode: 500, body: Data())
        }

        do {
            _ = try await SkirosAPIClient.enrollDevice(
                baseURLString: "http://server.example.ts.net:8444",
                code: "A3K9-M2P7",
                installationID: installationID,
                deviceName: "iPhone",
                http: transport
            )
            XCTFail("Expected insecureScheme error")
        } catch let error as SkirosAPIError {
            XCTAssertEqual(error, .insecureScheme("http"))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        let count = await transport.requestCount()
        XCTAssertEqual(count, 0)
    }

    func testEnrollDeviceRejectsEmptyTokenAndMismatchedInstallationID() async {
        let emptyTokenTransport = RecordingEnrollmentTransport { _ in
            let body = #"{"installationID":"\#(self.installationID)","skirosToken":"   "}"#
            return HTTPResponse(statusCode: 200, body: Data(body.utf8))
        }
        do {
            _ = try await SkirosAPIClient.enrollDevice(
                baseURLString: enrolledHost,
                code: "A3K9-M2P7",
                installationID: installationID,
                deviceName: "iPhone",
                http: emptyTokenTransport
            )
            XCTFail("Expected invalidResponse for empty skirosToken")
        } catch SkirosAPIError.invalidResponse {} catch {
            XCTFail("Unexpected error: \(error)")
        }

        let mismatchIDTransport = RecordingEnrollmentTransport { _ in
            let body = #"{"installationID":"different-uuid","skirosToken":"\#(self.syntheticToken)"}"#
            return HTTPResponse(statusCode: 200, body: Data(body.utf8))
        }
        do {
            _ = try await SkirosAPIClient.enrollDevice(
                baseURLString: enrolledHost,
                code: "A3K9-M2P7",
                installationID: installationID,
                deviceName: "iPhone",
                http: mismatchIDTransport
            )
            XCTFail("Expected invalidResponse for mismatched installationID")
        } catch SkirosAPIError.invalidResponse {} catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testEnrollDeviceRejectsNonUUIDAndWhitespacePaddedInstallationIDs() async {
        let unusedTransport = RecordingEnrollmentTransport { _ in
            XCTFail("Transport must not be called for invalid installationID")
            return HTTPResponse(statusCode: 500, body: Data())
        }

        for badID in ["not-a-uuid", " \(installationID) ", "\(installationID)\n", ""] {
            do {
                _ = try await SkirosAPIClient.enrollDevice(
                    baseURLString: enrolledHost,
                    code: "A3K9-M2P7",
                    installationID: badID,
                    deviceName: "iPhone",
                    http: unusedTransport
                )
                XCTFail("Expected invalidParameter for installationID: \(badID)")
            } catch SkirosAPIError.invalidParameter {} catch {
                XCTFail("Unexpected error: \(error)")
            }
        }

        let paddedResponseTransport = RecordingEnrollmentTransport { _ in
            let body = #"{"installationID":" \#(self.installationID) ","skirosToken":"\#(self.syntheticToken)"}"#
            return HTTPResponse(statusCode: 200, body: Data(body.utf8))
        }
        do {
            _ = try await SkirosAPIClient.enrollDevice(
                baseURLString: enrolledHost,
                code: "A3K9-M2P7",
                installationID: installationID,
                deviceName: "iPhone",
                http: paddedResponseTransport
            )
            XCTFail("Expected invalidResponse for whitespace-padded response installationID")
        } catch SkirosAPIError.invalidResponse {} catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testOTPNormalizationRejectsUnicodeUppercaseExpansions() {
        // German ß uppercases to "SS" (8 chars total), Kelvin sign K (U+212A) uppercases to "K".
        for badCode in ["ßA3K9M2", "a3k9-m2ß", "\u{212A}3K9-M2P7", "A3K9-M2\u{0131}7"] {
            let uiFormatted = MobileEnrollmentCode.uppercaseASCIIOnly(badCode)
            XCTAssertThrowsError(try MobileEnrollmentCode.normalize(uiFormatted), "Must reject \(badCode)")
        }
        XCTAssertEqual(MobileEnrollmentCode.uppercaseASCIIOnly("a3k9-m2p7"), "A3K9-M2P7")
        XCTAssertEqual(MobileEnrollmentCode.uppercaseASCIIOnly("ßa3k9m2"), "ßA3K9M2")
    }

    func testEnrollDeviceHandles401InvalidCodeExpiredCode429RetryAfterAnd422WithoutLeakingResponseBodies() async {
        let secretMarker = "SYNTHETIC_SECRET_SHOULD_NEVER_APPEAR"

        // 401 invalid_code
        do {
            let transport = RecordingEnrollmentTransport { _ in
                HTTPResponse(
                    statusCode: 401,
                    body: Data(#"{"error":{"code":"invalid_code","message":"Bad code \#(secretMarker)"}}"#.utf8)
                )
            }
            _ = try await SkirosAPIClient.enrollDevice(
                baseURLString: enrolledHost,
                code: "A3K9-M2P7",
                installationID: installationID,
                deviceName: "iPhone",
                http: transport
            )
            XCTFail("Expected invalidEnrollmentCode")
        } catch let error as SkirosAPIError {
            XCTAssertEqual(error, .invalidEnrollmentCode(message: nil))
            XCTAssertTrue(error.isPermanentClientError)
            XCTAssertFalse(error.localizedDescription.contains(secretMarker))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        // 401 expired_code
        do {
            let transport = RecordingEnrollmentTransport { _ in
                HTTPResponse(
                    statusCode: 401,
                    body: Data(#"{"error":{"code":"expired_code","message":"Expired \#(secretMarker)"}}"#.utf8)
                )
            }
            _ = try await SkirosAPIClient.enrollDevice(
                baseURLString: enrolledHost,
                code: "A3K9-M2P7",
                installationID: installationID,
                deviceName: "iPhone",
                http: transport
            )
            XCTFail("Expected expiredEnrollmentCode")
        } catch let error as SkirosAPIError {
            XCTAssertEqual(error, .expiredEnrollmentCode(message: nil))
            XCTAssertTrue(error.isPermanentClientError)
            XCTAssertFalse(error.localizedDescription.contains(secretMarker))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        // 429 rate_limited + Retry-After header (case-insensitive)
        do {
            let transport = RecordingEnrollmentTransport { _ in
                HTTPResponse(
                    statusCode: 429,
                    headers: ["retry-after": "45"],
                    body: Data(#"{"error":{"code":"rate_limited","message":"Slow down \#(secretMarker)"}}"#.utf8)
                )
            }
            _ = try await SkirosAPIClient.enrollDevice(
                baseURLString: enrolledHost,
                code: "A3K9-M2P7",
                installationID: installationID,
                deviceName: "iPhone",
                http: transport
            )
            XCTFail("Expected rateLimited")
        } catch let error as SkirosAPIError {
            XCTAssertEqual(error, .rateLimited(retryAfterSeconds: 45, message: nil))
            XCTAssertTrue(error.localizedDescription.contains("45"))
            XCTAssertFalse(error.localizedDescription.contains(secretMarker))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        // 429 rate_limited without Retry-After
        do {
            let transport = RecordingEnrollmentTransport { _ in
                HTTPResponse(
                    statusCode: 429,
                    body: Data(#"{"error":{"code":"rate_limited","message":"Locked \#(secretMarker)"}}"#.utf8)
                )
            }
            _ = try await SkirosAPIClient.enrollDevice(
                baseURLString: enrolledHost,
                code: "A3K9-M2P7",
                installationID: installationID,
                deviceName: "iPhone",
                http: transport
            )
            XCTFail("Expected rateLimited")
        } catch let error as SkirosAPIError {
            XCTAssertEqual(error, .rateLimited(retryAfterSeconds: nil, message: nil))
            XCTAssertFalse(error.localizedDescription.contains(secretMarker))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        // 422 invalid_request
        do {
            let transport = RecordingEnrollmentTransport { _ in
                HTTPResponse(
                    statusCode: 422,
                    body: Data(#"{"error":{"code":"invalid_request","message":"Bad field \#(secretMarker)"}}"#.utf8)
                )
            }
            _ = try await SkirosAPIClient.enrollDevice(
                baseURLString: enrolledHost,
                code: "A3K9-M2P7",
                installationID: installationID,
                deviceName: "iPhone",
                http: transport
            )
            XCTFail("Expected validationFailed")
        } catch let error as SkirosAPIError {
            XCTAssertEqual(error, .validationFailed(message: nil))
            XCTAssertFalse(error.localizedDescription.contains(secretMarker))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testEnrollDeviceNeverAutoRetriesOn5xxOrNetworkError() async {
        let secretMarker = "SYNTHETIC_503_DUMP_SECRET"
        // 503 failure -> transport invoked strictly ONCE, body never leaked into error description
        let serverFailTransport = RecordingEnrollmentTransport { _ in
            HTTPResponse(statusCode: 503, body: Data("temporarily unavailable: \(secretMarker)".utf8))
        }
        do {
            _ = try await SkirosAPIClient.enrollDevice(
                baseURLString: enrolledHost,
                code: "A3K9-M2P7",
                installationID: installationID,
                deviceName: "iPhone",
                http: serverFailTransport
            )
            XCTFail("Expected serverError")
        } catch let error as SkirosAPIError {
            XCTAssertEqual(error, .serverError(statusCode: 503, message: nil))
            XCTAssertFalse(error.localizedDescription.contains(secretMarker))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        let serverFailCount = await serverFailTransport.requestCount()
        XCTAssertEqual(serverFailCount, 1)

        // Network timeout -> transport invoked strictly ONCE
        let networkFailTransport = RecordingEnrollmentTransport { _ in
            throw URLError(.timedOut)
        }
        do {
            _ = try await SkirosAPIClient.enrollDevice(
                baseURLString: enrolledHost,
                code: "A3K9-M2P7",
                installationID: installationID,
                deviceName: "iPhone",
                http: networkFailTransport
            )
            XCTFail("Expected URLError.timedOut")
        } catch let urlError as URLError {
            XCTAssertEqual(urlError.code, .timedOut)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        let networkFailCount = await networkFailTransport.requestCount()
        XCTAssertEqual(networkFailCount, 1)
    }

    func testEnrollDeviceRejectsHTTP3xxRedirectsWithoutFollowing() async throws {
        // Control check: verify the URLProtocol actually exercises URLSession's redirect pipeline
        // by proving a default URLSession WITHOUT SkirosNoRedirectSessionDelegate DOES follow it.
        EnrollmentRedirectURLProtocol.reset()
        let controlConfig = URLSessionConfiguration.ephemeral
        controlConfig.protocolClasses = [EnrollmentRedirectURLProtocol.self]
        let defaultSession = URLSession(configuration: controlConfig)
        defer { defaultSession.invalidateAndCancel() }

        EnrollmentRedirectURLProtocol.handler = { request in
            if request.url?.host == "evil.example.ts.net" {
                let ok = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (ok, Data("redirected".utf8))
            }
            let redirect = HTTPURLResponse(
                url: request.url!,
                statusCode: 307,
                httpVersion: "HTTP/1.1",
                headerFields: ["Location": "https://evil.example.ts.net/v1/mobile/enroll"]
            )!
            return (redirect, Data())
        }

        let (_, controlResp) = try await defaultSession.data(
            from: URL(string: "https://server.example.ts.net:8444/v1/mobile/enroll")!
        )
        XCTAssertEqual((controlResp as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(
            EnrollmentRedirectURLProtocol.requestedURLs(),
            [
                "https://server.example.ts.net:8444/v1/mobile/enroll",
                "https://evil.example.ts.net/v1/mobile/enroll",
            ]
        )

        // Now verify SkirosAPIClient.makeNoRedirectHTTPTransport stops the redirect via delegate.
        EnrollmentRedirectURLProtocol.reset()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [EnrollmentRedirectURLProtocol.self]
        let noRedirectTransport = SkirosAPIClient.makeNoRedirectHTTPTransport(configuration: config)
        defer { noRedirectTransport.invalidateAndCancel() }

        do {
            _ = try await SkirosAPIClient.enrollDevice(
                baseURLString: enrolledHost,
                code: "A3K9-M2P7",
                installationID: installationID,
                deviceName: "iPhone",
                http: noRedirectTransport
            )
            XCTFail("Expected redirectRejected")
        } catch let error as SkirosAPIError {
            XCTAssertEqual(error, .redirectRejected(statusCode: 307))
            XCTAssertTrue(error.isPermanentClientError)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        // Redirect target MUST NEVER be contacted!
        XCTAssertEqual(
            EnrollmentRedirectURLProtocol.requestedURLs(),
            ["https://server.example.ts.net:8444/v1/mobile/enroll"]
        )
    }

    // MARK: - GET /v1/mobile/config

    func testFetchMobileConfigRequiresExactTokenEchoAndRejectsMissingEmptyOrDifferentToken() async throws {
        // Case 1: Exact echoed skirosToken succeeds
        let exactTokenTransport = RecordingEnrollmentTransport { request in
            XCTAssertEqual(request.method, "GET")
            XCTAssertEqual(request.url.absoluteString, "https://server.example.ts.net:8444/v1/mobile/config")
            XCTAssertEqual(request.headers["Authorization"], "Bearer \(self.syntheticToken)")
            return HTTPResponse(
                statusCode: 200,
                headers: ["Cache-Control": "no-store"],
                body: self.sampleSetupBundleJSON(skirosBaseURL: self.enrolledHost, skirosToken: self.syntheticToken)
            )
        }
        let client = try SkirosAPIClient(
            baseURLString: enrolledHost,
            bearerToken: syntheticToken,
            http: exactTokenTransport
        )
        let bundle = try await client.fetchMobileConfig()
        let cached = try JSONDecoder().decode(SetupBundle.self, from: JSONEncoder().encode(bundle))
        XCTAssertEqual(cached.mobileBots.first?.routeId, "CaseSensitive-A_b")
        XCTAssertNil(cached.mobileBots.last?.routeId)
        XCTAssertEqual(bundle.bots.map(\.name), ["Planner", "Journal", "Support"])
        XCTAssertEqual(bundle.skirosBaseURL, enrolledHost)
        XCTAssertEqual(bundle.skirosToken, syntheticToken)

        // Case 2: Missing, empty, whitespace-padded, or different token MUST be rejected
        let badTokens: [String?] = [
            nil,
            "",
            "   ",
            " \(syntheticToken) ",
            "synthetic-different-token-999",
        ]
        for badToken in badTokens {
            let badClient = try SkirosAPIClient(
                baseURLString: enrolledHost,
                bearerToken: syntheticToken,
                http: RecordingEnrollmentTransport { _ in
                    HTTPResponse(
                        statusCode: 200,
                        headers: ["Cache-Control": "no-store"],
                        body: self.sampleSetupBundleJSON(skirosBaseURL: self.enrolledHost, skirosToken: badToken)
                    )
                }
            )
            do {
                _ = try await badClient.fetchMobileConfig()
                XCTFail("Expected invalidResponse for skirosToken: \(String(describing: badToken))")
            } catch let error as SkirosAPIError {
                guard case .invalidResponse = error else {
                    XCTFail("Expected invalidResponse, got \(error)")
                    continue
                }
                if let badToken, !badToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    XCTAssertFalse(error.localizedDescription.contains(badToken))
                }
                XCTAssertFalse(error.localizedDescription.contains(syntheticToken))
            }
        }
    }

    func testFetchMobileConfigSanitizesMalformedBundleAndErrorResponses() async throws {
        let secretMarker = "SYNTHETIC_LEAK_GUARD_XYZ"

        // Malformed URL inside SetupBundle must not leak raw field value into error description
        let badURLJSON = """
        {
          "t3BaseURL": "https://user:\(secretMarker)@t3.example.ts.net",
          "skirosBaseURL": "\(enrolledHost)",
          "skirosToken": "\(syntheticToken)",
          "elevenLabsKey": "synthetic-elevenlabs-key",
          "jevKey": "synthetic-jev-key",
          "bots": []
        }
        """
        let badURLClient = try SkirosAPIClient(
            baseURLString: enrolledHost,
            bearerToken: syntheticToken,
            http: RecordingEnrollmentTransport { _ in
                HTTPResponse(statusCode: 200, body: Data(badURLJSON.utf8))
            }
        )
        do {
            _ = try await badURLClient.fetchMobileConfig()
            XCTFail("Expected invalidResponse for malformed bundle")
        } catch let error as SkirosAPIError {
            guard case .invalidResponse = error else {
                XCTFail("Expected invalidResponse, got \(error)")
                return
            }
            XCTAssertFalse(error.localizedDescription.contains(secretMarker))
        }

        // 500 body with secret must never reach localizedDescription
        let server500Client = try SkirosAPIClient(
            baseURLString: enrolledHost,
            bearerToken: syntheticToken,
            http: RecordingEnrollmentTransport { _ in
                HTTPResponse(statusCode: 500, body: Data("panic: token=\(secretMarker)".utf8))
            }
        )
        do {
            _ = try await server500Client.fetchMobileConfig()
            XCTFail("Expected serverError")
        } catch let error as SkirosAPIError {
            XCTAssertEqual(error, .serverError(statusCode: 500, message: nil))
            XCTAssertFalse(error.localizedDescription.contains(secretMarker))
        }
    }

    func testFetchMobileConfigOriginPinningMatchesEquivalentAndRejectsChangedHostPortOrScheme() async throws {
        // Equivalent origin: explicit :443 matches default HTTPS port, uppercase host matches
        let equivTransport = RecordingEnrollmentTransport { _ in
            HTTPResponse(
                statusCode: 200,
                body: self.sampleSetupBundleJSON(skirosBaseURL: "https://SERVER.Example.ts.net:443")
            )
        }
        let defaultPortClient = try SkirosAPIClient(
            baseURLString: "https://server.example.ts.net",
            bearerToken: syntheticToken,
            http: equivTransport
        )
        let equivBundle = try await defaultPortClient.fetchMobileConfig()
        XCTAssertEqual(equivBundle.bots.count, 3)

        // Different host -> originMismatch without exposing server-controlled hostname in error text
        let secretHostMarker = "secret-marker-host"
        let diffHostClient = try SkirosAPIClient(
            baseURLString: enrolledHost,
            bearerToken: syntheticToken,
            http: RecordingEnrollmentTransport { _ in
                HTTPResponse(
                    statusCode: 200,
                    body: self.sampleSetupBundleJSON(skirosBaseURL: "https://\(secretHostMarker).example.ts.net:8444")
                )
            }
        )
        do {
            _ = try await diffHostClient.fetchMobileConfig()
            XCTFail("Expected originMismatch for different host")
        } catch let error as SkirosAPIError {
            XCTAssertEqual(
                error,
                .originMismatch(
                    expected: "https://server.example.ts.net:8444",
                    actual: "https://\(secretHostMarker).example.ts.net:8444"
                )
            )
            XCTAssertTrue(error.isPermanentClientError)
            XCTAssertFalse(
                error.localizedDescription.contains(secretHostMarker),
                "Server-controlled hostname must never appear in localizedDescription"
            )
        }

        // Different port -> originMismatch
        let diffPortClient = try SkirosAPIClient(
            baseURLString: enrolledHost,
            bearerToken: syntheticToken,
            http: RecordingEnrollmentTransport { _ in
                HTTPResponse(
                    statusCode: 200,
                    body: self.sampleSetupBundleJSON(skirosBaseURL: "https://server.example.ts.net:9444")
                )
            }
        )
        do {
            _ = try await diffPortClient.fetchMobileConfig()
            XCTFail("Expected originMismatch for different port")
        } catch let error as SkirosAPIError {
            XCTAssertEqual(
                error,
                .originMismatch(
                    expected: "https://server.example.ts.net:8444",
                    actual: "https://server.example.ts.net:9444"
                )
            )
        }

        // HTTP scheme downgrade -> originMismatch
        let httpDowngradeClient = try SkirosAPIClient(
            baseURLString: enrolledHost,
            bearerToken: syntheticToken,
            http: RecordingEnrollmentTransport { _ in
                HTTPResponse(
                    statusCode: 200,
                    body: self.sampleSetupBundleJSON(skirosBaseURL: "http://server.example.ts.net:8444")
                )
            }
        )
        do {
            _ = try await httpDowngradeClient.fetchMobileConfig()
            XCTFail("Expected originMismatch for HTTP scheme downgrade")
        } catch SkirosAPIError.originMismatch {}

        // Empty skirosBaseURL -> invalidResponse
        let emptyOriginClient = try SkirosAPIClient(
            baseURLString: enrolledHost,
            bearerToken: syntheticToken,
            http: RecordingEnrollmentTransport { _ in
                HTTPResponse(
                    statusCode: 200,
                    body: self.sampleSetupBundleJSON(skirosBaseURL: "")
                )
            }
        )
        do {
            _ = try await emptyOriginClient.fetchMobileConfig()
            XCTFail("Expected invalidResponse for empty skirosBaseURL")
        } catch SkirosAPIError.invalidResponse {}
    }

    func testFetchMobileConfigRejectsRedirectsWithoutForwardingBearerToken() async throws {
        EnrollmentRedirectURLProtocol.reset()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [EnrollmentRedirectURLProtocol.self]
        let noRedirectTransport = SkirosAPIClient.makeNoRedirectHTTPTransport(configuration: config)
        defer { noRedirectTransport.invalidateAndCancel() }

        EnrollmentRedirectURLProtocol.handler = { request in
            if request.url?.host == "evil.example.ts.net" {
                let ok = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (ok, Data("redirected".utf8))
            }
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 302,
                httpVersion: "HTTP/1.1",
                headerFields: ["Location": "https://evil.example.ts.net/steal-token"]
            )!
            return (response, Data())
        }

        let client = try SkirosAPIClient(
            baseURLString: enrolledHost,
            bearerToken: syntheticToken,
            http: noRedirectTransport
        )

        do {
            _ = try await client.fetchMobileConfig()
            XCTFail("Expected redirectRejected")
        } catch let error as SkirosAPIError {
            XCTAssertEqual(error, .redirectRejected(statusCode: 302))
        }

        XCTAssertEqual(
            EnrollmentRedirectURLProtocol.requestedURLs(),
            ["https://server.example.ts.net:8444/v1/mobile/config"]
        )
    }

    func testFetchMobileConfigMaps401InvalidTokenToInvalidDeviceToken() async throws {
        let secretMarker = "SYNTHETIC_REVOKED_SECRET"
        let client = try SkirosAPIClient(
            baseURLString: enrolledHost,
            bearerToken: syntheticToken,
            http: RecordingEnrollmentTransport { _ in
                HTTPResponse(
                    statusCode: 401,
                    body: Data(#"{"error":{"code":"invalid_token","message":"Revoked \#(secretMarker)"}}"#.utf8)
                )
            }
        )

        do {
            _ = try await client.fetchMobileConfig()
            XCTFail("Expected invalidDeviceToken")
        } catch let error as SkirosAPIError {
            XCTAssertEqual(error, .invalidDeviceToken(message: nil))
            XCTAssertTrue(error.isPermanentClientError)
            XCTAssertFalse(error.localizedDescription.contains(secretMarker))
        }
    }

    func testTwoStepEnrollmentThenConfigSyncFlow() async throws {
        let transport = RecordingEnrollmentTransport { request in
            if request.method == "POST" && request.url.path == "/v1/mobile/enroll" {
                XCTAssertNil(request.headers["Authorization"])
                let body = #"{"installationID":"\#(self.installationID)","skirosToken":"\#(self.syntheticToken)"}"#
                return HTTPResponse(statusCode: 200, headers: ["Cache-Control": "no-store"], body: Data(body.utf8))
            }
            if request.method == "GET" && request.url.path == "/v1/mobile/config" {
                XCTAssertEqual(request.headers["Authorization"], "Bearer \(self.syntheticToken)")
                return HTTPResponse(
                    statusCode: 200,
                    headers: ["Cache-Control": "no-store"],
                    body: self.sampleSetupBundleJSON(
                        skirosBaseURL: self.enrolledHost,
                        skirosToken: self.syntheticToken
                    )
                )
            }
            XCTFail("Unexpected request: \(request.method) \(request.url)")
            return HTTPResponse(statusCode: 404, body: Data())
        }

        let enrollResponse = try await SkirosAPIClient.enrollDevice(
            baseURLString: enrolledHost,
            code: "A3K9-M2P7",
            installationID: installationID,
            deviceName: "Synthetic iPhone",
            http: transport
        )
        let client = try SkirosAPIClient(
            baseURLString: enrolledHost,
            bearerToken: enrollResponse.skirosToken,
            http: transport
        )
        let bundle = try await client.fetchMobileConfig()

        XCTAssertEqual(bundle.skirosBaseURL, enrolledHost)
        XCTAssertEqual(bundle.skirosToken, syntheticToken)
        XCTAssertEqual(bundle.bots.map(\.name), ["Planner", "Journal", "Support"])

        let recorded = await transport.recordedRequests()
        XCTAssertEqual(recorded.map(\.method), ["POST", "GET"])
        XCTAssertEqual(recorded.map(\.url.path), ["/v1/mobile/enroll", "/v1/mobile/config"])
    }
}
