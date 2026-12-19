import CryptoKit
import Foundation
import XCTest
@testable import AutomationMobileCore

private actor MockHTTPTransport: HTTPTransport {
    typealias Handler = @Sendable (HTTPRequest) async throws -> HTTPResponse

    private var recorded: [HTTPRequest] = []
    private let handler: Handler

    init(handler: @escaping Handler) {
        self.handler = handler
    }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        recorded.append(request)
        return try await handler(request)
    }

    func requests() -> [HTTPRequest] {
        recorded
    }
}

private final class MutableClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ start: Date) {
        self.current = start
    }

    func now() -> Date {
        lock.withLock { current }
    }

    func advance(by seconds: TimeInterval) {
        lock.withLock { current = current.addingTimeInterval(seconds) }
    }
}

final class T3DPoPAuthTests: XCTestCase {
    private let baseURL = URL(string: "https://example-host.ts.net")!

    private func decodeJWT(_ jwt: String) throws -> (header: [String: Any], payload: [String: Any], signature: Data, signingInput: Data) {
        let parts = jwt.split(separator: ".")
        XCTAssertEqual(parts.count, 3)
        let headerData = try XCTUnwrap(Data(base64URLEncoded: String(parts[0])))
        let payloadData = try XCTUnwrap(Data(base64URLEncoded: String(parts[1])))
        let signatureData = try XCTUnwrap(Data(base64URLEncoded: String(parts[2])))
        let header = try XCTUnwrap(try JSONSerialization.jsonObject(with: headerData) as? [String: Any])
        let payload = try XCTUnwrap(try JSONSerialization.jsonObject(with: payloadData) as? [String: Any])
        let signingInput = Data("\(parts[0]).\(parts[1])".utf8)
        return (header, payload, signatureData, signingInput)
    }

    private func formParams(from data: Data?) -> [String: String] {
        guard let data, let body = String(data: data, encoding: .utf8) else { return [:] }
        var components = URLComponents()
        components.percentEncodedQuery = body.replacingOccurrences(of: "+", with: "%20")
        var result: [String: String] = [:]
        for item in components.queryItems ?? [] {
            result[item.name] = item.value ?? ""
        }
        return result
    }

    func testKeyPairPersistenceSignatureAndThumbprint() throws {
        let keyPair1 = T3DPoPKeyPair()
        let keyPair2 = try T3DPoPKeyPair(rawRepresentation: keyPair1.rawRepresentation)

        XCTAssertEqual(keyPair1.xBase64URL, keyPair2.xBase64URL)
        XCTAssertEqual(keyPair1.yBase64URL, keyPair2.yBase64URL)
        XCTAssertEqual(keyPair1.jwkThumbprint, keyPair2.jwkThumbprint)

        let jwt = try keyPair2.makeProof(
            method: "GET",
            url: URL(string: "wss://example-host.ts.net/ws?foo=bar#frag")!,
            accessToken: "ticket-xyz"
        )
        let decoded = try decodeJWT(jwt)
        XCTAssertEqual(decoded.header["alg"] as? String, "ES256")
        XCTAssertEqual(decoded.header["typ"] as? String, "dpop+jwt")
        XCTAssertEqual(decoded.payload["htm"] as? String, "GET")
        XCTAssertEqual(decoded.payload["htu"] as? String, "https://example-host.ts.net/ws")
        XCTAssertEqual(decoded.payload["ath"] as? String, T3DPoPKeyPair.sha256Base64URL("ticket-xyz"))
        XCTAssertEqual(decoded.signature.count, 64)

        let ecdsaSig = try P256.Signing.ECDSASignature(rawRepresentation: decoded.signature)
        XCTAssertTrue(keyPair1.privateKey.publicKey.isValidSignature(ecdsaSig, for: decoded.signingInput))
    }

