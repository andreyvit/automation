import Foundation

// MARK: - Enrollment Errors

public enum MobileEnrollmentError: Error, Sendable, Equatable, LocalizedError {
    case invalidEnrollmentURL(String)
    case insecureHostScheme(String)
    case invalidHost(String)
    case missingQueryParameter(String)
    case duplicateOrContradictoryQueryParameter(String)
    case invalidOTPCode(String)

    public var errorDescription: String? {
        switch self {
        case .invalidEnrollmentURL(let reason):
            return "Invalid enrollment link: \(reason)"
        case .insecureHostScheme(let scheme):
            return "Automation Server enrollment requires HTTPS (refusing '\(scheme)://')."
        case .invalidHost(let reason):
            return "Invalid Automation Server host: \(reason)"
        case .missingQueryParameter(let name):
            return "Enrollment link is missing required '\(name)' parameter."
        case .duplicateOrContradictoryQueryParameter(let name):
            return "Enrollment link contains duplicate or contradictory '\(name)' parameters."
        case .invalidOTPCode(let reason):
            return "Invalid enrollment code: \(reason)"
        }
    }
}

// MARK: - Origin Pinning

/// Canonical HTTP(S) origin (`scheme + host + effectivePort`) used for strict origin pinning.
public struct MobileOrigin: Sendable, Equatable, Hashable {
    public let scheme: String
    public let host: String
    public let effectivePort: Int

    public init?(url: URL) {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.user == nil,
              components.password == nil,
              components.percentEncodedUser == nil,
              components.percentEncodedPassword == nil,
              components.fragment == nil,
              components.percentEncodedFragment == nil,
              let scheme = components.scheme?.lowercased(),
              (scheme == "https" || scheme == "http"),
              let host = components.host?.lowercased(),
              !host.isEmpty
        else {
            return nil
        }

        let defaultPort = (scheme == "https") ? 443 : 80
        let port = components.port ?? defaultPort
        guard (1...65535).contains(port) else {
            return nil
        }

        self.scheme = scheme
        self.host = host
        self.effectivePort = port
    }

    public var canonicalString: String {
        let defaultPort = (scheme == "https") ? 443 : 80
        let formattedHost = host.contains(":") ? "[\(host)]" : host
        if effectivePort == defaultPort {
            return "\(scheme)://\(formattedHost)"
        }
        return "\(scheme)://\(formattedHost):\(effectivePort)"
    }
}

// MARK: - Crockford Base32 OTP Code Validation

/// Validates and normalizes 8-character Crockford base32 enrollment OTP codes (`XXXX-XXXX`).
///
/// Alphabet: `0123456789ABCDEFGHJKMNPQRSTVWXYZ` (strictly excludes `I`, `L`, `O`, `U`).
public enum MobileEnrollmentCode {
    public static let length = 8
    public static let alphabet: Set<Character> = Set("0123456789ABCDEFGHJKMNPQRSTVWXYZ")

    /// Strips ASCII hyphens and whitespace, validates ASCII-only characters BEFORE uppercasing
    /// (preventing Unicode case-folding expansions like `ß` -> `SS` or Kelvin `K` -> `K`),
    /// enforces length (8) and Crockford base32 alphabet (strictly rejecting `I`, `L`, `O`, `U`),
    /// and returns canonical `XXXX-XXXX`.
    ///
    /// Never includes raw user input in thrown error descriptions so OTPs cannot leak into logs.
    public static func normalize(_ raw: String) throws -> String {
        var upperASCIIBytes: [UInt8] = []
        upperASCIIBytes.reserveCapacity(Self.length)

        for scalar in raw.unicodeScalars {
            if scalar == "-" || CharacterSet.whitespacesAndNewlines.contains(scalar) {
                continue
            }
            guard scalar.isASCII else {
                throw MobileEnrollmentError.invalidOTPCode(
                    "Code must use ASCII Crockford base32 characters only (letters I, L, O, and U are not allowed)."
                )
            }
            var byte = UInt8(scalar.value)
            if byte >= 97 && byte <= 122 { // 'a'...'z'
                byte -= 32
            }
            upperASCIIBytes.append(byte)
        }

        guard !upperASCIIBytes.isEmpty else {
            throw MobileEnrollmentError.invalidOTPCode("Code cannot be empty.")
        }
        guard upperASCIIBytes.count == Self.length else {
            throw MobileEnrollmentError.invalidOTPCode("Code must be exactly 8 characters (XXXX-XXXX).")
        }

        let cleaned = String(decoding: upperASCIIBytes, as: UTF8.self)
        for char in cleaned {
            guard Self.alphabet.contains(char) else {
                throw MobileEnrollmentError.invalidOTPCode(
                    "Code must use Crockford base32 characters only (letters I, L, O, and U are not allowed)."
                )
            }
        }
        let prefix = cleaned.prefix(4)
        let suffix = cleaned.suffix(4)
        return "\(prefix)-\(suffix)"
    }

