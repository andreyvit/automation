import Foundation

// MARK: - Urgent Alert Models

/// An urgent Time Sensitive alert delivered from a T3 bot via Automation Server APNs
/// or opened via an `automationmobile://bot/<botId>?alert=<alertId>` deep link.
public struct UrgentAlert: Sendable, Equatable, Codable, Identifiable {
    public static let timeSensitiveInterruptionLevel = "time-sensitive"
    public static let notificationCategoryIdentifier = "URGENT_BOT_ALERT"
    public static let categoryIdentifier = notificationCategoryIdentifier
    public static let acknowledgeActionIdentifier = "ACKNOWLEDGE"
    public static let readAloudActionIdentifier = "READ_ALOUD"
    public static let replyByVoiceActionIdentifier = "REPLY_BY_VOICE"
    public static let deepLinkScheme = "automationmobile"

    public let id: String
    public let pageId: String?
    // Legacy wakeId-only pushes can be silenced but cannot receive a decision.
    let legacyWake: Bool?
    public var decisionPageID: String? { legacyWake == true ? nil : pageId }
    public let level: String?
    public let botId: String
    public let environmentId: String?
    public let threadId: String?
    public let title: String
    public let body: String
    public let deepLink: URL?
    public let receivedAt: Date
    public let interruptionLevel: String

    public init(
        id: String,
        botId: String,
        pageId: String? = nil,
        legacyWake: Bool? = nil,
        level: String? = nil,
        environmentId: String? = nil,
        threadId: String? = nil,
        title: String,
        body: String,
        deepLink: URL? = nil,
        receivedAt: Date = Date(),
        interruptionLevel: String = UrgentAlert.timeSensitiveInterruptionLevel
    ) {
        self.id = id
        self.pageId = pageId
        self.legacyWake = legacyWake
        self.level = level
        self.botId = botId
        self.environmentId = environmentId
        self.threadId = threadId
        self.title = title
        self.body = body
        self.deepLink = deepLink
        self.receivedAt = receivedAt
        self.interruptionLevel = interruptionLevel
    }

    /// Natural spoken text used when reading the urgent alert aloud.
    public var spokenSummary: String {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedBody = body.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedTitle.isEmpty {
            return trimmedBody
        }
        if trimmedBody.isEmpty {
            return trimmedTitle
        }
        if trimmedBody.lowercased().hasPrefix(trimmedTitle.lowercased()) {
            return trimmedBody
        }
        return "\(trimmedTitle). \(trimmedBody)"
    }
}

/// User action taken on an urgent push notification or deep link.
public enum UrgentAlertAction: String, Sendable, Equatable, Codable {
    case openCard
    case readAloud
    case replyByVoice

    public static let defaultNotificationActionIdentifier = "com.apple.UNNotificationDefaultActionIdentifier"
    public static let dismissNotificationActionIdentifier = "com.apple.UNNotificationDismissActionIdentifier"

    /// Maps a `UNNotificationResponse.actionIdentifier` to an `UrgentAlertAction`.
    /// Silent actions never open a card.
    public static func from(notificationActionIdentifier identifier: String) -> UrgentAlertAction? {
        switch identifier {
        case dismissNotificationActionIdentifier, UrgentAlert.acknowledgeActionIdentifier, "AWAKE":
            return nil
        case UrgentAlert.readAloudActionIdentifier:
            return .readAloud
        case UrgentAlert.replyByVoiceActionIdentifier:
            return .replyByVoice
        case defaultNotificationActionIdentifier:
            return .openCard
        default:
            return .openCard
        }
    }
}

// MARK: - Urgent Alert Parser

public enum UrgentAlertParser {
    /// Builds a canonical `automationmobile://bot/<botId>?alert=<alertId>` deep link URL.
    public static func makeDeepLink(
        botId: String,
        alertId: String,
        threadId: String? = nil,
        environmentId: String? = nil,
        title: String? = nil,
        body: String? = nil
    ) -> URL? {
        let trimmedBotId = botId.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedAlertId = alertId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedBotId.isEmpty,
              !trimmedBotId.contains("/"),
              !trimmedAlertId.isEmpty else {
            return nil
        }

        var components = URLComponents()
        components.scheme = UrgentAlert.deepLinkScheme
        components.host = "bot"
        components.path = "/\(trimmedBotId)"

        var queryItems = [URLQueryItem(name: "alert", value: trimmedAlertId)]
        if let threadId = nonEmptyTrimmed(threadId) {
            queryItems.append(URLQueryItem(name: "threadId", value: threadId))
        }
        if let environmentId = nonEmptyTrimmed(environmentId) {
            queryItems.append(URLQueryItem(name: "environmentId", value: environmentId))
        }
        if let title = nonEmptyTrimmed(title) {
            queryItems.append(URLQueryItem(name: "title", value: title))
        }
        if let body = nonEmptyTrimmed(body) {
            queryItems.append(URLQueryItem(name: "body", value: body))
        }
        components.queryItems = queryItems
        return components.url
    }

