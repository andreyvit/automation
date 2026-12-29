import Foundation

// MARK: - APNs & Health Contract Models

public enum APNsEnvironment: String, Codable, Sendable, Equatable {
    case sandbox
    case production
}

public struct DeviceRegistrationRequest: Codable, Sendable, Equatable {
    public let deviceToken: String
    public let apnsEnvironment: APNsEnvironment
    public let bundleId: String
    public let deviceName: String
    public let appVersion: String
    public let updatedAt: String

    public init(
        deviceToken: String,
        apnsEnvironment: APNsEnvironment,
        bundleId: String,
        deviceName: String,
        appVersion: String,
        updatedAt: Date = Date()
    ) {
        self.deviceToken = deviceToken
        self.apnsEnvironment = apnsEnvironment
        self.bundleId = bundleId
        self.deviceName = deviceName
        self.appVersion = appVersion
        self.updatedAt = HealthTimestampFormatter.formatRFC3339(updatedAt)
    }

    public init(
        deviceToken: String,
        apnsEnvironment: APNsEnvironment,
        bundleId: String,
        deviceName: String,
        appVersion: String,
        updatedAtRFC3339: String
    ) {
        self.deviceToken = deviceToken
        self.apnsEnvironment = apnsEnvironment
        self.bundleId = bundleId
        self.deviceName = deviceName
        self.appVersion = appVersion
        self.updatedAt = updatedAtRFC3339
    }
}

public struct DeviceRegistrationResponse: Codable, Sendable, Equatable {
    public let installationID: String
    public let apnsEnvironment: APNsEnvironment
    public let registeredAt: String?

    public init(installationID: String, apnsEnvironment: APNsEnvironment, registeredAt: String? = nil) {
        self.installationID = installationID
        self.apnsEnvironment = apnsEnvironment
        self.registeredAt = registeredAt
    }
}

public enum DeviceRegistrationResult: Sendable, Equatable {
    /// Server accepted and stored the device registration (`200 OK`, `201 Created`, or `204 No Content`).
    case registered(DeviceRegistrationResponse)
    /// Server rejected a stale `updatedAt` timestamp (`409 Conflict` with `stale_registration`).
    /// The client MUST NOT treat this as stored; it should bump `updatedAt` past `serverUpdatedAt` and retry.
    case staleConflict(
        installationID: String,
        code: String,
        message: String?,
        serverUpdatedAt: Date
    )
}

public enum HealthDayUploadResult: Sendable, Equatable {
    /// Server accepted and stored the snapshot (`200 OK`, `201 Created`, or `204 No Content`).
    case uploaded(day: String, exportedAt: Date, dayComplete: Bool)
    /// Server rejected a stale snapshot or `dayComplete` downgrade (`409 Conflict`)
    /// with validated server state metadata for local reconciliation.
    case alreadyNewerOnServer(
        day: String,
        code: String,
        message: String?,
        currentExportedAt: Date,
        currentDayComplete: Bool
    )
}

public enum SkirosReachability: Sendable, Equatable {
    case reachable
    case unreachable(reason: String)

    public var isReachable: Bool {
        if case .reachable = self { return true }
        return false
    }
}

public enum SkirosAPIError: Error, Sendable, Equatable, LocalizedError {
    case invalidURL(String)
    case insecureScheme(String)
    case missingBearerToken
    case invalidParameter(String)
    case unauthorized(statusCode: Int, message: String?)
    case invalidEnrollmentCode(message: String?)
    case expiredEnrollmentCode(message: String?)
    case rateLimited(retryAfterSeconds: Int?, message: String?)
    case invalidDeviceToken(message: String?)
    case redirectRejected(statusCode: Int)
    case originMismatch(expected: String, actual: String)
    case validationFailed(message: String?)
    case serverError(statusCode: Int, message: String?)
    case invalidResponse(String)

    /// Permanent client/configuration errors (`401`/`403`/`422`/missing token/insecure scheme/
    /// invalid enrollment code/expired code/invalid device token/redirect/origin mismatch)
    /// should surface clearly to the user and must NOT be hot-retried blindly.
    public var isPermanentClientError: Bool {
        switch self {
        case .invalidURL,
             .insecureScheme,
             .missingBearerToken,
             .invalidParameter,
             .unauthorized,
             .invalidEnrollmentCode,
             .expiredEnrollmentCode,
             .invalidDeviceToken,
             .redirectRejected,
             .originMismatch,
             .validationFailed:
            return true
        case .rateLimited, .serverError, .invalidResponse:
            return false
        }
    }