    func testPairingExchangeOmitsAthAndStoresCredentials() async throws {
        let store = InMemoryT3AuthStore()
        let clock = MutableClock(Date(timeIntervalSince1970: 1_800_000_000))

        let transport = MockHTTPTransport { req in
            switch req.url.path {
            case "/.well-known/t3/environment":
                let json = """
                {
                  "environmentId": "env-test-123",
                  "label": "Example Mac",
                  "serverVersion": "0.1.16",
                  "orchestrationProtocolVersion": 2,
                  "alwaysOn": true,
                  "capabilities": { "accessTokenRenewal": true, "wsAckWindow": 4 }
                }
                """
                return HTTPResponse(statusCode: 200, body: Data(json.utf8))

            case "/oauth/token":
                let json = """
                {
                  "access_token": "tok-initial-1",
                  "token_type": "DPoP",
                  "expires_in": 3600,
                  "scope": "orchestration:read orchestration:operate"
                }
                """
                return HTTPResponse(statusCode: 200, body: Data(json.utf8))

            case "/api/auth/session":
                let json = """
                {
                  "authenticated": true,
                  "sessionId": "sess-test-1",
                  "sessionMethod": "dpop-access-token"
                }
                """
                return HTTPResponse(statusCode: 200, body: Data(json.utf8))

            default:
                return HTTPResponse(statusCode: 404, body: Data())
            }
        }

        let auth = T3DPoPAuth(http: transport, store: store, now: { clock.now() })
        let creds = try await auth.pair(baseURL: baseURL, pairingCode: "pair-secret-01", clientLabel: "Test Phone")

        XCTAssertEqual(creds.environmentId, "env-test-123")
        XCTAssertEqual(creds.environmentLabel, "Example Mac")
        XCTAssertEqual(creds.accessToken, "tok-initial-1")
        XCTAssertEqual(creds.sessionId, "sess-test-1")
        XCTAssertEqual(creds.expiresAt, Date(timeIntervalSince1970: 1_800_003_600))

        let requests = await transport.requests()
        let tokenReq = try XCTUnwrap(requests.first(where: { $0.url.path == "/oauth/token" }))
        XCTAssertEqual(tokenReq.headers["Content-Type"], "application/x-www-form-urlencoded")

        let params = formParams(from: tokenReq.body)
        XCTAssertEqual(params["grant_type"], "urn:ietf:params:oauth:grant-type:token-exchange")
        XCTAssertEqual(params["subject_token"], "pair-secret-01")
        XCTAssertEqual(params["subject_token_type"], "urn:t3:params:oauth:token-type:environment-bootstrap")
        XCTAssertEqual(params["requested_token_type"], "urn:ietf:params:oauth:token-type:access_token")
        XCTAssertEqual(params["client_label"], "Test Phone")
        XCTAssertEqual(params["client_device_type"], "mobile")
        XCTAssertEqual(params["client_os"], "iOS")

        let dpop = try XCTUnwrap(tokenReq.headers["DPoP"])
        let decoded = try decodeJWT(dpop)
        XCTAssertEqual(decoded.payload["htm"] as? String, "POST")
        XCTAssertEqual(decoded.payload["htu"] as? String, "https://example-host.ts.net/oauth/token")
        XCTAssertNil(decoded.payload["ath"], "Pairing DPoP proof must omit ath")
    }

