import Foundation

// MARK: - Widget Snapshot Models

/// Compact, privacy-safe bot summary shared between the main app and WidgetKit
/// through the App Group container (`group.com.andreyvit.AutomationMobile`).
public struct WidgetBotItem: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let monogram: String
    public let symbolName: String
    public let accentHex: String
    public let pinned: Bool

    public init(
        id: String,
        name: String,
        monogram: String,
        symbolName: String,
        accentHex: String,
        pinned: Bool
    ) {
        self.id = id
        self.name = name
        self.monogram = monogram
        self.symbolName = symbolName
        self.accentHex = accentHex
        self.pinned = pinned
    }

    public init(from bot: BotProfile, symbolName: String? = nil) {
        self.id = bot.id
        self.name = bot.name
        self.monogram = Self.makeMonogram(from: bot.name)
        self.symbolName = symbolName ?? Self.defaultSymbolName(for: bot)
        self.accentHex = bot.accentHex
        self.pinned = bot.pinned
    }

    /// Generates a crisp 1–2 character monogram suitable for Liquid Glass and tinted widgets.
    public static func makeMonogram(from name: String) -> String {
        let words = name
            .split { $0.isWhitespace || $0 == "-" || $0 == "_" }
            .map(String.init)
            .filter { !$0.isEmpty }
        guard let first = words.first else { return "?" }
        if words.count >= 2,
           let c1 = first.first,
           let c2 = words[1].first {
            return "\(c1)\(c2)".uppercased()
        }
        if let c1 = first.first {
            return String(c1).uppercased()
        }
        return "?"
    }

    /// Selects a clean SF Symbol based on bot profile attributes without relying on personal names.
    public static func defaultSymbolName(for bot: BotProfile) -> String {
        if bot.turnPolicy == .patient {
            return "book.closed.fill"
        }
        let lower = bot.name.lowercased()
        if lower.contains("plan") || lower.contains("coord") || lower.contains("sched") {
            return "sparkles"
        }
        if lower.contains("journal") || lower.contains("note") || lower.contains("reflect") {
            return "book.closed.fill"
        }
        if lower.contains("support") || lower.contains("help") || lower.contains("ops") {
            return "waveform"
        }
        if lower.contains("research") || lower.contains("search") || lower.contains("study") {
            return "magnifyingglass"
        }
        return "bubble.left.and.bubble.right.fill"
    }
}

/// Snapshot persisted as JSON inside the shared App Group so the Medium 3-bot widget
/// renders up-to-date configured bots offline and on cold boot.
public struct WidgetSnapshot: Codable, Sendable, Equatable {
    public static let appGroupIdentifier = "group.com.andreyvit.AutomationMobile"
    public static let snapshotFileName = "widget-snapshot.json"

    public let bots: [WidgetBotItem]
    public let updatedAt: Date

    public init(bots: [WidgetBotItem], updatedAt: Date = Date()) {
        self.bots = bots
        self.updatedAt = updatedAt
    }

    /// Creates a snapshot from the app's configured `BotProfile` list.
    public static func from(bots: [BotProfile], updatedAt: Date = Date()) -> WidgetSnapshot {
        let items = bots.map { WidgetBotItem(from: $0) }
        return WidgetSnapshot(bots: items, updatedAt: updatedAt)
    }

    /// Synthetic placeholder bots used for WidgetKit previews and before onboarding completes.
    public static var syntheticFallback: WidgetSnapshot {
        WidgetSnapshot(
            bots: [
                WidgetBotItem(
                    id: "planner",
                    name: "Planner",
                    monogram: "P",
                    symbolName: "sparkles",
                    accentHex: "#3B82F6",
                    pinned: true
                ),
                WidgetBotItem(
                    id: "journal",
                    name: "Journal",
                    monogram: "J",
                    symbolName: "book.closed.fill",
                    accentHex: "#10B981",
                    pinned: true
                ),
                WidgetBotItem(
                    id: "support",
                    name: "Support",
                    monogram: "S",
                    symbolName: "waveform",
                    accentHex: "#F59E0B",
                    pinned: true
                ),
            ],
            updatedAt: Date(timeIntervalSince1970: 1_760_000_000)
        )
    }

    /// Returns up to 3 pinned bots (falling back to the first 3 bots, or synthetic fallback if empty).
    public var displayBots: [WidgetBotItem] {
        let pinned = bots.filter(\.pinned)
        let source = pinned.isEmpty ? bots : pinned
        if source.isEmpty {
            return Self.syntheticFallback.bots
        }
        return Array(source.prefix(3))
    }

    // MARK: - JSON Encoding / Persistence