    public var errorDescription: String? {
        switch self {
        case .invalidURL(let raw):
            return "Invalid Automation Server URL: \(raw)"
        case .insecureScheme(let scheme):
            return "Automation Server requires HTTPS (refusing '\(scheme)://')."
        case .missingBearerToken:
            return "Automation Server Bearer token is missing."
        case .invalidParameter(let detail):
            return "Invalid request parameter: \(detail)"
        case .unauthorized(let statusCode, let message):
            return "Automation Server auth failed (HTTP \(statusCode))\(message.map { ": \($0)" } ?? "")"
        case .invalidEnrollmentCode(let message):
            return message ?? "Invalid enrollment code. Check the 8-character code and try again."
        case .expiredEnrollmentCode(let message):
            return message ?? "Enrollment code expired. Mint a fresh code on your Automation Server."
        case .rateLimited(let retryAfterSeconds, let message):
            if let seconds = retryAfterSeconds, seconds > 0 {
                let detail = message.map { "\($0) " } ?? ""
                return "\(detail)Too many attempts — try again in \(seconds)s."
            }
            return message ?? "Too many attempts — wait a moment and mint a new enrollment code."
        case .invalidDeviceToken(let message):
            return message ?? "Device token is no longer valid. Re-enroll with your Automation Server."
        case .redirectRejected(let statusCode):
            return "Automation Server returned an unexpected HTTP \(statusCode) redirect; redirects are not allowed."
        case .originMismatch(let expected, _):
            return "Server config pointed to an unexpected origin (expected \(expected)). Config rejected."
        case .validationFailed(let message):
            return "Automation Server rejected payload (HTTP 422)\(message.map { ": \($0)" } ?? "")"
        case .serverError(let statusCode, let message):
            return "Automation Server error (HTTP \(statusCode))\(message.map { ": \($0)" } ?? "")"
        case .invalidResponse(let detail):
            return "Invalid Automation Server response: \(detail)"
        }
    }
}

/// Refuses all HTTP 3xx redirects so enrollment codes, bearer tokens, and config payloads
/// are never redirected across origins or downgraded.
final class SkirosNoRedirectSessionDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

private struct SkirosErrorEnvelope: Decodable {
    struct Detail: Decodable {
        let code: String?
        let message: String?
        let currentExportedAt: String?
        let currentDayComplete: Bool?
        let currentUpdatedAt: String?
    }
    let error: Detail?
}

private struct HealthUploadACK: Decodable {
    let day: String
    let exportedAt: String
    let dayComplete: Bool
    let stored: Bool?
}

// A single oversize day must stay pending without disabling all future syncs
// through the server's permanent 422 path.
struct HealthDayTooLarge: LocalizedError {
    var errorDescription: String? { "Health export exceeds the 16 MiB daily limit." }
}

/// One ID covers all days and follow-up passes in a single sync invocation.
public struct HealthUploadContext: Sendable {
    public enum Trigger: String, Codable, Sendable {
        case launch, hk_observer, bg_refresh, foreground, manual_settings, onboarding_complete
        case protected_data_unlocked, follow_up, other
    }
    public enum State: String, Sendable { case foreground, background }

    public let build: UInt32
    public let syncID: UUID
    public let trigger: Trigger
    public let state: State

    public init(build: UInt32, syncID: UUID, trigger: Trigger, state: State) {
        self.build = build
        self.syncID = syncID
        self.trigger = trigger
        self.state = state
    }
}

// MARK: - SkirosAPIClient

/// HTTP client for Automation Mobile ↔ Automation Server (`docs/mobile-server-contract.md`).
public struct SkirosAPIClient: Sendable {
    public static let reachabilityTimeout: TimeInterval = 3.0

    private static let sharedNoRedirectTransport: URLSessionHTTPTransport = makeNoRedirectHTTPTransport()

