import CryptoKit
import Foundation

// MARK: - Base64URL Helpers

public extension Data {
    func base64URLEncodedString() -> String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    init?(base64URLEncoded string: String) {
        var base64 = string
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder != 0 {
            base64.append(String(repeating: "=", count: 4 - remainder))
        }
        self.init(base64Encoded: base64)
    }
}

// MARK: - Errors

public enum T3AuthError: Error, Sendable, Equatable, LocalizedError {
    case invalidURL(String)
    case incompatibleProtocol(expected: Int, actual: Int)
    case environmentMismatch(expected: String, actual: String)
    case missingEnvironmentID
    case notPaired
    case sessionExpired
    case httpError(statusCode: Int, body: String)
    case invalidResponse(String)
    case invalidKeyData

    public var errorDescription: String? {
        switch self {
        case .invalidURL(let url):
            return "Invalid T3 URL: \(url)"
        case .incompatibleProtocol(let expected, let actual):
            return "T3 server uses orchestration protocol \(actual), expected \(expected)."
        case .environmentMismatch(let expected, let actual):
            return "T3 server environmentId mismatch (expected \(expected), got \(actual)). Please re-pair."
        case .missingEnvironmentID:
            return "T3 environment descriptor did not include an environmentId."
        case .notPaired:
            return "This device is not paired with a T3 server."
        case .sessionExpired:
            return "T3 pairing session expired. Please pair again."
        case .httpError(let statusCode, let body):
            let preview = body.prefix(200)
            return "T3 auth HTTP \(statusCode): \(preview)"
        case .invalidResponse(let reason):
            return "Unexpected T3 auth response: \(reason)"
        case .invalidKeyData:
            return "Stored DPoP private key data is invalid."
        }
    }
}

// MARK: - DPoP Key Management (RFC 9449 + RFC 7638)

public struct T3DPoPKeyPair: Sendable {
    public let privateKey: P256.Signing.PrivateKey
    public let xBase64URL: String
    public let yBase64URL: String

    public init() {
        let key = P256.Signing.PrivateKey()
        self.init(privateKey: key)
    }

    public init(rawRepresentation: Data) throws {
        do {
            let key = try P256.Signing.PrivateKey(rawRepresentation: rawRepresentation)
            self.init(privateKey: key)
        } catch {
            throw T3AuthError.invalidKeyData
        }
    }

    private init(privateKey: P256.Signing.PrivateKey) {
        self.privateKey = privateKey
        let pub = privateKey.publicKey.x963Representation // 65 bytes: 0x04 || x[32] || y[32]
        precondition(pub.count == 65 && pub[0] == 0x04)
        self.xBase64URL = pub.subdata(in: 1..<33).base64URLEncodedString()
        self.yBase64URL = pub.subdata(in: 33..<65).base64URLEncodedString()
    }

    public var rawRepresentation: Data {
        privateKey.rawRepresentation
    }

    /// RFC 7638 JWK thumbprint (canonical lexicographic order: crv, kty, x, y).
    public var jwkThumbprint: String {
        let canonical = "{\"crv\":\"P-256\",\"kty\":\"EC\",\"x\":\"\(xBase64URL)\",\"y\":\"\(yBase64URL)\"}"
        return Self.sha256Base64URL(canonical)
    }

    public static func sha256Base64URL(_ value: String) -> String {
        let digest = SHA256.hash(data: Data(value.utf8))
        return Data(digest).base64URLEncodedString()
    }

    /// Builds a signed RFC 9449 ES256 DPoP JWT (raw 64-byte `r || s` signature).
    /// Pass `accessToken: nil` for `/oauth/token` pairing and renewal (omits `ath`).
    public func makeProof(
        method: String,
        url: URL,
        accessToken: String? = nil,
        issuedAt: Date = Date(),
        jti: String = UUID().uuidString.lowercased()
    ) throws -> String {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw T3AuthError.invalidURL(url.absoluteString)
        }
        if components.scheme?.lowercased() == "wss" {
            components.scheme = "https"
        } else if components.scheme?.lowercased() == "ws" {
            components.scheme = "http"
        }
        components.query = nil
        components.fragment = nil
        guard let htu = components.string else {
            throw T3AuthError.invalidURL(url.absoluteString)
        }