    func testRenewalOmitsScopeAndAthAndSerializesConcurrentCallersSingleFlight() async throws {
        let store = InMemoryT3AuthStore()
        let clock = MutableClock(Date(timeIntervalSince1970: 1_800_000_000))
        let existingCreds = T3SessionCredentials(
            baseURL: baseURL,
            environmentId: "env-test-123",
            environmentLabel: "Example Mac",
            accessToken: "tok-old-1",
            expiresAt: clock.now().addingTimeInterval(120), // within 300s renewal buffer
            sessionId: "sess-keep-1",
            scope: "orchestration:read orchestration:operate"
        )
        try store.saveCredentials(existingCreds)

        let transport = MockHTTPTransport { req in
            // Introduce small async delay so concurrent tasks overlap in flight.
            try await Task.sleep(nanoseconds: 50_000_000)
            let json = """
            {
              "access_token": "tok-rotated-2",
              "token_type": "DPoP",
              "expires_in": 3600,
              "scope": "orchestration:read orchestration:operate"
            }
            """
            return HTTPResponse(statusCode: 200, body: Data(json.utf8))
        }

        let auth = T3DPoPAuth(http: transport, store: store, now: { clock.now() })

        // Fire 8 concurrent token requests simultaneously.
        let tokens = try await withThrowingTaskGroup(of: String.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    try await auth.validAccessToken()
                }
            }
            var collected: [String] = []
            for try await token in group {
                collected.append(token)
            }
            return collected
        }

        XCTAssertEqual(tokens.count, 8)
        XCTAssertTrue(tokens.allSatisfy { $0 == "tok-rotated-2" })

        let requests = await transport.requests()
        XCTAssertEqual(requests.count, 1, "Single-flight lock must issue exactly one renewal request")

        let renewReq = try XCTUnwrap(requests.first)
        XCTAssertEqual(renewReq.url.path, "/oauth/token")
        XCTAssertEqual(renewReq.headers["Content-Type"], "application/x-www-form-urlencoded")

        let params = formParams(from: renewReq.body)
        XCTAssertEqual(params["grant_type"], "urn:ietf:params:oauth:grant-type:token-exchange")
        XCTAssertEqual(params["subject_token"], "tok-old-1")
        XCTAssertEqual(params["subject_token_type"], "urn:ietf:params:oauth:token-type:access_token")
        XCTAssertEqual(params["requested_token_type"], "urn:ietf:params:oauth:token-type:access_token")
        XCTAssertNil(params["scope"], "WIRE_PROTOCOL.md: renewal MUST omit scope!")

        let dpop = try XCTUnwrap(renewReq.headers["DPoP"])
        let decoded = try decodeJWT(dpop)
        XCTAssertEqual(decoded.payload["htm"] as? String, "POST")
        XCTAssertEqual(decoded.payload["htu"] as? String, "https://example-host.ts.net/oauth/token")
        XCTAssertNil(decoded.payload["ath"], "WIRE_PROTOCOL.md: renewal MUST omit ath!")

        let stored = try XCTUnwrap(try store.loadCredentials())
        XCTAssertEqual(stored.accessToken, "tok-rotated-2")
        XCTAssertEqual(stored.sessionId, "sess-keep-1")
    }

    func testMintWebSocketConnectPlanCreatesTwoDistinctProofsWithExpectedAth() async throws {
        let store = InMemoryT3AuthStore()
        let clock = MutableClock(Date(timeIntervalSince1970: 1_800_000_000))
        try store.saveCredentials(
            T3SessionCredentials(
                baseURL: baseURL,
                environmentId: "env-test-123",
                environmentLabel: "Example Mac",
                accessToken: "tok-live-abc",
                expiresAt: clock.now().addingTimeInterval(3600),
                sessionId: "sess-1"
            )
        )

        let transport = MockHTTPTransport { req in
            XCTAssertEqual(req.url.path, "/api/auth/websocket-ticket/rpc")
            let json = """
            {
              "ticket": "ws-ticket-999",
              "expiresAt": "2026-12-18T20:20:39.590Z"
            }
            """
            return HTTPResponse(statusCode: 200, body: Data(json.utf8))
        }

        let auth = T3DPoPAuth(http: transport, store: store, now: { clock.now() })
        let plan = try await auth.mintWebSocketConnectPlan()

        // Verify Proof #1 (WS Ticket request)
        let ticketRequests = await transport.requests()
        let ticketReq = try XCTUnwrap(ticketRequests.first)
        XCTAssertEqual(ticketReq.headers["Authorization"], "DPoP tok-live-abc")
        let proof1 = try XCTUnwrap(ticketReq.headers["DPoP"])
        let decoded1 = try decodeJWT(proof1)
        XCTAssertEqual(decoded1.payload["htm"] as? String, "POST")
        XCTAssertEqual(decoded1.payload["htu"] as? String, "https://example-host.ts.net/api/auth/websocket-ticket/rpc")
        XCTAssertEqual(decoded1.payload["ath"] as? String, T3DPoPKeyPair.sha256Base64URL("tok-live-abc"))

        // Verify WS URL and Proof #2 (WS Upgrade)
        let components = try XCTUnwrap(URLComponents(url: plan.url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(components.scheme, "wss")
        XCTAssertEqual(components.host, "example-host.ts.net")
        XCTAssertEqual(components.path, "/ws")

        let query = Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(query["orchestrationProtocol"], "2")
        XCTAssertEqual(query["wsTicket"], "ws-ticket-999")
        XCTAssertEqual(query["ackWindow"], "4")
        XCTAssertEqual(query["frameParts"], "1")
        XCTAssertEqual(query["dpop"], plan.upgradeProof)

        let decoded2 = try decodeJWT(plan.upgradeProof)
        XCTAssertEqual(decoded2.payload["htm"] as? String, "GET")
        XCTAssertEqual(decoded2.payload["htu"] as? String, "https://example-host.ts.net/ws")
        XCTAssertEqual(decoded2.payload["ath"] as? String, T3DPoPKeyPair.sha256Base64URL("ws-ticket-999"))
        XCTAssertNotEqual(decoded1.payload["jti"] as? String, decoded2.payload["jti"] as? String)
    }

    func testMintWebSocketConnectPlanHandles401RefreshAnd404FallbackEndpoint() async throws {
        let store = InMemoryT3AuthStore()
        let clock = MutableClock(Date(timeIntervalSince1970: 1_800_000_000))
        try store.saveCredentials(
            T3SessionCredentials(
                baseURL: baseURL,
                environmentId: "env-test-123",
                environmentLabel: "Example Mac",
                accessToken: "tok-stale",
                expiresAt: clock.now().addingTimeInterval(3600),
                sessionId: "sess-1"
            )
        )

        let transport = MockHTTPTransport { req in
            switch req.url.path {
            case "/api/auth/websocket-ticket/rpc":
                if req.headers["Authorization"] == "DPoP tok-stale" {
                    return HTTPResponse(statusCode: 401, body: Data("expired".utf8))
                }
                return HTTPResponse(statusCode: 404, body: Data("not found".utf8))

            case "/oauth/token":
                let json = """
                {
                  "access_token": "tok-fresh",
                  "token_type": "DPoP",
                  "expires_in": 3600
                }
                """
                return HTTPResponse(statusCode: 200, body: Data(json.utf8))

            case "/api/auth/websocket-ticket":
                XCTAssertEqual(req.headers["Authorization"], "DPoP tok-fresh")
                let json = """
                {
                  "ticket": "ws-fallback-ticket"
                }
                """
                return HTTPResponse(statusCode: 200, body: Data(json.utf8))

            default:
                return HTTPResponse(statusCode: 500, body: Data())
            }
        }

        let auth = T3DPoPAuth(http: transport, store: store, now: { clock.now() })
        let plan = try await auth.mintWebSocketConnectPlan()

        XCTAssertEqual(plan.ticket, "ws-fallback-ticket")
        let paths = await transport.requests().map(\.url.path)
        XCTAssertEqual(paths, [
            "/api/auth/websocket-ticket/rpc",
            "/oauth/token",
            "/api/auth/websocket-ticket/rpc",
            "/api/auth/websocket-ticket",
        ])
    }

    func testStaggered401sOnlyTriggerSingleRenewal() async throws {
        let store = InMemoryT3AuthStore()
        let clock = MutableClock(Date(timeIntervalSince1970: 1_800_000_000))
        try store.saveCredentials(
            T3SessionCredentials(
                baseURL: baseURL,
                environmentId: "env-test-123",
                environmentLabel: "Example Mac",
                accessToken: "tok-stale-a",
                expiresAt: clock.now().addingTimeInterval(3600),
                sessionId: "sess-1"
            )
        )

        let transport = MockHTTPTransport { req in
            switch req.url.path {
            case "/api/auth/websocket-ticket/rpc":
                if req.headers["Authorization"] == "DPoP tok-stale-a" {
                    // Stagger the second caller slightly so it hits 401 after the first has already rotated.
                    try await Task.sleep(nanoseconds: 30_000_000)
                    return HTTPResponse(statusCode: 401, body: Data("expired".utf8))
                }
                XCTAssertEqual(req.headers["Authorization"], "DPoP tok-fresh-b")
                return HTTPResponse(statusCode: 200, body: Data(#"{"ticket":"ws-ok"}"#.utf8))

            case "/oauth/token":
                try await Task.sleep(nanoseconds: 20_000_000)
                return HTTPResponse(
                    statusCode: 200,
                    body: Data(#"{"access_token":"tok-fresh-b","token_type":"DPoP","expires_in":3600}"#.utf8)
                )

            default:
                return HTTPResponse(statusCode: 500, body: Data())
            }
        }

        let auth = T3DPoPAuth(http: transport, store: store, now: { clock.now() })

        async let plan1 = auth.mintWebSocketConnectPlan()
        try await Task.sleep(nanoseconds: 10_000_000)
        async let plan2 = auth.mintWebSocketConnectPlan()

        let (p1, p2) = try await (plan1, plan2)
        XCTAssertEqual(p1.ticket, "ws-ok")
        XCTAssertEqual(p2.ticket, "ws-ok")

        let renewalRequests = await transport.requests().filter { $0.url.path == "/oauth/token" }
        XCTAssertEqual(renewalRequests.count, 1, "Staggered 401s on the same rejected token must trigger only one renewal")
    }

    func testDelayed401AfterRePairNeverSendsNewServerTokenToOldServer() async throws {
        let store = InMemoryT3AuthStore()
        let clock = MutableClock(Date(timeIntervalSince1970: 1_800_000_000))
        let serverA = URL(string: "https://server-a.ts.net")!
        let serverB = URL(string: "https://server-b.ts.net")!

        try store.saveCredentials(
            T3SessionCredentials(
                baseURL: serverA,
                environmentId: "env-a",
                environmentLabel: "Server A",
                accessToken: "tok-server-a",
                expiresAt: clock.now().addingTimeInterval(3600),
                sessionId: "sess-a"
            )
        )

        let transport = MockHTTPTransport { req in
            if req.url.host == "server-a.ts.net" && req.url.path == "/api/auth/websocket-ticket/rpc" {
                // Delay 401 long enough for re-pair to server B to complete first.
                try await Task.sleep(nanoseconds: 120_000_000)
                return HTTPResponse(statusCode: 401, body: Data("expired".utf8))
            }
            if req.url.host == "server-b.ts.net" && req.url.path == "/.well-known/t3/environment" {
                let json = #"{"environmentId":"env-b","label":"Server B","serverVersion":"0.1.16","orchestrationProtocolVersion":2}"#
                return HTTPResponse(statusCode: 200, body: Data(json.utf8))
            }
            if req.url.host == "server-b.ts.net" && req.url.path == "/oauth/token" {
                let json = #"{"access_token":"tok-server-b","token_type":"DPoP","expires_in":3600}"#
                return HTTPResponse(statusCode: 200, body: Data(json.utf8))
            }
            if req.url.host == "server-b.ts.net" && req.url.path == "/api/auth/session" {
                return HTTPResponse(statusCode: 200, body: Data(#"{"sessionId":"sess-b"}"#.utf8))
            }
            return HTTPResponse(statusCode: 404, body: Data())
        }

        let auth = T3DPoPAuth(http: transport, store: store, now: { clock.now() })

        let stalePlanTask = Task {
            try await auth.mintWebSocketConnectPlan()
        }

        try await Task.sleep(nanoseconds: 25_000_000)
        let credsB = try await auth.pair(baseURL: serverB, pairingCode: "pair-b")
        XCTAssertEqual(credsB.accessToken, "tok-server-b")

        do {
            _ = try await stalePlanTask.value
            XCTFail("Expected stale plan minting to fail with sessionExpired after re-pair")
        } catch let error as T3AuthError {
            XCTAssertEqual(error, .sessionExpired)
        }

        // Verify server-a NEVER received server-b's token!
        let requestsToA = await transport.requests().filter { $0.url.host == "server-a.ts.net" }
        XCTAssertFalse(
            requestsToA.contains { $0.headers["Authorization"] == "DPoP tok-server-b" },
            "New server's token must NEVER be sent to the old server"
        )
    }

    func testClearSessionDuringInFlightRenewalNeverRestoresClearedCredentials() async throws {
        let store = InMemoryT3AuthStore()
        let clock = MutableClock(Date(timeIntervalSince1970: 1_800_000_000))
        try store.saveCredentials(
            T3SessionCredentials(
                baseURL: baseURL,
                environmentId: "env-test-123",
                environmentLabel: "Example Mac",
                accessToken: "tok-expiring",
                expiresAt: clock.now().addingTimeInterval(60),
                sessionId: "sess-1"
            )
        )

        let transport = MockHTTPTransport { _ in
            try await Task.sleep(nanoseconds: 100_000_000)
            return HTTPResponse(
                statusCode: 200,
                body: Data(#"{"access_token":"tok-resurrected","token_type":"DPoP","expires_in":3600}"#.utf8)
            )
        }

        let auth = T3DPoPAuth(http: transport, store: store, now: { clock.now() })

        let renewTask = Task {
            try await auth.validAccessToken()
        }

        try await Task.sleep(nanoseconds: 20_000_000)
        try await auth.clearSession()

        do {
            _ = try await renewTask.value
            XCTFail("Expected renewal to fail after clearSession()")
        } catch {
            // Expected sessionExpired or CancellationError.
        }

        let cachedAfter = try await auth.currentCredentials()
        let storedAfter = try store.loadCredentials()
        XCTAssertNil(cachedAfter, "Cleared session must stay nil in cache")
        XCTAssertNil(storedAfter, "Cleared session must stay nil in store")
    }

    func testVerifyPairedEnvironmentDetectsMismatch() async throws {
        let store = InMemoryT3AuthStore()
        try store.saveCredentials(
            T3SessionCredentials(
                baseURL: baseURL,
                environmentId: "env-expected",
                environmentLabel: "Example Mac",
                accessToken: "tok-1",
                expiresAt: Date().addingTimeInterval(3600)
            )
        )
        let transport = MockHTTPTransport { _ in
            let json = #"{"environmentId":"env-different","label":"Other Mac","serverVersion":"0.1.16","orchestrationProtocolVersion":2}"#
            return HTTPResponse(statusCode: 200, body: Data(json.utf8))
        }
        let auth = T3DPoPAuth(http: transport, store: store)

        do {
            _ = try await auth.verifyPairedEnvironment()
            XCTFail("Expected environmentMismatch error")
        } catch let error as T3AuthError {
            XCTAssertEqual(error, .environmentMismatch(expected: "env-expected", actual: "env-different"))
        }
    }

    func testStoreSaveFailureDoesNotPublishUnpersistedCredentialsToCache() async throws {
        struct SaveFailureError: Error {}
        final class FailingSaveStore: T3AuthStore, @unchecked Sendable {
            private let lock = NSLock()
            private var keyData: Data?
            private var credentials: T3SessionCredentials?
            var failOnSave = false

            init(credentials: T3SessionCredentials) {
                self.credentials = credentials
            }

            func loadKeyData() throws -> Data? { lock.withLock { keyData } }
            func saveKeyData(_ data: Data) throws { lock.withLock { keyData = data } }
            func loadCredentials() throws -> T3SessionCredentials? { lock.withLock { credentials } }
            func saveCredentials(_ credentials: T3SessionCredentials) throws {
                if lock.withLock({ failOnSave }) { throw SaveFailureError() }
                lock.withLock { self.credentials = credentials }
            }
            func clearCredentials() throws { lock.withLock { credentials = nil } }
        }

        let clock = MutableClock(Date(timeIntervalSince1970: 1_800_000_000))
        let original = T3SessionCredentials(
            baseURL: baseURL,
            environmentId: "env-1",
            environmentLabel: "Example Mac",
            accessToken: "tok-original",
            expiresAt: clock.now().addingTimeInterval(30)
        )
        let store = FailingSaveStore(credentials: original)
        store.failOnSave = true

        let transport = MockHTTPTransport { _ in
            HTTPResponse(
                statusCode: 200,
                body: Data(#"{"access_token":"tok-unpersisted","token_type":"DPoP","expires_in":3600}"#.utf8)
            )
        }
        let auth = T3DPoPAuth(http: transport, store: store, now: { clock.now() })

        do {
            _ = try await auth.validAccessToken()
            XCTFail("Expected SaveFailureError")
        } catch is SaveFailureError {
            // Expected
        }

        let cached = try await auth.currentCredentials()
        XCTAssertEqual(cached?.accessToken, "tok-original", "Failed Keychain save must not publish divergent in-memory token")
    }

    func testDiscoverEnvironmentRejectsIncompatibleProtocol() async {
        let store = InMemoryT3AuthStore()
        let transport = MockHTTPTransport { _ in
            let json = """
            {
              "environmentId": "env-old",
              "label": "Old Server",
              "serverVersion": "0.0.1",
              "orchestrationProtocolVersion": 1
            }
            """
            return HTTPResponse(statusCode: 200, body: Data(json.utf8))
        }
        let auth = T3DPoPAuth(http: transport, store: store)

        do {
            _ = try await auth.discoverEnvironment(baseURL: baseURL)
            XCTFail("Expected incompatibleProtocol error")
        } catch let error as T3AuthError {
            XCTAssertEqual(error, .incompatibleProtocol(expected: 2, actual: 1))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }
}