    /// Builds a `URLSessionHTTPTransport` backed by an ephemeral session that refuses all HTTP 3xx redirects.
    ///
    /// Note: `URLSession` strongly retains its delegate until invalidated. Callers that create
    /// an independent transport via this factory MUST call `finishTasksAndInvalidate()` or
    /// `invalidateAndCancel()` when finished with it. Production code shares `sharedNoRedirectTransport`.
    public static func makeNoRedirectHTTPTransport(
        configuration: URLSessionConfiguration = .ephemeral
    ) -> URLSessionHTTPTransport {
        let session = URLSession(
            configuration: configuration,
            delegate: SkirosNoRedirectSessionDelegate(),
            delegateQueue: nil
        )
        return URLSessionHTTPTransport(session: session)
    }

    public let baseURL: URL
    public let bearerToken: String
    public let allowInsecureHTTPForTesting: Bool
    private let http: any HTTPTransport

    public init(
        baseURL: URL,
        bearerToken: String,
        http: (any HTTPTransport)? = nil,
        allowInsecureHTTPForTesting: Bool = false
    ) throws {
        guard let scheme = baseURL.scheme?.lowercased(), !scheme.isEmpty else {
            throw SkirosAPIError.invalidURL(baseURL.absoluteString)
        }
        if scheme != "https" {
            guard allowInsecureHTTPForTesting && scheme == "http" else {
                throw SkirosAPIError.insecureScheme(scheme)
            }
        }
        guard let host = baseURL.host, !host.isEmpty else {
            throw SkirosAPIError.invalidURL(baseURL.absoluteString)
        }
        self.baseURL = baseURL
        self.bearerToken = bearerToken.trimmingCharacters(in: .whitespacesAndNewlines)
        self.allowInsecureHTTPForTesting = allowInsecureHTTPForTesting
        self.http = http ?? Self.sharedNoRedirectTransport
    }

    public init(
        baseURLString: String,
        bearerToken: String,
        http: (any HTTPTransport)? = nil,
        allowInsecureHTTPForTesting: Bool = false
    ) throws {
        let origin: URL
        do {
            origin = try SetupBundle.normalizeOriginURL(baseURLString)
        } catch {
            throw SkirosAPIError.invalidURL(baseURLString)
        }
        try self.init(
            baseURL: origin,
            bearerToken: bearerToken,
            http: http,
            allowInsecureHTTPForTesting: allowInsecureHTTPForTesting
        )
    }

    // MARK: - Rotating OTP Enrollment & Config Sync