        let header: [String: Any] = [
            "alg": "ES256",
            "jwk": [
                "crv": "P-256",
                "kty": "EC",
                "x": xBase64URL,
                "y": yBase64URL,
            ],
            "typ": "dpop+jwt",
        ]

        var payload: [String: Any] = [
            "htm": method.uppercased(),
            "htu": htu,
            "iat": Int(issuedAt.timeIntervalSince1970),
            "jti": jti,
        ]
        if let accessToken {
            payload["ath"] = Self.sha256Base64URL(accessToken)
        }

        let headerData = try JSONSerialization.data(withJSONObject: header, options: [.sortedKeys, .withoutEscapingSlashes])
        let payloadData = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .withoutEscapingSlashes])

        let signingInput = "\(headerData.base64URLEncodedString()).\(payloadData.base64URLEncodedString())"
        let signature = try privateKey.signature(for: Data(signingInput.utf8)).rawRepresentation
        precondition(signature.count == 64)
        return "\(signingInput).\(signature.base64URLEncodedString())"
    }
}

// MARK: - Injectable HTTP Transport & Auth Store

public struct HTTPRequest: Sendable, Equatable {
    public let method: String
    public let url: URL
    public let headers: [String: String]
    public let body: Data?
    public let timeoutInterval: TimeInterval?

    public init(
        method: String,
        url: URL,
        headers: [String: String] = [:],
        body: Data? = nil,
        timeoutInterval: TimeInterval? = nil
    ) {
        self.method = method
        self.url = url
        self.headers = headers
        self.body = body
        self.timeoutInterval = timeoutInterval
    }
}

public struct HTTPResponse: Sendable, Equatable {
    public let statusCode: Int
    public let headers: [String: String]
    public let body: Data

    public init(statusCode: Int, headers: [String: String] = [:], body: Data) {
        self.statusCode = statusCode
        self.headers = headers
        self.body = body
    }
}

public protocol HTTPTransport: Sendable {
    func send(_ request: HTTPRequest) async throws -> HTTPResponse
}

public struct URLSessionHTTPTransport: HTTPTransport {
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    /// Finishes any in-flight tasks and invalidates the underlying `URLSession`, breaking
    /// its strong reference to any custom `URLSessionDelegate`. No-op for `URLSession.shared`.
    public func finishTasksAndInvalidate() {
        guard session !== URLSession.shared else { return }
        session.finishTasksAndInvalidate()
    }

    /// Cancels any in-flight tasks and invalidates the underlying `URLSession`, breaking
    /// its strong reference to any custom `URLSessionDelegate`. No-op for `URLSession.shared`.
    public func invalidateAndCancel() {
        guard session !== URLSession.shared else { return }
        session.invalidateAndCancel()
    }

    public func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        var urlRequest = URLRequest(url: request.url)
        urlRequest.httpMethod = request.method
        urlRequest.cachePolicy = .reloadIgnoringLocalCacheData
        if let timeoutInterval = request.timeoutInterval {
            urlRequest.timeoutInterval = timeoutInterval
        }
        for (name, value) in request.headers {
            urlRequest.setValue(value, forHTTPHeaderField: name)
        }
        urlRequest.httpBody = request.body

        let (data, response) = try await session.data(for: urlRequest)
        guard let http = response as? HTTPURLResponse else {
            throw T3AuthError.invalidResponse("Non-HTTP response.")
        }
        var responseHeaders: [String: String] = [:]
        for (key, value) in http.allHeaderFields {
            responseHeaders[String(describing: key)] = String(describing: value)
        }
        return HTTPResponse(statusCode: http.statusCode, headers: responseHeaders, body: data)
    }
}

// MARK: - Auth Models & Store Protocol

public struct T3EnvironmentDescriptor: Codable, Sendable, Equatable {
    public struct Capabilities: Codable, Sendable, Equatable {
        public let accessTokenRenewal: Bool?
        public let sessionKeyPairing: Bool?
        public let wsAckWindow: Int?

