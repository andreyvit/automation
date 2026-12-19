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
    case validationFailed(message: String?)
    case serverError(statusCode: Int, message: String?)
    case invalidResponse(String)

    /// Permanent client/configuration errors (`401`/`403`/`422`/missing token/insecure scheme)
    /// should surface clearly to the user and must NOT be hot-retried blindly.
    public var isPermanentClientError: Bool {
        switch self {
        case .invalidURL, .insecureScheme, .missingBearerToken, .invalidParameter, .unauthorized, .validationFailed:
            return true
        case .serverError, .invalidResponse:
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
        case .validationFailed(let message):
            return "Automation Server rejected payload (HTTP 422)\(message.map { ": \($0)" } ?? "")"
        case .serverError(let statusCode, let message):
            return "Automation Server error (HTTP \(statusCode))\(message.map { ": \($0)" } ?? "")"
        case .invalidResponse(let detail):
            return "Invalid Automation Server response: \(detail)"
        }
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

// MARK: - SkirosAPIClient

/// HTTP client for Automation Mobile ↔ Automation Server (`docs/mobile-server-contract.md`).
public struct SkirosAPIClient: Sendable {
    public static let reachabilityTimeout: TimeInterval = 3.0

    public let baseURL: URL
    public let bearerToken: String
    public let allowInsecureHTTPForTesting: Bool
    private let http: any HTTPTransport

    public init(
        baseURL: URL,
        bearerToken: String,
        http: any HTTPTransport = URLSessionHTTPTransport(),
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
        self.http = http
    }

    public init(
        baseURLString: String,
        bearerToken: String,
        http: any HTTPTransport = URLSessionHTTPTransport(),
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
        payload: HealthDayDocument
    ) async throws -> HealthDayUploadResult {
        try await uploadHealthDay(day: day.isoString, payload: payload)
    }

    /// Uploads a daily Health snapshot (`PUT /v1/health/days/{YYYY-MM-DD}`).
    public func uploadHealthDay(
        day: String,
        payload: HealthDayDocument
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

    private func extractErrorMessage(from data: Data) -> String? {
        if let envelope = try? JSONDecoder().decode(SkirosErrorEnvelope.self, from: data),
           let message = envelope.error?.message, !message.isEmpty {
            return message
        }
        return fallbackBodySnippet(data)
    }

    private func fallbackBodySnippet(_ data: Data) -> String? {
        guard !data.isEmpty else { return nil }
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        return String(text.prefix(200))
    }
}