    /// Auth-only rotating OTP device enrollment (`POST /v1/mobile/enroll`).
    ///
    /// Security invariants:
    /// - HTTPS only (unless `allowInsecureHTTPForTesting == true`).
    /// - Sends NO `Authorization` header.
    /// - Uses a no-redirect transport by default and rejects any HTTP 3xx status.
    /// - Sends strictly ONCE with NO automatic retry on ambiguous failure.
    public static func enrollDevice(
        baseURLString: String,
        code: String,
        installationID: String,
        deviceName: String,
        http: (any HTTPTransport)? = nil,
        allowInsecureHTTPForTesting: Bool = false
    ) async throws -> MobileEnrollResponse {
        let originURL: URL
        do {
            originURL = try MobileEnrollInput.normalizeOrigin(
                baseURLString,
                requireExplicitScheme: true,
                allowInsecureHTTP: allowInsecureHTTPForTesting
            )
        } catch MobileEnrollmentError.insecureHostScheme(let scheme) {
            throw SkirosAPIError.insecureScheme(scheme)
        } catch MobileEnrollmentError.invalidHost(let reason) {
            throw SkirosAPIError.invalidURL(reason)
        } catch {
            throw SkirosAPIError.invalidURL("Malformed server URL.")
        }

        let normalizedCode: String
        do {
            normalizedCode = try MobileEnrollmentCode.normalize(code)
        } catch {
            throw SkirosAPIError.invalidParameter(error.localizedDescription)
        }

        guard !installationID.isEmpty,
              installationID.trimmingCharacters(in: .whitespacesAndNewlines) == installationID,
              UUID(uuidString: installationID) != nil else {
            throw SkirosAPIError.invalidParameter("installationID must be a valid UUID with no surrounding whitespace.")
        }
        let trimmedDeviceName = deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedDeviceName.isEmpty else {
            throw SkirosAPIError.invalidParameter("deviceName cannot be empty.")
        }

        let url = try buildEndpointURL(baseURL: originURL, path: "/v1/mobile/enroll")
        let payload = MobileEnrollRequest(
            code: normalizedCode,
            installationID: installationID,
            deviceName: trimmedDeviceName
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let body = try encoder.encode(payload)

        let transport = http ?? Self.sharedNoRedirectTransport
        let response = try await transport.send(
            HTTPRequest(
                method: "POST",
                url: url,
                headers: [
                    "Content-Type": "application/json; charset=utf-8",
                    "Accept": "application/json",
                ],
                body: body
            )
        )

        switch response.statusCode {
        case 200:
            guard !response.body.isEmpty else {
                throw SkirosAPIError.invalidResponse("Empty JSON body on HTTP 200 device enrollment.")
            }
            let decoded: MobileEnrollResponse
            do {
                decoded = try JSONDecoder().decode(MobileEnrollResponse.self, from: response.body)
            } catch {
                throw SkirosAPIError.invalidResponse("Malformed device enrollment response.")
            }
            guard decoded.installationID == installationID else {
                throw SkirosAPIError.invalidResponse("Enrollment response installationID did not match this device.")
            }
            guard !decoded.skirosToken.isEmpty,
                  decoded.skirosToken.trimmingCharacters(in: .whitespacesAndNewlines) == decoded.skirosToken else {
                throw SkirosAPIError.invalidResponse("Enrollment response returned an invalid or empty skirosToken.")
            }
            return MobileEnrollResponse(installationID: decoded.installationID, skirosToken: decoded.skirosToken)

        case 300...399:
            throw SkirosAPIError.redirectRejected(statusCode: response.statusCode)

        case 401:
            let detail = decodeErrorDetail(from: response.body)
            switch detail?.code {
            case "invalid_code":
                throw SkirosAPIError.invalidEnrollmentCode(message: nil)
            case "expired_code":
                throw SkirosAPIError.expiredEnrollmentCode(message: nil)
            default:
                throw SkirosAPIError.unauthorized(statusCode: 401, message: nil)
            }

        case 429:
            let retryAfter = parseRetryAfterSeconds(from: response.headers)
            throw SkirosAPIError.rateLimited(retryAfterSeconds: retryAfter, message: nil)

        case 422:
            throw SkirosAPIError.validationFailed(message: nil)

        default:
            throw SkirosAPIError.serverError(statusCode: response.statusCode, message: nil)
        }
    }

    /// Fetches the authenticated device's `SetupBundle` (`GET /v1/mobile/config`).
    ///
    /// Security invariants:
    /// - Uses ONLY this client's configured `baseURL` and `bearerToken`.
    /// - Rejects any HTTP 3xx redirect.
    /// - Validates raw `SetupBundle` JSON via `SetupBundle.decodeJSON`.
    /// - Enforces strict origin pinning (`scheme + host + effectivePort`) between `self.baseURL`
    ///   and returned `SetupBundle.skirosBaseURL`.
    /// - Requires exact echo of `self.bearerToken` in `SetupBundle.skirosToken` (rejects missing,
    ///   empty, whitespace-padded, or mismatched tokens before persistence).
    /// - Never interpolates untrusted response bodies, envelopes, or bundle values into errors.
    public func fetchMobileConfig() async throws -> SetupBundle {
        try requireBearerToken()
        guard let expectedOrigin = MobileOrigin(url: baseURL) else {
            throw SkirosAPIError.invalidURL("Malformed server URL.")
        }

        let url = try endpointURL(path: "/v1/mobile/config")
        let response = try await http.send(
            HTTPRequest(
                method: "GET",
                url: url,
                headers: [
                    "Accept": "application/json",
                    "Authorization": "Bearer \(bearerToken)",
                ]
            )
        )

        switch response.statusCode {
        case 200:
            guard !response.body.isEmpty else {
                throw SkirosAPIError.invalidResponse("Empty JSON body on HTTP 200 mobile config fetch.")
            }
            guard let jsonText = String(data: response.body, encoding: .utf8) else {
                throw SkirosAPIError.invalidResponse("Mobile config response is not valid UTF-8.")
            }
            let decoded: SetupBundle
            do {
                decoded = try SetupBundle.decodeJSON(jsonText)
            } catch let configError as MobileConfigError {
                throw SkirosAPIError.invalidResponse(Self.sanitizedConfigErrorMessage(for: configError))
            } catch {
                throw SkirosAPIError.invalidResponse("Server config JSON is malformed.")
            }

            let returnedSkirosRaw = decoded.skirosBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !returnedSkirosRaw.isEmpty else {
                throw SkirosAPIError.invalidResponse("Server config omitted required skirosBaseURL.")
            }

            let returnedSkirosURL: URL
            do {
                returnedSkirosURL = try MobileEnrollInput.normalizeOrigin(
                    returnedSkirosRaw,
                    requireExplicitScheme: true,
                    allowInsecureHTTP: allowInsecureHTTPForTesting
                )
            } catch MobileEnrollmentError.insecureHostScheme(let scheme) {
                throw SkirosAPIError.originMismatch(
                    expected: expectedOrigin.canonicalString,
                    actual: "\(scheme)://..."
                )
            } catch {
                throw SkirosAPIError.invalidResponse("Server config contained an invalid skirosBaseURL.")
            }

            guard let actualOrigin = MobileOrigin(url: returnedSkirosURL) else {
                throw SkirosAPIError.invalidResponse("Server config contained an invalid skirosBaseURL origin.")
            }
            guard actualOrigin == expectedOrigin else {
                throw SkirosAPIError.originMismatch(
                    expected: expectedOrigin.canonicalString,
                    actual: actualOrigin.canonicalString
                )
            }

            guard !decoded.skirosToken.isEmpty, decoded.skirosToken == bearerToken else {
                throw SkirosAPIError.invalidResponse(
                    "Server config skirosToken did not match the authenticated device token."
                )
            }
            return decoded

        case 300...399:
            throw SkirosAPIError.redirectRejected(statusCode: response.statusCode)

        case 401:
            let detail = Self.decodeErrorDetail(from: response.body)
            if detail?.code == "invalid_token" {
                throw SkirosAPIError.invalidDeviceToken(message: nil)
            }
            throw SkirosAPIError.unauthorized(statusCode: 401, message: nil)

        case 403:
            throw SkirosAPIError.unauthorized(statusCode: 403, message: nil)

        case 429:
            let retryAfter = Self.parseRetryAfterSeconds(from: response.headers)
            throw SkirosAPIError.rateLimited(retryAfterSeconds: retryAfter, message: nil)

        case 422:
            throw SkirosAPIError.validationFailed(message: nil)

        default:
            throw SkirosAPIError.serverError(statusCode: response.statusCode, message: nil)
        }
    }

    /// Registers or refreshes this installation's APNs token (`PUT /v1/mobile/devices/{installationID}`).
    public func registerDevice(
        installationID: String,
        request: DeviceRegistrationRequest
    ) async throws -> DeviceRegistrationResult {
        try requireBearerToken()

        let trimmedID = installationID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty, !trimmedID.contains("/") else {
            throw SkirosAPIError.invalidParameter("installationID must be a non-empty path segment.")
        }
        guard !request.deviceToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SkirosAPIError.invalidParameter("deviceToken cannot be empty.")
        }

        let url = try endpointURL(path: "/v1/mobile/devices/\(trimmedID)")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let body = try encoder.encode(request)

        let response = try await http.send(
            HTTPRequest(
                method: "PUT",
                url: url,
                headers: try authJSONHeaders(),
                body: body
            )
        )

        switch response.statusCode {
        case 200, 201:
            guard !response.body.isEmpty else {
                throw SkirosAPIError.invalidResponse("Empty JSON body on HTTP \(response.statusCode) device registration.")
            }
            let decoded: DeviceRegistrationResponse
            do {
                decoded = try JSONDecoder().decode(DeviceRegistrationResponse.self, from: response.body)
            } catch {
                throw SkirosAPIError.invalidResponse("Failed to decode device registration response: \(error.localizedDescription)")
            }
            guard decoded.installationID == trimmedID else {
                throw SkirosAPIError.invalidResponse(
                    "Device registration ACK installationID '\(decoded.installationID)' did not match '\(trimmedID)'."
                )
            }
            return .registered(decoded)
        case 204:
            guard response.body.isEmpty else {
                throw SkirosAPIError.invalidResponse("Unexpected body on HTTP 204 device registration.")
            }
            return .registered(
                DeviceRegistrationResponse(
                    installationID: trimmedID,
                    apnsEnvironment: request.apnsEnvironment,
                    registeredAt: nil
                )
            )
        case 409:
            guard let envelope = try? JSONDecoder().decode(SkirosErrorEnvelope.self, from: response.body),
                  let code = envelope.error?.code,
                  code == "stale_registration" || code == "stale_device_registration",
                  let currentUpdatedAt = envelope.error?.currentUpdatedAt,
                  let serverUpdatedAt = HealthTimestampFormatter.parseRFC3339(currentUpdatedAt)
            else {
                throw SkirosAPIError.invalidResponse("Malformed or unrecognized HTTP 409 device registration conflict body.")
            }
            return .staleConflict(
                installationID: trimmedID,
                code: code,
                message: envelope.error?.message,
                serverUpdatedAt: serverUpdatedAt
            )
        case 300...399:
            throw SkirosAPIError.redirectRejected(statusCode: response.statusCode)
        case 401, 403:
            throw SkirosAPIError.unauthorized(statusCode: response.statusCode, message: extractErrorMessage(from: response.body))
        case 422:
            throw SkirosAPIError.validationFailed(message: extractErrorMessage(from: response.body))
        default:
            throw SkirosAPIError.serverError(statusCode: response.statusCode, message: extractErrorMessage(from: response.body))
        }
    }