    /// Uppercases ONLY ASCII `'a'...'z'` characters, leaving all non-ASCII characters untouched
    /// so UI fields never silently expand Unicode characters like `ß` -> `SS` before validation.
    public static func uppercaseASCIIOnly(_ raw: String) -> String {
        var result = String.UnicodeScalarView()
        result.reserveCapacity(raw.unicodeScalars.count)
        for scalar in raw.unicodeScalars {
            if scalar.value >= 97 && scalar.value <= 122,
               let upper = UnicodeScalar(scalar.value - 32) {
                result.append(upper)
            } else {
                result.append(scalar)
            }
        }
        return String(result)
    }

    /// Returns a display-masked version (`••••-XXXX`) suitable for confirmation UI when desired.
    public static func masked(_ canonicalCode: String) -> String {
        guard canonicalCode.count >= 4 else { return "••••-••••" }
        return "••••-\(canonicalCode.suffix(4))"
    }
}

// MARK: - Enrollment Link & Form Parser

/// Validated Automation Server enrollment input from either an `automationmobile://enroll?...`
/// deep link / QR code or manual form entry (`host` + `code`).
public struct MobileEnrollInput: Sendable, Equatable, Identifiable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let deepLinkScheme = "automationmobile"
    public static let deepLinkHost = "enroll"

    public let baseURL: URL
    public let code: String

    public var id: String { baseURL.absoluteString }

    public init(baseURL: URL, code: String) {
        self.baseURL = baseURL
        self.code = code
    }

    /// Redacts the OTP code so string interpolation or diagnostics never log enrollment secrets.
    public var description: String {
        "MobileEnrollInput(host: \(baseURL.absoluteString), code: <redacted>)"
    }

    public var debugDescription: String {
        description
    }

    /// Parses an `automationmobile://enroll?host=<percent-encoded HTTPS baseURL>&code=XXXX-XXXX` URL.
    public static func parse(url: URL) throws -> MobileEnrollInput {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw MobileEnrollmentError.invalidEnrollmentURL("Malformed URL.")
        }
        guard components.scheme?.lowercased() == Self.deepLinkScheme else {
            throw MobileEnrollmentError.invalidEnrollmentURL("Expected '\(Self.deepLinkScheme)://' scheme.")
        }
        guard components.host?.lowercased() == Self.deepLinkHost else {
            throw MobileEnrollmentError.invalidEnrollmentURL("Expected '\(Self.deepLinkScheme)://\(Self.deepLinkHost)' link.")
        }
        guard components.user == nil,
              components.password == nil,
              components.percentEncodedUser == nil,
              components.percentEncodedPassword == nil else {
            throw MobileEnrollmentError.invalidEnrollmentURL("Link must not include credentials.")
        }
        guard components.fragment == nil, components.percentEncodedFragment == nil else {
            throw MobileEnrollmentError.invalidEnrollmentURL("Link must not include a fragment.")
        }
        guard components.path.isEmpty || components.path == "/" else {
            throw MobileEnrollmentError.invalidEnrollmentURL("Unexpected path in enrollment link.")
        }

        let queryItems = components.queryItems ?? []
        let rawHost = try extractSingleRequiredParam(name: "host", from: queryItems)
        let rawCode = try extractSingleRequiredParam(name: "code", from: queryItems)

        let normalizedHost = try normalizeHTTPSOrigin(rawHost, requireExplicitHTTPS: true)
        let normalizedCode = try MobileEnrollmentCode.normalize(rawCode)
        return MobileEnrollInput(baseURL: normalizedHost, code: normalizedCode)
    }

    /// Parses an `automationmobile://enroll?...` string from QR scan or clipboard.
    public static func parse(urlString: String) throws -> MobileEnrollInput {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let url = URL(string: trimmed) else {
            throw MobileEnrollmentError.invalidEnrollmentURL("Input is not a valid enrollment URL.")
        }
        return try parse(url: url)
    }

    /// Parses manual form entry (`host` + 8-char OTP `code`).
    public static func parse(host: String, code: String) throws -> MobileEnrollInput {
        let normalizedHost = try normalizeHTTPSOrigin(host, requireExplicitHTTPS: false)
        let normalizedCode = try MobileEnrollmentCode.normalize(code)
        return MobileEnrollInput(baseURL: normalizedHost, code: normalizedCode)
    }

    /// Validates an HTTPS-only server origin, rejecting embedded credentials, fragments,
    /// query parameters, and non-root paths, then normalizes via `SetupBundle.normalizeOriginURL`.
    public static func normalizeHTTPSOrigin(
        _ raw: String,
        requireExplicitHTTPS: Bool = true
    ) throws -> URL {
        try normalizeOrigin(
            raw,
            requireExplicitScheme: requireExplicitHTTPS,
            allowInsecureHTTP: false
        )
    }

    /// Internal shared validator used by both `MobileEnrollInput` (HTTPS-only) and
    /// `SkirosAPIClient` (allowing `http` ONLY when `allowInsecureHTTPForTesting == true`).
    static func normalizeOrigin(
        _ raw: String,
        requireExplicitScheme: Bool,
        allowInsecureHTTP: Bool
    ) throws -> URL {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw MobileEnrollmentError.invalidHost("Server URL cannot be empty.")
        }
        guard !trimmed.contains(where: \.isWhitespace) else {
            throw MobileEnrollmentError.invalidHost("Server URL must not contain whitespace.")
        }

        let candidateString: String
        if trimmed.contains("://") {
            candidateString = trimmed
        } else {
            guard !requireExplicitScheme else {
                throw MobileEnrollmentError.invalidHost("Server URL must start with https://.")
            }
            let normalizedViaBundle: URL
            do {
                normalizedViaBundle = try SetupBundle.normalizeOriginURL(trimmed)
            } catch {
                throw MobileEnrollmentError.invalidHost("Malformed server URL.")
            }
            let inferredScheme = normalizedViaBundle.scheme?.lowercased() ?? "https"
            candidateString = "\(inferredScheme)://\(trimmed)"
        }

        guard let rawComponents = URLComponents(string: candidateString),
              let rawScheme = rawComponents.scheme?.lowercased(),
              !rawScheme.isEmpty
        else {
            throw MobileEnrollmentError.invalidHost("Malformed server URL.")
        }

        if rawScheme != "https" {
            if allowInsecureHTTP && rawScheme == "http" {
                // Permitted solely for explicit test harnesses.
            } else {
                throw MobileEnrollmentError.insecureHostScheme(rawScheme)
            }
        }

        guard rawComponents.user == nil,
              rawComponents.password == nil,
              rawComponents.percentEncodedUser == nil,
              rawComponents.percentEncodedPassword == nil else {
            throw MobileEnrollmentError.invalidHost("Server URL must not contain embedded credentials.")
        }
        guard rawComponents.fragment == nil, rawComponents.percentEncodedFragment == nil else {
            throw MobileEnrollmentError.invalidHost("Server URL must not contain a fragment.")
        }
        guard rawComponents.query == nil, rawComponents.percentEncodedQuery == nil else {
            throw MobileEnrollmentError.invalidHost("Server URL must not contain query parameters.")
        }
        guard rawComponents.path.isEmpty || rawComponents.path == "/" else {
            throw MobileEnrollmentError.invalidHost("Server URL must not contain a path.")
        }
        guard let rawHost = rawComponents.host, !rawHost.isEmpty else {
            throw MobileEnrollmentError.invalidHost("Server URL is missing a hostname.")
        }

        let normalized: URL
        do {
            normalized = try SetupBundle.normalizeOriginURL(candidateString)
        } catch {
            throw MobileEnrollmentError.invalidHost("Malformed server URL.")
        }

        guard var finalComponents = URLComponents(url: normalized, resolvingAgainstBaseURL: false),
              let finalScheme = finalComponents.scheme?.lowercased(),
              (finalScheme == "https" || (allowInsecureHTTP && finalScheme == "http")),
              let finalHost = finalComponents.host,
              !finalHost.isEmpty
        else {
            throw MobileEnrollmentError.invalidHost("Malformed server URL.")
        }

        finalComponents.scheme = finalScheme
        finalComponents.host = finalHost.lowercased()
        finalComponents.path = ""
        finalComponents.query = nil
        finalComponents.fragment = nil

        guard let finalURL = finalComponents.url,
              MobileOrigin(url: finalURL) != nil else {
            throw MobileEnrollmentError.invalidHost("Malformed server URL.")
        }
        return finalURL
    }

    private static func extractSingleRequiredParam(
        name: String,
        from items: [URLQueryItem]
    ) throws -> String {
        let lowerName = name.lowercased()
        let matching = items.filter { $0.name.lowercased() == lowerName }
        guard !matching.isEmpty else {
            throw MobileEnrollmentError.missingQueryParameter(name)
        }
        guard matching.count == 1 else {
            throw MobileEnrollmentError.duplicateOrContradictoryQueryParameter(name)
        }
        let value = matching[0].value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !value.isEmpty else {
            throw MobileEnrollmentError.missingQueryParameter(name)
        }
        return value
    }
}

// MARK: - Enrollment Wire Models

/// Request body for `POST /v1/mobile/enroll` (no `Authorization` header).
public struct MobileEnrollRequest: Codable, Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    public let code: String
    public let installationID: String
    public let deviceName: String

    public init(code: String, installationID: String, deviceName: String) {
        self.code = code
        self.installationID = installationID
        self.deviceName = deviceName
    }

    public var description: String {
        "MobileEnrollRequest(installationID: \(installationID), deviceName: \(deviceName), code: <redacted>)"
    }

    public var debugDescription: String {
        description
    }
}

/// Auth-only response body for `POST /v1/mobile/enroll` (`200 OK`, `Cache-Control: no-store`).
/// Followed immediately by `GET /v1/mobile/config` using `skirosToken` as the Bearer token.
public struct MobileEnrollResponse: Codable, Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    public let installationID: String
    public let skirosToken: String

    public init(installationID: String, skirosToken: String) {
        self.installationID = installationID
        self.skirosToken = skirosToken
    }

    public var description: String {
        "MobileEnrollResponse(installationID: \(installationID), skirosToken: <redacted>)"
    }

    public var debugDescription: String {
        description
    }
}
