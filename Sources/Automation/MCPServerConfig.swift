import Darwin
import Foundation
import Security

enum MCPConfigError: LocalizedError, Equatable {
    case invalidBindAddress(String)
    case emptyBindAddresses
    case invalidPort(Int)
    case tokenGenerationFailed(OSStatus)
    case emptyTokenFile(String)

    var errorDescription: String? {
        switch self {
        case .invalidBindAddress(let address):
            "Refusing unsafe or invalid MCP bind address: '\(address)'. Only explicit IP literals (never 0.0.0.0 or ::) are allowed."
        case .emptyBindAddresses:
            "At least one explicit MCP bind address is required."
        case .invalidPort(let port):
            "Invalid MCP port: \(port). Expected 1...65535."
        case .tokenGenerationFailed(let status):
            "Failed to generate MCP bearer token (OSStatus \(status))."
        case .emptyTokenFile(let path):
            "MCP token file at \(path) is empty."
        }
    }
}

/// Runtime configuration and Bearer token security for Automation's embedded MCP HTTP server.
struct MCPServerConfig: Equatable, Sendable {
    static let defaultPort: UInt16 = 43127
    static let portDefaultsKey = "mcpPort"
    static let bindAddressesDefaultsKey = "mcpBindAddresses"
    static let tokenFileDefaultsKey = "mcpTokenFile"

    var machine: Machine
    var port: UInt16
    var bindAddresses: [String]
    var tokenFileURL: URL
    var bearerToken: String

    /// Loads config for the current machine, validating bind addresses and loading/creating the `0600` token file.
    static func load(
        defaults: UserDefaults = .standard,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        machineOverride: Machine? = nil
    ) throws -> MCPServerConfig {
        let machine = machineOverride ?? Machine.resolve(defaults: defaults)

        let rawPort: Int
        if let envPort = environment["AUTOMATION_MCP_PORT"], let parsed = Int(envPort.trimmingCharacters(in: .whitespaces)) {
            rawPort = parsed
        } else if defaults.object(forKey: portDefaultsKey) != nil {
            rawPort = defaults.integer(forKey: portDefaultsKey)
        } else {
            rawPort = Int(defaultPort)
        }
        guard (1...65535).contains(rawPort) else {
            throw MCPConfigError.invalidPort(rawPort)
        }

        let rawBinds: [String]
        if let envBind = environment["AUTOMATION_MCP_BIND"], !envBind.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            rawBinds = envBind.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
        } else if let storedBinds = defaults.stringArray(forKey: bindAddressesDefaultsKey), !storedBinds.isEmpty {
            rawBinds = storedBinds.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        } else {
            rawBinds = machine.defaultMCPBindAddresses
        }
        let validatedBinds = try validateBindAddresses(rawBinds)