    /// Uploads a daily Health snapshot (`PUT /v1/health/days/{YYYY-MM-DD}`).
    /// Requires typed JSON validation on `200`/`201` and `409 Conflict` so proxy errors
    /// or truncated responses never register as false success or silent convergence.
    public func uploadHealthDay(
        day: HealthCalendarDay,
        payload: HealthDayDocument,
        context: HealthUploadContext? = nil
    ) async throws -> HealthDayUploadResult {
        try await uploadHealthDay(day: day.isoString, payload: payload, context: context)
    }

    /// Uploads a daily Health snapshot (`PUT /v1/health/days/{YYYY-MM-DD}`).
    public func uploadHealthDay(
        day: String,
        payload: HealthDayDocument,
        context: HealthUploadContext? = nil
    ) async throws -> HealthDayUploadResult {
        try requireBearerToken()

        guard let validatedDay = HealthCalendarDay(isoString: day) else {
            throw SkirosAPIError.invalidParameter("day must be YYYY-MM-DD, got '\(day)'.")
        }
        guard payload.day == validatedDay.isoString else {
            throw SkirosAPIError.invalidParameter(
                "payload.day '\(payload.day)' does not match path day '\(validatedDay.isoString)'."
            )
        }
        guard let payloadExportedAt = HealthTimestampFormatter.parseRFC3339(payload.exportedAt) else {
            throw SkirosAPIError.invalidParameter("payload.exportedAt is not valid RFC 3339: '\(payload.exportedAt)'.")
        }

        let url = try endpointURL(path: "/v1/health/days/\(validatedDay.isoString)")
        let body = try HealthDayExporter.encodeJSON(payload)
        guard body.count <= 16 << 20 else { throw HealthDayTooLarge() }

        var headers = try authJSONHeaders()
        if let context, context.build > 0 {
            headers["X-Health-Sync"] = "\(context.build):\(context.syncID.uuidString):\(context.trigger.rawValue):\(context.state.rawValue)"
        }
        let response = try await http.send(
            HTTPRequest(
                method: "PUT",
                url: url,
                headers: headers,
                body: body
            )
        )

        switch response.statusCode {
        case 200, 201:
            guard !response.body.isEmpty else {
                throw SkirosAPIError.invalidResponse("Empty JSON body on HTTP \(response.statusCode) health upload.")
            }
            let ack: HealthUploadACK
            do {
                ack = try JSONDecoder().decode(HealthUploadACK.self, from: response.body)
            } catch {
                throw SkirosAPIError.invalidResponse("Malformed HTTP \(response.statusCode) health upload ACK: \(error.localizedDescription)")
            }
            guard ack.stored != false else {
                throw SkirosAPIError.invalidResponse("Health upload ACK reported stored=false.")
            }
            guard ack.day == validatedDay.isoString else {
                throw SkirosAPIError.invalidResponse("Health upload ACK day '\(ack.day)' did not match '\(validatedDay.isoString)'.")
            }
            guard let ackExportedAt = HealthTimestampFormatter.parseRFC3339(ack.exportedAt) else {
                throw SkirosAPIError.invalidResponse("Health upload ACK exportedAt is not valid RFC 3339: '\(ack.exportedAt)'.")
            }
            guard ackExportedAt >= payloadExportedAt else {
                throw SkirosAPIError.invalidResponse(
                    "Health upload ACK exportedAt '\(ack.exportedAt)' is older than uploaded '\(payload.exportedAt)'."
                )
            }
            if payload.dayComplete && !ack.dayComplete {
                throw SkirosAPIError.invalidResponse("Health upload ACK downgraded dayComplete from true to false.")
            }
            return .uploaded(
                day: ack.day,
                exportedAt: ackExportedAt,
                dayComplete: ack.dayComplete
            )

        case 204:
            guard response.body.isEmpty else {
                throw SkirosAPIError.invalidResponse("Unexpected body on HTTP 204 health upload.")
            }
            return .uploaded(
                day: validatedDay.isoString,
                exportedAt: payloadExportedAt,
                dayComplete: payload.dayComplete
            )

        case 409:
            guard !response.body.isEmpty,
                  let envelope = try? JSONDecoder().decode(SkirosErrorEnvelope.self, from: response.body),
                  let detail = envelope.error,
                  let code = detail.code, !code.isEmpty,
                  let rawCurrentExportedAt = detail.currentExportedAt,
                  let currentExportedAt = HealthTimestampFormatter.parseRFC3339(rawCurrentExportedAt),
                  let currentDayComplete = detail.currentDayComplete
            else {
                throw SkirosAPIError.invalidResponse(
                    "HTTP 409 conflict missing required error.code, currentExportedAt, or currentDayComplete."
                )
            }
            return .alreadyNewerOnServer(
                day: validatedDay.isoString,
                code: code,
                message: detail.message,
                currentExportedAt: currentExportedAt,
                currentDayComplete: currentDayComplete
            )

        case 300...399:
            throw SkirosAPIError.redirectRejected(statusCode: response.statusCode)

        case 401, 403:
            throw SkirosAPIError.unauthorized(statusCode: response.statusCode, message: extractErrorMessage(from: response.body))
        case 422:
            throw SkirosAPIError.validationFailed(message: extractErrorMessage(from: response.body))
        default:
            throw SkirosAPIError.serverError(statusCode: response.statusCode, message: extractErrorMessage(from: response.body))
        }
    }