    /// Parses an `automationmobile://bot/<botId>?alert=<alertId>` deep link (with optional
    /// `title`, `body`, `threadId`, and `environmentId` query parameters).
    /// Rejects invalid schemes, invalid hosts, empty/multi-segment `botId`, or missing `alert`.
    public static func parseDeepLink(_ url: URL, receivedAt: Date = Date()) -> UrgentAlert? {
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
        let botId = segments[0]

        let queryItems = components.queryItems ?? []
        guard let alertIdResult = strictQueryValue(in: queryItems, keys: ["alert", "alertId", "alert_id"]),
              let alertId = alertIdResult else {
            return nil
        }

        guard let titleResult = strictQueryValue(in: queryItems, keys: ["title"]),
              let bodyResult = strictQueryValue(in: queryItems, keys: ["body"]),
              let threadIdResult = strictQueryValue(in: queryItems, keys: ["threadId", "thread_id"]),
              let environmentIdResult = strictQueryValue(in: queryItems, keys: ["environmentId", "environment_id"]) else {
            return nil
        }
        let title = titleResult ?? ""
        let body = bodyResult ?? ""
        let threadId = threadIdResult
        let environmentId = environmentIdResult

        return UrgentAlert(
            id: alertId,
            botId: botId,
            environmentId: environmentId,
            threadId: threadId,
            title: title,
            body: body,
            deepLink: url,
            receivedAt: receivedAt,
            interruptionLevel: UrgentAlert.timeSensitiveInterruptionLevel
        )
    }

    /// Parses a plain bot selection deep link (`automationmobile://bot/<botId>`), with or without query items.
    public static func parseBotDeepLink(_ url: URL) -> String? {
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
        return segments[0]
    }