        public init(accessTokenRenewal: Bool? = nil, sessionKeyPairing: Bool? = nil, wsAckWindow: Int? = nil) {
            self.accessTokenRenewal = accessTokenRenewal
            self.sessionKeyPairing = sessionKeyPairing
            self.wsAckWindow = wsAckWindow
        }
    }

    public let environmentId: String
    public let label: String
    public let serverVersion: String
    public let orchestrationProtocolVersion: Int
    public let alwaysOn: Bool?
    public let capabilities: Capabilities?

    public init(
        environmentId: String,
        label: String,
        serverVersion: String,
        orchestrationProtocolVersion: Int,
        alwaysOn: Bool? = nil,
        capabilities: Capabilities? = nil
    ) {
        self.environmentId = environmentId
        self.label = label
        self.serverVersion = serverVersion
        self.orchestrationProtocolVersion = orchestrationProtocolVersion
        self.alwaysOn = alwaysOn
        self.capabilities = capabilities
    }
}

public struct T3SessionCredentials: Codable, Sendable, Equatable {
    public let baseURL: URL
    public let environmentId: String
    public let environmentLabel: String
    public let accessToken: String
    public let expiresAt: Date
    public let sessionId: String?
    public let scope: String?

    public init(
        baseURL: URL,
        environmentId: String,
        environmentLabel: String,
        accessToken: String,
        expiresAt: Date,
        sessionId: String? = nil,
        scope: String? = nil
    ) {
        self.baseURL = baseURL
        self.environmentId = environmentId
        self.environmentLabel = environmentLabel
        self.accessToken = accessToken
        self.expiresAt = expiresAt
        self.sessionId = sessionId
        self.scope = scope
    }
}

public struct T3WebSocketConnectPlan: Sendable, Equatable {
    public let url: URL
    public let ticket: String
    public let ticketExpiresAt: Date?
    public let upgradeProof: String
    public let environmentId: String

    public init(
        url: URL,
        ticket: String,
        ticketExpiresAt: Date?,
        upgradeProof: String,
        environmentId: String
    ) {
        self.url = url
        self.ticket = ticket
        self.ticketExpiresAt = ticketExpiresAt
        self.upgradeProof = upgradeProof
        self.environmentId = environmentId
    }
}

public protocol T3AuthStore: Sendable {
    func loadKeyData() throws -> Data?
    func saveKeyData(_ data: Data) throws
    func loadCredentials() throws -> T3SessionCredentials?
    func saveCredentials(_ credentials: T3SessionCredentials) throws
    func clearCredentials() throws
}

public final class InMemoryT3AuthStore: T3AuthStore, @unchecked Sendable {
    private let lock = NSLock()
    private var keyData: Data?
    private var credentials: T3SessionCredentials?

    public init(keyData: Data? = nil, credentials: T3SessionCredentials? = nil) {
        self.keyData = keyData
        self.credentials = credentials
    }

    public func loadKeyData() throws -> Data? {
        lock.withLock { keyData }
    }

    public func saveKeyData(_ data: Data) throws {
        lock.withLock { keyData = data }
    }

    public func loadCredentials() throws -> T3SessionCredentials? {
        lock.withLock { credentials }
    }

    public func saveCredentials(_ credentials: T3SessionCredentials) throws {
        lock.withLock { self.credentials = credentials }
    }

    public func clearCredentials() throws {
        lock.withLock { self.credentials = nil }
    }
}

// MARK: - T3DPoPAuth Actor