    /// Lightweight `GET /healthz` probe with an explicit 3-second timeout so the voice engine
    /// can distinguish "T3 host asleep" (Automation Server reachable) from "Tailscale/network offline".
    public func checkReachability() async -> SkirosReachability {
        let url: URL
        do {
            url = try endpointURL(path: "/healthz")
        } catch {
            return .unreachable(reason: error.localizedDescription)
        }

        var headers: [String: String] = ["Accept": "application/json"]
        if !bearerToken.isEmpty {
            headers["Authorization"] = "Bearer \(bearerToken)"
        }

        do {
            let response = try await http.send(
                HTTPRequest(
                    method: "GET",
                    url: url,
                    headers: headers,
                    timeoutInterval: Self.reachabilityTimeout
                )
            )
            if (200...299).contains(response.statusCode) {
                return .reachable
            }
            return .unreachable(reason: "HTTP \(response.statusCode)")
        } catch {
            return .unreachable(reason: error.localizedDescription)
        }
    }

    // MARK: - Helpers

    private func requireBearerToken() throws {
        guard !bearerToken.isEmpty else {
            throw SkirosAPIError.missingBearerToken
        }
    }

    private func authJSONHeaders() throws -> [String: String] {
        try requireBearerToken()
        return [
            "Content-Type": "application/json; charset=utf-8",
            "Accept": "application/json",
            "Authorization": "Bearer \(bearerToken)",
        ]
    }