    /// Parses an APNs `userInfo` payload matching `docs/mobile-server-contract.md` §4.
    /// Supports both camelCase (`alertId`, `botId`, `threadId`, `environmentId`, `deepLink`)
    /// and snake_case (`alert_id`, `bot_id`, `thread_id`, `environment_id`, `deep_link`) keys.
    ///
    /// Strictly validates:
    /// - `aps.interruption-level == "time-sensitive"` (rejects `"active"`, `"passive"`, `"critical"`, missing, or unknown)
    /// - Only normal urgent alerts and validated emergency wake-ups.
    /// - When `deepLink` is present, rejects invalid/untrusted URLs or contradictory `botId`/`alertId`/`threadId`/`environmentId`.
    public static func parseAPNsUserInfo(
        _ userInfo: [AnyHashable: Any],
        receivedAt: Date = Date()
    ) -> UrgentAlert? {
        guard let aps = dictionaryValue(userInfo["aps"]) else {
            return nil
        }

        // Strict M1 Time Sensitive & category validation (Finding 9).
        guard let interruptionLevel = nonEmptyTrimmed(aps["interruption-level"] as? String),
              interruptionLevel == UrgentAlert.timeSensitiveInterruptionLevel else {
            return nil
        }
        guard userInfo["canceled"] as? Bool != true,
              let category = nonEmptyTrimmed(aps["category"] as? String),
              category == UrgentAlert.categoryIdentifier || category == "WAKE_UP" else { return nil }

        let page = PagerDelivery(userInfo)
        if category == "WAKE_UP" || userInfo["pageId"] != nil || userInfo["wakeId"] != nil {
            guard page != nil else { return nil }
        }

        let rawTitle: String?
        let rawBody: String?
        if let alertDict = dictionaryValue(aps["alert"]) {
            rawTitle = nonEmptyTrimmed(alertDict["title"] as? String)
            rawBody = nonEmptyTrimmed(alertDict["body"] as? String)
        } else if let alertString = nonEmptyTrimmed(aps["alert"] as? String) {
            rawTitle = nonEmptyTrimmed(stringValue(in: userInfo, keys: ["title"]))
            rawBody = alertString
        } else {
            return nil
        }

        let title = rawTitle ?? ""
        let body = rawBody ?? ""
        guard !body.isEmpty else {
            return nil
        }

        guard let rawDeepLinkResult = strictStringValue(in: userInfo, keys: ["deepLink", "deep_link"]) else {
            return nil
        }
        let rawDeepLink = rawDeepLinkResult
        let parsedDeepLinkURL: URL?
        let deepLinkAlert: UrgentAlert?
        if let rawDeepLink {
            guard let candidateURL = URL(string: rawDeepLink),
                  let parsed = parseDeepLink(candidateURL, receivedAt: receivedAt) else {
                return nil
            }
            parsedDeepLinkURL = candidateURL
            deepLinkAlert = parsed
        } else {
            parsedDeepLinkURL = nil
            deepLinkAlert = nil
        }

        guard let topAlertId = strictStringValue(in: userInfo, keys: ["alertId", "alert_id"]),
              let topBotId = strictStringValue(in: userInfo, keys: ["botId", "bot_id"]),
              let topThreadId = strictStringValue(in: userInfo, keys: ["threadId", "thread_id"]),
              let topEnvironmentId = strictStringValue(in: userInfo, keys: ["environmentId", "environment_id"]) else {
            return nil
        }

        // Reject contradictory routing identifiers between top-level fields and deepLink.
        if let deepLinkAlert {
            if let topAlertId, topAlertId != deepLinkAlert.id {
                return nil
            }
            if let topBotId, topBotId != deepLinkAlert.botId {
                return nil
            }
            if let topThreadId, let linkThreadId = deepLinkAlert.threadId, topThreadId != linkThreadId {
                return nil
            }
            if let topEnvironmentId, let linkEnvironmentId = deepLinkAlert.environmentId,
               topEnvironmentId != linkEnvironmentId {
                return nil
            }
        }

        let alertId = topAlertId ?? deepLinkAlert?.id
        let botId = topBotId ?? deepLinkAlert?.botId

        guard let alertId, let botId, !botId.contains("/") else {
            return nil
        }

        let threadId = topThreadId ?? deepLinkAlert?.threadId
        let environmentId = topEnvironmentId ?? deepLinkAlert?.environmentId

        let resolvedDeepLink = parsedDeepLinkURL ?? makeDeepLink(
            botId: botId,
            alertId: alertId,
            threadId: threadId,
            environmentId: environmentId
        )

        return UrgentAlert(
            id: alertId,
            botId: botId,
            pageId: page?.id,
            legacyWake: page != nil && userInfo["pageId"] == nil ? true : nil,
            level: userInfo["level"] as? String,
            environmentId: environmentId,
            threadId: threadId,
            title: title,
            body: body,
            deepLink: resolvedDeepLink,
            receivedAt: receivedAt,
            interruptionLevel: interruptionLevel
        )
    }

    // MARK: - Private Helpers

    /// Returns `.some(value)` if all present non-empty values across `keys` agree, `.some(nil)` if none exist,
    /// or `nil` if duplicate/alias keys contain contradictory values.
    private static func strictQueryValue(in items: [URLQueryItem], keys: [String]) -> String?? {
        let keySet = Set(keys)
        var resolved: String?
        for item in items where keySet.contains(item.name) {
            guard let value = nonEmptyTrimmed(item.value) else { continue }
            if let existing = resolved, existing != value {
                return nil
            }
            resolved = value
        }
        return .some(resolved)
    }

    /// Returns `.some(value)` if all present non-empty values across `keys` agree, `.some(nil)` if none exist,
    /// or `nil` if camelCase/snake_case alias keys contain contradictory values.
    private static func strictStringValue(in dict: [AnyHashable: Any], keys: [String]) -> String?? {
        var resolved: String?
        for key in keys {
            guard let value = dict[key] as? String, let trimmed = nonEmptyTrimmed(value) else { continue }
            if let existing = resolved, existing != trimmed {
                return nil
            }
            resolved = trimmed
        }
        return .some(resolved)
    }