    public func encodeJSONData() throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }

    public static func decodeJSONData(_ data: Data) throws -> WidgetSnapshot {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(WidgetSnapshot.self, from: data)
    }

    public func save(to fileURL: URL, fileManager: FileManager = .default) throws {
        let directory = fileURL.deletingLastPathComponent()
        if !fileManager.fileExists(atPath: directory.path) {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let data = try encodeJSONData()
        try data.write(to: fileURL, options: [.atomic])
    }

    /// Loads a snapshot from `fileURL`, gracefully falling back to `syntheticFallback`
    /// when missing, corrupt, or containing zero bots.
    public static func load(from fileURL: URL, fileManager: FileManager = .default) -> WidgetSnapshot {
        guard fileManager.fileExists(atPath: fileURL.path),
              let data = try? Data(contentsOf: fileURL),
              let decoded = try? decodeJSONData(data),
              !decoded.bots.isEmpty else {
            return .syntheticFallback
        }
        return decoded
    }

    public static func snapshotFileURL(
        appGroupIdentifier: String = appGroupIdentifier,
        fileManager: FileManager = .default
    ) -> URL? {
        guard let containerURL = fileManager.containerURL(
            forSecurityApplicationGroupIdentifier: appGroupIdentifier
        ) else {
            return nil
        }
        return containerURL.appendingPathComponent(snapshotFileName, isDirectory: false)
    }

    @discardableResult
    public func saveToAppGroup(
        appGroupIdentifier: String = appGroupIdentifier,
        fileManager: FileManager = .default
    ) throws -> Bool {
        guard let url = Self.snapshotFileURL(
            appGroupIdentifier: appGroupIdentifier,
            fileManager: fileManager
        ) else {
            return false
        }
        try save(to: url, fileManager: fileManager)
        return true
    }

    public static func loadFromAppGroup(
        appGroupIdentifier: String = appGroupIdentifier,
        fileManager: FileManager = .default
    ) -> WidgetSnapshot {
        guard let url = snapshotFileURL(
            appGroupIdentifier: appGroupIdentifier,
            fileManager: fileManager
        ) else {
            return .syntheticFallback
        }
        return load(from: url, fileManager: fileManager)
    }

    public static func clear(at fileURL: URL, fileManager: FileManager = .default) throws {
        guard fileManager.fileExists(atPath: fileURL.path) else { return }
        try fileManager.removeItem(at: fileURL)
    }

    @discardableResult
    public static func clearFromAppGroup(
        appGroupIdentifier: String = appGroupIdentifier,
        fileManager: FileManager = .default
    ) throws -> Bool {
        guard let url = snapshotFileURL(
            appGroupIdentifier: appGroupIdentifier,
            fileManager: fileManager
        ) else {
            return false
        }
        try clear(at: url, fileManager: fileManager)
        return true
    }
}

// MARK: - Widget & Action Button Deep Links

public enum WidgetDeepLink: Sendable, Equatable {
    case talkToBot(botId: String)
    case actionButton

    public static let actionButtonHost = "action-button"

    /// Canonical deep link used by the Medium 3-bot Home Screen widget:
    /// `automationmobile://bot/<botId>?action=talk`
    public static func talkToBotURL(botId: String) -> URL? {
        let trimmed = botId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("/") else { return nil }
        var components = URLComponents()
        components.scheme = UrgentAlert.deepLinkScheme
        components.host = "bot"
        components.path = "/\(trimmed)"
        components.queryItems = [URLQueryItem(name: "action", value: "talk")]
        return components.url
    }

    /// Canonical deep link for triggering the Action Button flow:
    /// `automationmobile://action-button`
    public static var actionButtonURL: URL {
        URL(string: "\(UrgentAlert.deepLinkScheme)://\(actionButtonHost)")!
    }

    /// Parses widget and Action Button deep links (`automationmobile://bot/<botId>?action=talk`
    /// and `automationmobile://action-button`).
    public static func parse(_ url: URL) -> WidgetDeepLink? {
        if UrgentAlertParser.isActionButtonDeepLink(url) {
            return .actionButton
        }
        if let botId = UrgentAlertParser.parseTalkToBotDeepLink(url) {
            return .talkToBot(botId: botId)
        }
        return nil
    }
}

public extension UrgentAlertParser {
    /// Parses `automationmobile://bot/<botId>?action=talk` deep links.
    /// Rejects malformed URLs, multi-segment paths, or contradictory `action` query parameters.
    static func parseTalkToBotDeepLink(_ url: URL) -> String? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == UrgentAlert.deepLinkScheme,
              components.host?.lowercased() == "bot" else {
            return nil
        }

        let segments = components.path
            .split(separator: "/", omittingEmptySubsequences: true)
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard segments.count == 1 else {
            return nil
        }

        let actionValues = (components.queryItems ?? [])
            .filter { $0.name.lowercased() == "action" }
            .compactMap { $0.value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
        guard !actionValues.isEmpty, actionValues.allSatisfy({ $0 == "talk" }) else {
            return nil
        }
        return segments[0]
    }

    /// Matches `automationmobile://action-button` (with empty or `/` path).
    static func isActionButtonDeepLink(_ url: URL) -> Bool {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == UrgentAlert.deepLinkScheme,
              components.host?.lowercased() == WidgetDeepLink.actionButtonHost else {
            return false
        }
        let trimmedPath = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return trimmedPath.isEmpty
    }
}