    private func endpointURL(path: String) throws -> URL {
        try Self.buildEndpointURL(baseURL: baseURL, path: path)
    }

    private static func buildEndpointURL(baseURL: URL, path: String) throws -> URL {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw SkirosAPIError.invalidURL(baseURL.absoluteString)
        }
        components.path = path
        components.query = nil
        components.fragment = nil
        guard let url = components.url else {
            throw SkirosAPIError.invalidURL("\(baseURL.absoluteString)\(path)")
        }
        return url
    }

    private static func sanitizedConfigErrorMessage(for error: MobileConfigError) -> String {
        switch error {
        case .invalidBundleJSON:
            return "Server config JSON is malformed."
        case .invalidURL:
            return "Server config contains an invalid URL."
        case .missingBots:
            return "Server config must include at least one bot profile."
        case .duplicateBotID:
            return "Server config contains a duplicate bot ID."
        case .duplicateThreadID:
            return "Server config contains a duplicate thread ID."
        case .invalidBotField:
            return "Server config contains an invalid bot profile."
        case .invalidPairingInput:
            return "Server config contains invalid pairing data."
        }
    }

    private static func decodeErrorDetail(from data: Data) -> SkirosErrorEnvelope.Detail? {
        guard !data.isEmpty,
              let envelope = try? JSONDecoder().decode(SkirosErrorEnvelope.self, from: data) else {
            return nil
        }
        return envelope.error
    }

    private static func parseRetryAfterSeconds(from headers: [String: String]) -> Int? {
        for (key, value) in headers where key.caseInsensitiveCompare("Retry-After") == .orderedSame {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if let seconds = Int(trimmed), seconds >= 0 {
                return seconds
            }
        }
        return nil
    }

    private func extractErrorMessage(from data: Data) -> String? {
        Self.extractErrorMessageStatic(from: data)
    }

    private static func extractErrorMessageStatic(from data: Data) -> String? {
        if let message = decodeErrorDetail(from: data)?.message, !message.isEmpty {
            return message
        }
        return fallbackBodySnippetStatic(data)
    }

    private static func fallbackBodySnippetStatic(_ data: Data) -> String? {
        guard !data.isEmpty else { return nil }
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        return String(text.prefix(200))
    }
}