        let tokenURL: URL
        if let envToken = environment["AUTOMATION_MCP_TOKEN_FILE"], !envToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            tokenURL = URL(fileURLWithPath: (envToken as NSString).expandingTildeInPath)
        } else if let storedToken = defaults.string(forKey: tokenFileDefaultsKey), !storedToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            tokenURL = URL(fileURLWithPath: (storedToken as NSString).expandingTildeInPath)
        } else {
            tokenURL = defaultTokenFileURL(homeDirectory: homeDirectory)
        }

        let token = try loadOrCreateToken(at: tokenURL, homeDirectory: homeDirectory)
        return MCPServerConfig(
            machine: machine,
            port: UInt16(rawPort),
            bindAddresses: validatedBinds,
            tokenFileURL: tokenURL,
            bearerToken: token
        )
    }

    static func defaultTokenFileURL(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        homeDirectory
            .appendingPathComponent(".local/state/automation-mcp", isDirectory: true)
            .appendingPathComponent("token", isDirectory: false)
    }

    /// Validates that every bind address is a concrete, non-wildcard IPv4 or IPv6 literal.
    static func validateBindAddresses(_ addresses: [String]) throws -> [String] {
        var result: [String] = []
        var seen: Set<String> = []
        for raw in addresses {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, isAllowedBindIP(trimmed) else {
                throw MCPConfigError.invalidBindAddress(raw)
            }
            if seen.insert(trimmed).inserted {
                result.append(trimmed)
            }
        }
        guard !result.isEmpty else {
            throw MCPConfigError.emptyBindAddresses
        }
        return result
    }

    /// Accepts only explicit IPv4/IPv6 addresses and strictly rejects `0.0.0.0`, `::`, and hostnames.
    static func isAllowedBindIP(_ address: String) -> Bool {
        var v4 = in_addr()
        if inet_pton(AF_INET, address, &v4) == 1 {
            return v4.s_addr != INADDR_ANY
        }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, address, &v6) == 1 {
            let bytes = withUnsafeBytes(of: &v6) { Array($0) }
            return bytes.contains(where: { $0 != 0 })
        }
        return false
    }

    /// Reads the token file, seeding from legacy bridge/host token files if present (to avoid unnecessary secret rotation),
    /// or generates a fresh 32-byte random hex token with `0600` permissions.
    static func loadOrCreateToken(
        at tokenURL: URL,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) throws -> String {
        let fm = FileManager.default
        if fm.fileExists(atPath: tokenURL.path) {
            try enforcePrivatePermissions(on: tokenURL)
            let raw = try String(contentsOf: tokenURL, encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !raw.isEmpty else {
                throw MCPConfigError.emptyTokenFile(tokenURL.path)
            }
            return raw
        }

        // Reuse an existing local bridge/host token if this is the default path so paired clients stay connected.
        if tokenURL.standardizedFileURL == defaultTokenFileURL(homeDirectory: homeDirectory).standardizedFileURL {
            let legacyCandidates = [
                homeDirectory.appendingPathComponent(".local/state/apple-mcp-bridge/token"),
                homeDirectory.appendingPathComponent(".local/state/apple-mcp-host/token"),
            ]
            for candidate in legacyCandidates where fm.fileExists(atPath: candidate.path) {
                if let existing = try? String(contentsOf: candidate, encoding: .utf8)
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                   !existing.isEmpty
                {
                    try writeTokenAtomically(existing, to: tokenURL)
                    return existing
                }
            }
        }

        let generated = try generateRandomHexToken(byteCount: 32)
        try writeTokenAtomically(generated, to: tokenURL)
        return generated
    }

    static func generateRandomHexToken(byteCount: Int = 32) throws -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        let status = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        guard status == errSecSuccess else {
            throw MCPConfigError.tokenGenerationFailed(status)
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    private static func writeTokenAtomically(_ token: String, to url: URL) throws {
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)

        let data = Data((token + "\n").utf8)
        let tmp = dir.appendingPathComponent(".token.\(UUID().uuidString)")
        let fd = open(tmp.path, O_WRONLY | O_CREAT | O_EXCL, S_IRUSR | S_IWUSR)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var wroteAll = false
        defer {
            close(fd)
            if !wroteAll { unlink(tmp.path) }
        }
        try data.withUnsafeBytes { rawBuf in
            var remaining = rawBuf.count
            var ptr = rawBuf.baseAddress!
            while remaining > 0 {
                let written = write(fd, ptr, remaining)
                if written < 0 {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                remaining -= written
                ptr = ptr.advanced(by: written)
            }
        }
        guard fchmod(fd, S_IRUSR | S_IWUSR) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        wroteAll = true
        guard rename(tmp.path, url.path) == 0 else {
            unlink(tmp.path)
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        try enforcePrivatePermissions(on: url)
    }

    private static func enforcePrivatePermissions(on url: URL) throws {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        if let perms = attrs[.posixPermissions] as? Int, (perms & 0o077) != 0 {
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
    }

    /// Verifies `Authorization: Bearer <token>` using constant-time byte comparison.
    static func isAuthorized(authorizationHeader: String?, expectedToken: String) -> Bool {
        guard let header = authorizationHeader else { return false }
        let trimmed = header.trimmingCharacters(in: .whitespaces)
        guard trimmed.count > 7 else { return false }
        let prefixEnd = trimmed.index(trimmed.startIndex, offsetBy: 7)
        guard trimmed[..<prefixEnd].lowercased() == "bearer " else { return false }
        let supplied = String(trimmed[prefixEnd...]).trimmingCharacters(in: .whitespaces)
        return constantTimeEquals(Data(supplied.utf8), Data(expectedToken.utf8))
    }

    static func constantTimeEquals(_ a: Data, _ b: Data) -> Bool {
        let maxLen = max(a.count, b.count)
        guard maxLen > 0 else { return false }
        var diff: UInt8 = a.count == b.count ? 0 : 1
        for i in 0..<maxLen {
            let lhs: UInt8 = i < a.count ? a[i] : 0
            let rhs: UInt8 = i < b.count ? b[i] : 0
            diff |= (lhs ^ rhs)
        }
        return diff == 0
    }
}
