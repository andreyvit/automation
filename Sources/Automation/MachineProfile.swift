import Foundation
import SystemConfiguration

/// Per-machine identity for host-specific behavior in Automation.
///
/// Stored in `UserDefaults` under `machine` and seeded once from the Mac's local host name
/// (`acrux`, `flame`, etc.), so it can be inspected or overridden with:
/// `defaults write com.andreyvit.Automation machine flame`
enum Machine: Equatable, Hashable, Sendable {
    case acrux
    case flame
    case other(String)

    static let defaultsKey = "machine"

    init(rawName: String) {
        let normalized = Self.normalize(rawName)
        switch normalized {
        case "acrux": self = .acrux
        case "flame": self = .flame
        default: self = .other(normalized.isEmpty ? "unknown" : normalized)
        }
    }

    var name: String {
        switch self {
        case .acrux: "acrux"
        case .flame: "flame"
        case .other(let value): value
        }
    }

    /// Host-specific MCP HTTP bind addresses. Never includes wildcard addresses (`0.0.0.0` or `::`).
    var defaultMCPBindAddresses: [String] {
        switch self {
        case .flame:
            return ["127.0.0.1", "100.107.51.26"]
        case .acrux, .other:
            return ["127.0.0.1"]
        }
    }

    static func normalize(_ value: String) -> String {
        var s = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let dot = s.firstIndex(of: ".") {
            s = String(s[..<dot])
        }
        return s
    }

    /// Detects the local machine name from macOS LocalHostName, falling back to `ProcessInfo.hostName`.
    static func detectHostName() -> String {
        if let local = SCDynamicStoreCopyLocalHostName(nil) as String? {
            let normalized = normalize(local)
            if !normalized.isEmpty { return normalized }
        }
        let host = normalize(ProcessInfo.processInfo.hostName)
        return host.isEmpty ? "unknown" : host
    }

    /// Resolves the active machine from `UserDefaults`, seeding `defaultsKey` once on first run.
    static func resolve(defaults: UserDefaults = .standard, hostName: () -> String = detectHostName) -> Machine {
        if let stored = defaults.string(forKey: defaultsKey) {
            let normalized = normalize(stored)
            if !normalized.isEmpty {
                return Machine(rawName: normalized)
            }
        }
        let detected = normalize(hostName())
        let finalName = detected.isEmpty ? "unknown" : detected
        defaults.set(finalName, forKey: defaultsKey)
        return Machine(rawName: finalName)
    }
}