extension SkirosAPIClient {
    public func respondToPage(_ pageID: String, decision: PageDecision) async -> PageResponseResult {
        guard pageID.utf8.count == 32, pageID.allSatisfy({ $0.isASCII && $0.isHexDigit && !$0.isUppercase }),
              !bearerToken.isEmpty else { return .terminal("Invalid page or setup. Close with X.") }
        let request = HTTPRequest(method: "POST", url: baseURL.appending(path: "v1/mobile/page/respond"),
            headers: ["Authorization": "Bearer " + bearerToken, "Content-Type": "application/json"],
            body: try? JSONEncoder().encode(["pageId": pageID, "state": decision.rawValue]), timeoutInterval: 10)
        guard let response = try? await http.send(request) else { return .retry }
        struct Receipt: Decodable {
            let pageId: String?
            let state: String?
            let error: SkirosErrorEnvelope.Detail?
        }
        let receipt = try? JSONDecoder().decode(Receipt.self, from: response.body)
        switch response.statusCode {
        case 200:
            guard receipt?.pageId == pageID, receipt?.state == decision.rawValue, receipt?.error == nil else { return .retry }
            return .confirmed
        case 409:
            guard receipt?.pageId == pageID, receipt?.error?.code == "page_conflict" else { return .retry }
            switch receipt?.state {
            case "accepted": return .terminal("Already accepted. Close with X.")
            case "declined": return .terminal("Already declined. Close with X.")
            case "canceled": return .terminal("This page was canceled. Close with X.")
            case "expired": return .terminal("This page expired. Close with X.")
            default: return .retry
            }
        case 404:
            return receipt?.error?.code == "page_not_found" ? .terminal("Page not found. Close with X.") : .retry
        case 422: return .terminal("The server rejected this response. Close with X.")
        case 401, 403: return .terminal("Check your server setup. Close with X.")
        case 300...399: return .terminal("Server redirect blocked. Close with X.")
        default: return .retry
        }
    }
}