    private static func stringValue(in dict: [AnyHashable: Any], keys: [String]) -> String? {
        for key in keys {
            if let value = dict[key] as? String, let trimmed = nonEmptyTrimmed(value) {
                return trimmed
            }
        }
        return nil
    }

    private static func dictionaryValue(_ raw: Any?) -> [String: Any]? {
        if let typed = raw as? [String: Any] {
            return typed
        }
        if let anyDict = raw as? [AnyHashable: Any] {
            var converted: [String: Any] = [:]
            for (key, value) in anyDict {
                if let stringKey = key as? String {
                    converted[stringKey] = value
                }
            }
            return converted
        }
        return nil
    }

    private static func nonEmptyTrimmed(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

// MARK: - Routing & Delivery Policy

public enum AudioOutputRouteKind: String, Sendable, Equatable, CaseIterable {
    case phoneSpeaker
    case airPods
    case carBluetooth
    case wiredHeadset
    case unknown
}

public enum UrgentAlertDeliveryBehavior: String, Sendable, Equatable {
    case presentCard
    case showPillDotAndQueueCard
}

public enum UrgentAlertRoutingPolicy {
    /// Decides whether tapping or invoking an urgent alert should immediately read it aloud.
    ///
    /// - `.readAloud`: always `true` (explicit user request).
    /// - `.replyByVoice`: always `false` (switches to bot and opens the mic directly).
    /// - `.openCard`: `true` only on private/in-car routes (`.airPods`, `.carBluetooth`, `.wiredHeadset`),
    ///   and `false` on `.phoneSpeaker` or `.unknown` so tapping a notification in a meeting never
    ///   plays unexpectedly over the phone loudspeaker.
    public static func shouldAutoReadOnTap(
        outputRoute: AudioOutputRouteKind,
        action: UrgentAlertAction
    ) -> Bool {
        switch action {
        case .readAloud:
            return true
        case .replyByVoice:
            return false
        case .openCard:
            switch outputRoute {
            case .airPods, .carBluetooth, .wiredHeadset:
                return true
            case .phoneSpeaker, .unknown:
                return false
            }
        }
    }

    /// Decides how an incoming urgent alert should be surfaced relative to an active voice session.
    ///
    /// - Never interrupts active TTS (`isSpeaking == true`).
    /// - Never yanks an active conversation away from another bot (`isVoiceSessionActive && activeBotId != alertBotId`).
    /// - Presents the urgent alert card when idle or foregrounded on the same bot without speaking.
    public static func deliveryBehavior(
        isVoiceSessionActive: Bool,
        isSpeaking: Bool,
        activeBotId: String?,
        alertBotId: String
    ) -> UrgentAlertDeliveryBehavior {
        if isSpeaking {
            return .showPillDotAndQueueCard
        }
        if isVoiceSessionActive, activeBotId != alertBotId {
            return .showPillDotAndQueueCard
        }
        return .presentCard
    }

    /// Suppresses foreground notification banner sound while TTS is actively speaking.
    public static func shouldSuppressForegroundSound(isSpeaking: Bool) -> Bool {
        isSpeaking
    }

    /// Pure-Swift classifier mapping `AVAudioSession.Port.rawValue` strings and port names
    /// to `AudioOutputRouteKind`.
    ///
    /// Safe by default: ambiguous Bluetooth A2DP/HFP/LE devices (e.g. Bluetooth speakers),
    /// generic USB audio, and line-out default to `.unknown` so private alerts are NEVER
    /// auto-read on shared speakers.
    public static func classifyAudioOutputRoute(
        outputs: [(portType: String, portName: String)]
    ) -> AudioOutputRouteKind {
        guard !outputs.isEmpty else {
            return .unknown
        }

        // 1. Explicit CarAudio port always maps to .carBluetooth.
        if outputs.contains(where: { $0.portType == "CarAudio" }) {
            return .carBluetooth
        }

        // 2. Inspect Bluetooth routes conservatively: reject speakers & unrecognized devices to .unknown.
        var sawAmbiguousBluetooth = false
        for output in outputs {
            switch output.portType {
            case "BluetoothA2DPOutput", "BluetoothHFP", "BluetoothLE", "BluetoothLEOutput":
                let classified = classifyBluetoothPortName(output.portName)
                if classified != .unknown {
                    return classified
                }
                sawAmbiguousBluetooth = true
            default:
                break
            }
        }
        if sawAmbiguousBluetooth {
            return .unknown
        }

        // 3. Dedicated wired headphones only (NOT generic USBAudio or LineOut, which may be speakers/docks).
        if outputs.contains(where: { $0.portType == "Headphones" }) {
            return .wiredHeadset
        }

        // 4. Built-in phone speaker or earpiece receiver.
        if outputs.contains(where: { $0.portType == "Speaker" || $0.portType == "Receiver" }) {
            return .phoneSpeaker
        }

        return .unknown
    }

    private static func classifyBluetoothPortName(_ portName: String) -> AudioOutputRouteKind {
        let lower = portName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return .unknown }

        let tokens = Set(
            lower.split { !$0.isLetter && !$0.isNumber }.map(String.init)
        )

        // Explicit speaker / conference / portable speaker devices NEVER auto-read.
        let speakerSubstrings = [
            "speaker", "soundbar", "homepod", "sonos", "soundlink",
            "boombox", "megaboom", "wonderboom", "marshall", "jbl",
            "beats pill", "partybox", "speakerphone",
        ]
        let speakerTokens: Set<String> = ["speak", "pill", "boom", "soundbar", "homepod", "sonos"]
        if speakerSubstrings.contains(where: { lower.contains($0) }) || !tokens.isDisjoint(with: speakerTokens) {
            return .unknown
        }

        // Explicit personal headphones / earbuds / headsets only (never generic multi-product brands).
        let headphoneSubstrings = [
            "airpods", "earpods", "headphone", "earbud", "headset",
            "powerbeats", "studiobuds", "beats fit", "beats solo", "beats studio", "beats flex",
            "jabra elite", "jabra evolve", "jabra talk",
            "quietcomfort", "wh-1000", "wf-1000",
            "shokz", "openrun", "earpiece",
            "sennheiser momentum", "galaxy buds", "pixel buds",
        ]
        let headphoneTokens: Set<String> = ["buds"]
        if headphoneSubstrings.contains(where: { lower.contains($0) }) || !tokens.isDisjoint(with: headphoneTokens) {
            return .airPods
        }

        // Explicit car hands-free / vehicle Bluetooth systems.
        let carSubstrings = [
            "carplay", "hands-free", "handsfree", "uconnect", "myford",
            "ford sync", "car kit", "car audio", "car bt", "vehicle",
        ]
        let carTokens: Set<String> = ["car", "tesla", "bmw", "toyota", "honda", "audi", "mercedes", "volvo", "porsche", "mazda", "subaru", "lexus", "rivian"]
        if carSubstrings.contains(where: { lower.contains($0) }) || !tokens.isDisjoint(with: carTokens) {
            return .carBluetooth
        }

        // Default ambiguous Bluetooth devices to .unknown (safe: no auto-read).
        return .unknown
    }
}

// MARK: - APNs Helpers

public enum APNsTokenEncoder {
    /// Encodes raw APNs device token bytes as lowercase hexadecimal per `docs/mobile-server-contract.md` §3.
    public static func hexString(from tokenData: Data) -> String {
        tokenData.map { String(format: "%02x", $0) }.joined()
    }
}

public extension APNsEnvironment {
    /// Extracts the `aps-environment` entitlement (`development` → `.sandbox`, `production` → `.production`)
    /// from an iOS `embedded.mobileprovision` CMS/XML blob.
    static func detect(fromMobileProvisionData data: Data) -> APNsEnvironment? {
        guard !data.isEmpty else { return nil }
        let startMarker = Data("<plist".utf8)
        let endMarker = Data("</plist>".utf8)
        guard let startRange = data.range(of: startMarker),
              let endRange = data.range(of: endMarker, in: startRange.lowerBound..<data.endIndex) else {
            return nil
        }

        let plistData = data.subdata(in: startRange.lowerBound..<endRange.upperBound)
        guard let plist = try? PropertyListSerialization.propertyList(
            from: plistData,
            options: [],
            format: nil
        ) as? [String: Any],
              let entitlements = plist["Entitlements"] as? [String: Any],
              let rawEnv = entitlements["aps-environment"] as? String else {
            return nil
        }

        switch rawEnv.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "development":
            return .sandbox
        case "production":
            return .production
        default:
            return nil
        }
    }
}