public actor T3DPoPAuth {
    public static let expectedOrchestrationProtocolVersion = 2
    public static let defaultRenewalBuffer: TimeInterval = 300 // 5 minutes

    private let http: any HTTPTransport
    private let store: any T3AuthStore
    private let now: @Sendable () -> Date
    private let renewalBuffer: TimeInterval
    private let defaultClientLabel: String

    private struct InFlightRenewal {
        let id: UUID
        let generation: UInt64
        let sourceToken: String
        let task: Task<T3SessionCredentials, Error>
    }

    private var cachedKeyPair: T3DPoPKeyPair?
    private var cachedCredentials: T3SessionCredentials?
    private var sessionGeneration: UInt64 = 0
    private var inFlightRenewal: InFlightRenewal?

    public init(
        http: any HTTPTransport = URLSessionHTTPTransport(),
        store: any T3AuthStore,
        now: @escaping @Sendable () -> Date = { Date() },
        renewalBuffer: TimeInterval = T3DPoPAuth.defaultRenewalBuffer,
        clientLabel: String = "Automation Mobile"
    ) {
        self.http = http
        self.store = store
        self.now = now
        self.renewalBuffer = renewalBuffer
        self.defaultClientLabel = clientLabel
    }

    public func currentCredentials() throws -> T3SessionCredentials? {
        if let cached = cachedCredentials {
            return cached
        }
        let loaded = try store.loadCredentials()
        cachedCredentials = loaded
        return loaded
    }

    public func clearSession() throws {
        sessionGeneration &+= 1
        inFlightRenewal?.task.cancel()
        inFlightRenewal = nil
        try store.clearCredentials()
        cachedCredentials = nil
    }

    public func verifyPairedEnvironment() async throws -> T3EnvironmentDescriptor {
        guard let credentials = try currentCredentials() else {
            throw T3AuthError.notPaired
        }
        let descriptor = try await discoverEnvironment(baseURL: credentials.baseURL)
        guard descriptor.environmentId == credentials.environmentId else {
            throw T3AuthError.environmentMismatch(
                expected: credentials.environmentId,
                actual: descriptor.environmentId
            )
        }
        return descriptor
    }

    public func discoverEnvironment(baseURL: URL) async throws -> T3EnvironmentDescriptor {
        let origin = try normalizeOrigin(baseURL)
        let url = try endpointURL(origin: origin, path: "/.well-known/t3/environment")
        let response = try await http.send(HTTPRequest(method: "GET", url: url))
        guard response.statusCode == 200 else {
            throw T3AuthError.httpError(
                statusCode: response.statusCode,
                body: String(decoding: response.body, as: UTF8.self)
            )
        }
        let descriptor: T3EnvironmentDescriptor
        do {
            descriptor = try JSONDecoder().decode(T3EnvironmentDescriptor.self, from: response.body)
        } catch {
            throw T3AuthError.invalidResponse("Failed to decode environment descriptor: \(error.localizedDescription)")
        }
        guard descriptor.orchestrationProtocolVersion == Self.expectedOrchestrationProtocolVersion else {
            throw T3AuthError.incompatibleProtocol(
                expected: Self.expectedOrchestrationProtocolVersion,
                actual: descriptor.orchestrationProtocolVersion
            )
        }
        guard !descriptor.environmentId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw T3AuthError.missingEnvironmentID
        }
        return descriptor
    }

    public func pair(
        baseURL: URL,
        pairingCode: String,
        clientLabel: String? = nil
    ) async throws -> T3SessionCredentials {
        let startGeneration = sessionGeneration
        let origin = try normalizeOrigin(baseURL)
        let descriptor = try await discoverEnvironment(baseURL: origin)
        let keyPair = try loadOrCreateKeyPair()

        let tokenURL = try endpointURL(origin: origin, path: "/oauth/token")
        let proof = try keyPair.makeProof(method: "POST", url: tokenURL, accessToken: nil, issuedAt: now())

        let label = clientLabel ?? defaultClientLabel
        let body = Self.formURLEncode([
            ("grant_type", "urn:ietf:params:oauth:grant-type:token-exchange"),
            ("subject_token", pairingCode),
            ("subject_token_type", "urn:t3:params:oauth:token-type:environment-bootstrap"),
            ("requested_token_type", "urn:ietf:params:oauth:token-type:access_token"),
            ("client_label", label),
            ("client_device_type", "mobile"),
            ("client_os", "iOS"),
        ])

        let response = try await http.send(
            HTTPRequest(
                method: "POST",
                url: tokenURL,
                headers: [
                    "Content-Type": "application/x-www-form-urlencoded",
                    "DPoP": proof,
                ],
                body: body
            )
        )
        guard response.statusCode == 200 else {
            throw T3AuthError.httpError(
                statusCode: response.statusCode,
                body: String(decoding: response.body, as: UTF8.self)
            )
        }

        let tokenPayload = try decodeTokenResponse(response.body)
        let expiresAt = now().addingTimeInterval(tokenPayload.expiresIn)

        // Best-effort session lookup to record sessionId for diagnostics.
        let sessionId = await fetchSessionIdIfAvailable(
            origin: origin,
            accessToken: tokenPayload.accessToken,
            keyPair: keyPair
        )

        // If clearSession() or a newer pair() occurred while this request was suspended, do not resurrect credentials.
        guard sessionGeneration == startGeneration, !Task.isCancelled else {
            throw T3AuthError.sessionExpired
        }

        let credentials = T3SessionCredentials(
            baseURL: origin,
            environmentId: descriptor.environmentId,
            environmentLabel: descriptor.label,
            accessToken: tokenPayload.accessToken,
            expiresAt: expiresAt,
            sessionId: sessionId,
            scope: tokenPayload.scope
        )

        // Persist BEFORE publishing in-memory cache and invalidating prior session generation.
        try store.saveCredentials(credentials)
        inFlightRenewal?.task.cancel()
        inFlightRenewal = nil
        sessionGeneration &+= 1
        cachedCredentials = credentials
        return credentials
    }

    /// Returns a valid DPoP access token, performing actor-serialized single-flight renewal
    /// when within `renewalBuffer` of expiration or when `forceRefresh` is true.
    public func validAccessToken(forceRefresh: Bool = false) async throws -> String {
        let (credentials, _) = try await validCredentials(
            forceRefresh: forceRefresh,
            expectedGeneration: nil,
            expectedOrigin: nil,
            rejectedAccessToken: nil
        )
        return credentials.accessToken
    }

    /// Mints a fresh single-use WebSocket ticket and constructs the two-proof DPoP WebSocket URL.
    public func mintWebSocketConnectPlan() async throws -> T3WebSocketConnectPlan {
        let keyPair = try loadOrCreateKeyPair()
        let (initialCreds, generation) = try await validCredentials(
            forceRefresh: false,
            expectedGeneration: nil,
            expectedOrigin: nil,
            rejectedAccessToken: nil
        )
        let expectedOrigin = initialCreds.baseURL
        let expectedEnvironmentId = initialCreds.environmentId
        let initialToken = initialCreds.accessToken

        let ticketResponse: TicketResponse
        do {
            ticketResponse = try await requestWebSocketTicket(
                origin: expectedOrigin,
                accessToken: initialToken,
                keyPair: keyPair
            )
        } catch T3AuthError.httpError(let statusCode, _) where statusCode == 401 {
            // Only renew if this session generation is still active AND the rejected token is still current.
            // If another caller already rotated `initialToken`, we reuse the rotated token without double-renewing.
            let (refreshedCreds, refreshedGen) = try await validCredentials(
                forceRefresh: false,
                expectedGeneration: generation,
                expectedOrigin: expectedOrigin,
                rejectedAccessToken: initialToken
            )
            guard refreshedGen == generation,
                  refreshedCreds.baseURL == expectedOrigin,
                  refreshedCreds.environmentId == expectedEnvironmentId else {
                throw T3AuthError.sessionExpired
            }
            do {
                ticketResponse = try await requestWebSocketTicket(
                    origin: expectedOrigin,
                    accessToken: refreshedCreds.accessToken,
                    keyPair: keyPair
                )
            } catch T3AuthError.httpError(let retryCode, _) where retryCode == 401 || retryCode == 403 {
                throw T3AuthError.sessionExpired
            }
        }

        // Ensure the session was not cleared or replaced while minting the ticket.
        guard sessionGeneration == generation else {
            throw T3AuthError.sessionExpired
        }

        // Proof #2: GET https://.../ws with ath = base64url(SHA256(wsTicket))
        let wsHtuURL = try endpointURL(origin: expectedOrigin, path: "/ws")
        let upgradeProof = try keyPair.makeProof(
            method: "GET",
            url: wsHtuURL,
            accessToken: ticketResponse.ticket,
            issuedAt: now()
        )

        guard var wsComponents = URLComponents(url: wsHtuURL, resolvingAgainstBaseURL: false) else {
            throw T3AuthError.invalidURL(wsHtuURL.absoluteString)
        }
        wsComponents.scheme = (wsComponents.scheme?.lowercased() == "http") ? "ws" : "wss"
        wsComponents.queryItems = [
            URLQueryItem(name: "orchestrationProtocol", value: String(Self.expectedOrchestrationProtocolVersion)),
            URLQueryItem(name: "wsTicket", value: ticketResponse.ticket),
            URLQueryItem(name: "dpop", value: upgradeProof),
            URLQueryItem(name: "clientSurface", value: "mobile"),
            URLQueryItem(name: "clientDeviceType", value: "phone"),
            URLQueryItem(name: "clientOs", value: "iOS"),
            URLQueryItem(name: "connectionMethod", value: "direct"),
            URLQueryItem(name: "ackWindow", value: "4"),
            URLQueryItem(name: "frameParts", value: "1"),
        ]
        guard let wsURL = wsComponents.url else {
            throw T3AuthError.invalidURL(wsHtuURL.absoluteString)
        }

        return T3WebSocketConnectPlan(
            url: wsURL,
            ticket: ticketResponse.ticket,
            ticketExpiresAt: ticketResponse.expiresAtDate,
            upgradeProof: upgradeProof,
            environmentId: expectedEnvironmentId
        )
    }

    // MARK: - Internal Helpers

    private func validCredentials(
        forceRefresh: Bool,
        expectedGeneration: UInt64?,
        expectedOrigin: URL?,
        rejectedAccessToken: String?
    ) async throws -> (credentials: T3SessionCredentials, generation: UInt64) {
        if let expectedGeneration, sessionGeneration != expectedGeneration {
            throw T3AuthError.sessionExpired
        }
        guard let current = try currentCredentials() else {
            throw T3AuthError.notPaired
        }
        let activeGeneration = sessionGeneration
        if let expectedGeneration, activeGeneration != expectedGeneration {
            throw T3AuthError.sessionExpired
        }
        if let expectedOrigin, current.baseURL != expectedOrigin {
            throw T3AuthError.sessionExpired
        }

        let needsRenewal: Bool
        if let rejectedAccessToken {
            // If another caller already rotated away from `rejectedAccessToken`, reuse the fresh token.
            if current.accessToken != rejectedAccessToken {
                return (current, activeGeneration)
            }
            needsRenewal = true
        } else {
            needsRenewal = forceRefresh || now().addingTimeInterval(renewalBuffer) >= current.expiresAt
        }

        if !needsRenewal {
            return (current, activeGeneration)
        }

        if let existing = inFlightRenewal, existing.generation == activeGeneration {
            let renewed = try await existing.task.value
            guard sessionGeneration == activeGeneration else {
                throw T3AuthError.sessionExpired
            }
            return (renewed, activeGeneration)
        }

        let renewalID = UUID()
        let task = Task<T3SessionCredentials, Error> {
            try await self.performTokenRenewal(current: current, expectedGeneration: activeGeneration)
        }
        inFlightRenewal = InFlightRenewal(
            id: renewalID,
            generation: activeGeneration,
            sourceToken: current.accessToken,
            task: task
        )
        defer {
            if self.inFlightRenewal?.id == renewalID {
                self.inFlightRenewal = nil
            }
        }

        let renewed = try await task.value
        guard sessionGeneration == activeGeneration else {
            throw T3AuthError.sessionExpired
        }
        return (renewed, activeGeneration)
    }

    private func loadOrCreateKeyPair() throws -> T3DPoPKeyPair {
        if let cachedKeyPair {
            return cachedKeyPair
        }
        if let existingData = try store.loadKeyData() {
            let keyPair = try T3DPoPKeyPair(rawRepresentation: existingData)
            cachedKeyPair = keyPair
            return keyPair
        }
        let fresh = T3DPoPKeyPair()
        try store.saveKeyData(fresh.rawRepresentation)
        cachedKeyPair = fresh
        return fresh
    }

    private func performTokenRenewal(
        current: T3SessionCredentials,
        expectedGeneration: UInt64
    ) async throws -> T3SessionCredentials {
        let keyPair = try loadOrCreateKeyPair()
        let tokenURL = try endpointURL(origin: current.baseURL, path: "/oauth/token")
        // WIRE_PROTOCOL.md: renewal MUST omit `ath` and MUST omit `scope`.
        let proof = try keyPair.makeProof(method: "POST", url: tokenURL, accessToken: nil, issuedAt: now())
        let body = Self.formURLEncode([
            ("grant_type", "urn:ietf:params:oauth:grant-type:token-exchange"),
            ("subject_token", current.accessToken),
            ("subject_token_type", "urn:ietf:params:oauth:token-type:access_token"),
            ("requested_token_type", "urn:ietf:params:oauth:token-type:access_token"),
        ])

        let response = try await http.send(
            HTTPRequest(
                method: "POST",
                url: tokenURL,
                headers: [
                    "Content-Type": "application/x-www-form-urlencoded",
                    "DPoP": proof,
                ],
                body: body
            )
        )

        // Never resurrect credentials if session was cleared or re-paired while renewal was in flight.
        guard sessionGeneration == expectedGeneration, !Task.isCancelled else {
            throw T3AuthError.sessionExpired
        }

        if response.statusCode == 401 || response.statusCode == 403 {
            throw T3AuthError.sessionExpired
        }
        guard response.statusCode == 200 else {
            let bodyText = String(decoding: response.body, as: UTF8.self)
            if response.statusCode == 400 && (bodyText.contains("invalid_grant") || bodyText.contains("expired")) {
                throw T3AuthError.sessionExpired
            }
            throw T3AuthError.httpError(statusCode: response.statusCode, body: bodyText)
        }

        let tokenPayload = try decodeTokenResponse(response.body)
        let updated = T3SessionCredentials(
            baseURL: current.baseURL,
            environmentId: current.environmentId,
            environmentLabel: current.environmentLabel,
            accessToken: tokenPayload.accessToken,
            expiresAt: now().addingTimeInterval(tokenPayload.expiresIn),
            sessionId: current.sessionId,
            scope: tokenPayload.scope ?? current.scope
        )

        guard sessionGeneration == expectedGeneration, !Task.isCancelled else {
            throw T3AuthError.sessionExpired
        }

        // Persist to store BEFORE publishing in-memory cache so a Keychain write error never leaves divergent state.
        try store.saveCredentials(updated)
        cachedCredentials = updated
        return updated
    }

    private func requestWebSocketTicket(
        origin: URL,
        accessToken: String,
        keyPair: T3DPoPKeyPair
    ) async throws -> TicketResponse {
        let primaryURL = try endpointURL(origin: origin, path: "/api/auth/websocket-ticket/rpc")
        let primaryProof = try keyPair.makeProof(
            method: "POST",
            url: primaryURL,
            accessToken: accessToken,
            issuedAt: now()
        )
        let primaryResponse = try await http.send(
            HTTPRequest(
                method: "POST",
                url: primaryURL,
                headers: [
                    "Authorization": "DPoP \(accessToken)",
                    "DPoP": primaryProof,
                ]
            )
        )

        let finalResponse: HTTPResponse
        if primaryResponse.statusCode == 404 {
            // Fallback for older servers without the `/rpc` audience suffix.
            let fallbackURL = try endpointURL(origin: origin, path: "/api/auth/websocket-ticket")
            let fallbackProof = try keyPair.makeProof(
                method: "POST",
                url: fallbackURL,
                accessToken: accessToken,
                issuedAt: now()
            )
            finalResponse = try await http.send(
                HTTPRequest(
                    method: "POST",
                    url: fallbackURL,
                    headers: [
                        "Authorization": "DPoP \(accessToken)",
                        "DPoP": fallbackProof,
                    ]
                )
            )
        } else {
            finalResponse = primaryResponse
        }

        guard finalResponse.statusCode == 200 else {
            throw T3AuthError.httpError(
                statusCode: finalResponse.statusCode,
                body: String(decoding: finalResponse.body, as: UTF8.self)
            )
        }

        let decoded: TicketResponse
        do {
            decoded = try JSONDecoder().decode(TicketResponse.self, from: finalResponse.body)
        } catch {
            throw T3AuthError.invalidResponse("Failed to decode WS ticket: \(error.localizedDescription)")
        }
        guard !decoded.ticket.isEmpty else {
            throw T3AuthError.invalidResponse("Empty WS ticket.")
        }
        return decoded
    }

    private func fetchSessionIdIfAvailable(
        origin: URL,
        accessToken: String,
        keyPair: T3DPoPKeyPair
    ) async -> String? {
        guard let sessionURL = try? endpointURL(origin: origin, path: "/api/auth/session"),
              let proof = try? keyPair.makeProof(
                method: "GET",
                url: sessionURL,
                accessToken: accessToken,
                issuedAt: now()
              ),
              let response = try? await http.send(
                HTTPRequest(
                    method: "GET",
                    url: sessionURL,
                    headers: [
                        "Authorization": "DPoP \(accessToken)",
                        "DPoP": proof,
                    ]
                )
              ),
              response.statusCode == 200,
              let parsed = try? JSONDecoder().decode(SessionInfoResponse.self, from: response.body)
        else {
            return nil
        }
        return parsed.sessionId
    }

    private func normalizeOrigin(_ url: URL) throws -> URL {
        do {
            return try SetupBundle.normalizeOriginURL(url.absoluteString)
        } catch {
            throw T3AuthError.invalidURL(url.absoluteString)
        }
    }

    private func endpointURL(origin: URL, path: String) throws -> URL {
        guard var components = URLComponents(url: origin, resolvingAgainstBaseURL: false) else {
            throw T3AuthError.invalidURL(origin.absoluteString)
        }
        components.path = path
        components.query = nil
        components.fragment = nil
        guard let url = components.url else {
            throw T3AuthError.invalidURL("\(origin.absoluteString)\(path)")
        }
        return url
    }

    private func decodeTokenResponse(_ data: Data) throws -> TokenResponse {
        let decoded: TokenResponse
        do {
            decoded = try JSONDecoder().decode(TokenResponse.self, from: data)
        } catch {
            throw T3AuthError.invalidResponse("Failed to decode /oauth/token response: \(error.localizedDescription)")
        }
        guard !decoded.accessToken.isEmpty else {
            throw T3AuthError.invalidResponse("Missing access_token in /oauth/token response.")
        }
        return decoded
    }

    public static func formURLEncode(_ pairs: [(String, String)]) -> Data {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._*")
        let encoded = pairs.map { key, value in
            let encodedKey = (key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key)
                .replacingOccurrences(of: " ", with: "+")
            let encodedValue = (value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value)
                .replacingOccurrences(of: " ", with: "+")
            return "\(encodedKey)=\(encodedValue)"
        }.joined(separator: "&")
        return Data(encoded.utf8)
    }

    private struct TokenResponse: Decodable {
        let accessToken: String
        let tokenType: String?
        let expiresIn: Double
        let scope: String?

        private enum CodingKeys: String, CodingKey {
            case accessToken = "access_token"
            case tokenType = "token_type"
            case expiresIn = "expires_in"
            case scope
        }
    }

    private struct SessionInfoResponse: Decodable {
        let sessionId: String?
    }

    private struct TicketResponse: Decodable {
        let ticket: String
        let expiresAt: String?

        var expiresAtDate: Date? {
            guard let expiresAt else { return nil }
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = formatter.date(from: expiresAt) {
                return date
            }
            formatter.formatOptions = [.withInternetDateTime]
            return formatter.date(from: expiresAt)
        }
    }
}
