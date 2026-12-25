import Foundation

// MARK: - Bot Resolution & Validation (Finding 4)

public enum UrgentAlertBotResolution: Sendable, Equatable {
    case matched(BotProfile)
    case unknownBot(botId: String)

    public var validationErrorMessage: String? {
        switch self {
        case .matched:
            return nil
        case .unknownBot(let botId):
            return "No configured bot matches '\(botId)'."
        }
    }
}

// MARK: - Multi-Alert Queue & Cache (Findings 4, 7, 8)

public struct QueuedUrgentAlert: Sendable, Equatable, Identifiable {
    public let alert: UrgentAlert
    public let pendingAction: UrgentAlertAction

    public var id: String { alert.id }

    public init(alert: UrgentAlert, pendingAction: UrgentAlertAction) {
        self.alert = alert
        self.pendingAction = pendingAction
    }
}

public enum UrgentAlertPresentationEffect: Sendable, Equatable {
    case queued
    case presentCard(alert: UrgentAlert, bot: BotProfile?)
    case presentValidationError(alert: UrgentAlert, message: String)
    case switchAndReadAloud(alert: UrgentAlert, bot: BotProfile, isAutomatic: Bool)
    case switchAndReplyByVoice(alert: UrgentAlert, bot: BotProfile)
}

/// Pure-Swift urgent alert queue, bounded recent-alert cache, and bot-validation coordinator.
///
/// Guarantees:
/// - Only botId routes alerts. MobileConfig uses local placeholders for T3 metadata.
/// - **Finding 7:** Stores queued alerts in an ordered per-ID list preserving multiple alerts per bot
///   and each alert's requested `UrgentAlertAction`. Explicit user notification actions (`.readAloud` /
///   `.replyByVoice`) are honored rather than silently dropped. Dismissing an active alert removes ONLY
///   that `alert.id` and promotes the next queued alert for that bot without deleting newer alerts.
/// - **Finding 8:** Caches the most recent 50 received alerts by `alert.id` so ID-only deep links
///   (`automationmobile://bot/<id>?alert=<alertId>`) recover the known `title`/`body`/`threadId`/`environmentId`.
public struct UrgentAlertStore: Sendable, Equatable {
    public static let defaultMaxCachedAlerts = 50

    public private(set) var activeAlert: UrgentAlert?
    public private(set) var activeValidationError: String?
    public private(set) var queuedAlerts: [QueuedUrgentAlert] = []

    private let maxCachedAlerts: Int
    private var recentAlertOrder: [String] = []
    private var recentAlertsById: [String: UrgentAlert] = [:]

    public init(maxCachedAlerts: Int = UrgentAlertStore.defaultMaxCachedAlerts) {
        self.maxCachedAlerts = max(1, maxCachedAlerts)
    }

    public var unreadBotIds: Set<String> {
        Set(queuedAlerts.map(\.alert.botId))
    }

    public func cachedAlert(id: String) -> UrgentAlert? {
        recentAlertsById[id]
    }

    public var cachedAlertCount: Int {
        recentAlertsById.count
    }

    // MARK: - Bot Validation

    public static func resolveBot(for alert: UrgentAlert, in bots: [BotProfile]) -> UrgentAlertBotResolution {
        guard let bot = bots.first(where: { $0.id == alert.botId }) else {
            return .unknownBot(botId: alert.botId)
        }
        return .matched(bot)
    }

    // MARK: - Passive Foreground Arrival (`willPresent`)

    @discardableResult
    public mutating func receivePassiveForeground(
        _ rawAlert: UrgentAlert,
        isVoiceSessionActive: Bool,
        isSpeaking: Bool,
        activeBotId: String?,
        bots: [BotProfile]
    ) -> UrgentAlertPresentationEffect {
        let alert = resolveAndCache(rawAlert)
        // Retries and E2 → E1 upgrades update the same card.
        if let current = activeAlert, current.id == alert.id, current.botId == alert.botId {
            activeAlert = alert
            return .presentCard(alert: alert, bot: bots.first { $0.id == alert.botId })
        }
        let behavior = UrgentAlertRoutingPolicy.deliveryBehavior(
            isVoiceSessionActive: isVoiceSessionActive,
            isSpeaking: isSpeaking,
            activeBotId: activeBotId,
            alertBotId: alert.botId
        )

        // Never interrupt speaking, active session on another bot, another bot's screen,
        // or an already visible alert card.
        if behavior == .showPillDotAndQueueCard || activeBotId != alert.botId || activeAlert != nil {
            enqueue(alert: alert, action: .openCard)
            return .queued
        }

        removeFromQueue(alertId: alert.id)
        activeAlert = alert
        let resolution = Self.resolveBot(for: alert, in: bots)
        if let error = resolution.validationErrorMessage {
            activeValidationError = error
            return .presentValidationError(alert: alert, message: error)
        }
        activeValidationError = nil
        if case .matched(let bot) = resolution {
            return .presentCard(alert: alert, bot: bot)
        }
        return .presentCard(alert: alert, bot: nil)
    }

    /// Reconcile delivered pushes before acknowledging an existing card. E1 can
    /// replace E2 under the same alert ID, even if an old E2 retry arrived later.
    public mutating func pendingPageOnOpen(
        delivered: [UrgentAlert], openedAt: Date, bots: [BotProfile],
        isStopped: (String) -> Bool
    ) -> UrgentAlert? {
        var newest: [String: UrgentAlert] = [:]
        for alert in delivered where alert.pageId != nil && alert.receivedAt <= openedAt {
            guard case .matched = Self.resolveBot(for: alert, in: bots) else { continue }
            if let other = newest[alert.id], !Self.supersedes(alert, other) { continue }
            newest[alert.id] = alert
        }

        var unseen: UrgentAlert?
        for alert in newest.values {
            guard let id = alert.pageId else { continue }
            let queued = queuedAlerts.first { $0.id == alert.id }
            let current = activeAlert.flatMap { $0.id == alert.id ? $0 : nil }
            if let known = current ?? queued?.alert ?? cachedAlert(id: alert.id), known.pageId != nil {
                guard known.botId == alert.botId, known.pageId != id, Self.supersedes(alert, known) else { continue }
            }
            guard !isStopped(id) else { continue }
            if current != nil {
                activeAlert = resolveAndCache(alert)
                activeValidationError = nil
            } else if let queued {
                let updated = resolveAndCache(alert)
                enqueue(alert: updated, action: queued.pendingAction)
            } else if alert.receivedAt > (unseen?.receivedAt ?? .distantPast) {
                unseen = alert
            }
        }
        if let current = activeAlert, let id = current.pageId, !isStopped(id) { return current }
        return unseen
    }

    private static func supersedes(_ incoming: UrgentAlert, _ existing: UrgentAlert) -> Bool {
        if incoming.level == "E1" && existing.level == "E2" { return true }
        if incoming.level == "E2" && existing.level == "E1" { return false }
        return incoming.receivedAt > existing.receivedAt
    }

    // MARK: - Explicit User Tap / Action / Deep Link

    @discardableResult
    public mutating func receiveUserAction(
        _ rawAlert: UrgentAlert,
        action: UrgentAlertAction,
        isVoiceSessionActive: Bool,
        isSpeaking: Bool,
        isCapturingAudio: Bool,
        activeBotId: String?,
        outputRoute: AudioOutputRouteKind,
        bots: [BotProfile]
    ) -> UrgentAlertPresentationEffect {
        let alert = resolveAndCache(rawAlert)
        let resolution = Self.resolveBot(for: alert, in: bots)

        guard case .matched(let bot) = resolution else {
            let message = resolution.validationErrorMessage ?? "Alert target does not match any configured bot."
            preserveCurrentActiveInQueueIfDifferent(incomingId: alert.id)
            removeFromQueue(alertId: alert.id)
            activeAlert = alert
            activeValidationError = message
            return .presentValidationError(alert: alert, message: message)
        }

        switch action {
        case .readAloud:
            // Explicit user notification action ("Read aloud"): honor immediately without swallowing!
            preserveCurrentActiveInQueueIfDifferent(incomingId: alert.id)
            removeFromQueue(alertId: alert.id)
            activeAlert = alert
            activeValidationError = nil
            return .switchAndReadAloud(alert: alert, bot: bot, isAutomatic: false)

        case .replyByVoice:
            // Explicit user notification action ("Reply by voice"): switch cleanly & listen!
            preserveCurrentActiveInQueueIfDifferent(incomingId: alert.id)
            removeFromQueue(alertId: alert.id)
            activeAlert = alert
            activeValidationError = nil
            return .switchAndReplyByVoice(alert: alert, bot: bot)

        case .openCard:
            let behavior = UrgentAlertRoutingPolicy.deliveryBehavior(
                isVoiceSessionActive: isVoiceSessionActive,
                isSpeaking: isSpeaking,
                activeBotId: activeBotId,
                alertBotId: alert.botId
            )

            if behavior == .showPillDotAndQueueCard {
                enqueue(alert: alert, action: .openCard)
                return .queued
            }

            preserveCurrentActiveInQueueIfDifferent(incomingId: alert.id)
            removeFromQueue(alertId: alert.id)
            activeAlert = alert
            activeValidationError = nil

            let shouldAutoRead = UrgentAlertRoutingPolicy.shouldAutoReadOnTap(
                outputRoute: outputRoute,
                action: .openCard
            )
            // Never auto-read over an active mic capture!
            if shouldAutoRead && !isCapturingAudio && !isSpeaking {
                return .switchAndReadAloud(alert: alert, bot: bot, isAutomatic: true)
            }
            return .presentCard(alert: alert, bot: bot)
        }
    }

    // MARK: - Bot Switching & Dismissal

    /// Pops the oldest queued alert for `botId` and surfaces it as `activeAlert`,
    /// preserving any current undismissed active alert and any additional queued alerts.
    public mutating func revealNextQueuedAlert(forBotId botId: String, bots: [BotProfile]) -> QueuedUrgentAlert? {
        guard let index = queuedAlerts.firstIndex(where: { $0.alert.botId == botId }) else {
            return nil
        }
        let item = queuedAlerts.remove(at: index)
        preserveCurrentActiveInQueueIfDifferent(incomingId: item.alert.id)
        activeAlert = item.alert
        activeValidationError = Self.resolveBot(for: item.alert, in: bots).validationErrorMessage
        return item
    }

    /// Dismisses ONLY the current `activeAlert` (by ID) and promotes the next queued alert
    /// for the same bot (if any). Newer queued alerts for this bot and all alerts for other bots
    /// are NEVER deleted.
    @discardableResult
    public mutating func dismissActiveAlert(bots: [BotProfile]) -> QueuedUrgentAlert? {
        guard let current = activeAlert else { return nil }
        removeFromQueue(alertId: current.id)
        activeAlert = nil
        activeValidationError = nil

        // Promote the next queued alert for the same bot if one is waiting.
        if let nextIndex = queuedAlerts.firstIndex(where: { $0.alert.botId == current.botId }) {
            let next = queuedAlerts.remove(at: nextIndex)
            activeAlert = next.alert
            activeValidationError = Self.resolveBot(for: next.alert, in: bots).validationErrorMessage
            return next
        }
        return nil
    }

    // MARK: - Private Cache & Queue Helpers

    private mutating func resolveAndCache(_ incoming: UrgentAlert) -> UrgentAlert {
        // Visible and queued cards can outlive the bounded recent-alert cache.
        if incoming.level == "E2" {
            let current = activeAlert.flatMap { $0.id == incoming.id ? $0 : nil }
            let known = current ?? queuedAlerts.first { $0.id == incoming.id }?.alert ?? recentAlertsById[incoming.id]
            if let known, known.botId == incoming.botId, known.level == "E1" { return known }
        }
        let merged: UrgentAlert
        if let existing = recentAlertsById[incoming.id],
           Self.cachedDestinationMatches(existing: existing, incoming: incoming) {
            let title = nonEmpty(incoming.title) ?? existing.title
            let body = nonEmpty(incoming.body) ?? existing.body
            let threadId = nonEmpty(incoming.threadId) ?? existing.threadId
            let environmentId = nonEmpty(incoming.environmentId) ?? existing.environmentId
            let deepLink = incoming.deepLink ?? existing.deepLink
            let interruptionLevel = nonEmpty(incoming.interruptionLevel) ?? existing.interruptionLevel
            merged = UrgentAlert(
                id: incoming.id,
                botId: incoming.botId,
                pageId: incoming.pageId ?? existing.pageId,
                level: incoming.level ?? existing.level,
                environmentId: environmentId,
                threadId: threadId,
                title: title,
                body: body,
                deepLink: deepLink,
                receivedAt: incoming.receivedAt,
                interruptionLevel: interruptionLevel
            )
        } else {
            merged = incoming
        }

        if recentAlertsById[merged.id] == nil {
            recentAlertOrder.append(merged.id)
        } else if let existingIndex = recentAlertOrder.firstIndex(of: merged.id) {
            recentAlertOrder.remove(at: existingIndex)
            recentAlertOrder.append(merged.id)
        }
        recentAlertsById[merged.id] = merged

        while recentAlertOrder.count > maxCachedAlerts {
            let evicted = recentAlertOrder.removeFirst()
            recentAlertsById.removeValue(forKey: evicted)
        }
        return merged
    }

    private static func cachedDestinationMatches(existing: UrgentAlert, incoming: UrgentAlert) -> Bool {
        existing.botId == incoming.botId &&
            (existing.pageId == nil || incoming.pageId == nil || existing.pageId == incoming.pageId)
    }

    private mutating func enqueue(alert: UrgentAlert, action: UrgentAlertAction) {
        if let index = queuedAlerts.firstIndex(where: { $0.alert.id == alert.id }) {
            let existingAction = queuedAlerts[index].pendingAction
            let mergedAction = (action == .openCard) ? existingAction : action
            queuedAlerts[index] = QueuedUrgentAlert(alert: alert, pendingAction: mergedAction)
        } else {
            queuedAlerts.append(QueuedUrgentAlert(alert: alert, pendingAction: action))
        }
    }

    private mutating func preserveCurrentActiveInQueueIfDifferent(incomingId: String) {
        guard let current = activeAlert, current.id != incomingId else { return }
        if !queuedAlerts.contains(where: { $0.alert.id == current.id }) {
            queuedAlerts.insert(QueuedUrgentAlert(alert: current, pendingAction: .openCard), at: 0)
        }
    }

    private mutating func removeFromQueue(alertId: String) {
        queuedAlerts.removeAll { $0.alert.id == alertId }
    }

    private func nonEmpty(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

// MARK: - Cold-Launch Notification Buffer (Finding 10)

/// Buffers APNs tokens, APNs errors, passive foreground arrivals (`willPresent`), and explicit
/// user notification responses (`didReceive`) that arrive before `AppState` finishes binding,
/// keeping passive arrivals strictly separate from user-tapped actions.
public struct ColdLaunchNotificationBuffer: Sendable, Equatable {
    public struct DrainedEvents: Sendable, Equatable {
        public let deviceToken: Data?
        public let registrationErrorMessage: String?
        public let passiveForegroundAlerts: [UrgentAlert]
        public let userAlertActions: [QueuedUrgentAlert]
    }

    private var pendingDeviceToken: Data?
    private var pendingRegistrationErrorMessage: String?
    private var pendingPassiveForegroundAlerts: [UrgentAlert] = []
    private var pendingUserAlertActions: [QueuedUrgentAlert] = []

    public init() {}

    public mutating func bufferDeviceToken(_ token: Data) {
        pendingDeviceToken = token
        pendingRegistrationErrorMessage = nil
    }

    public mutating func bufferRegistrationError(_ message: String) {
        pendingRegistrationErrorMessage = message
    }

    public mutating func bufferPassiveForegroundAlert(_ alert: UrgentAlert) {
        if let index = pendingPassiveForegroundAlerts.firstIndex(where: { $0.id == alert.id }) {
            pendingPassiveForegroundAlerts[index] = alert
        } else {
            pendingPassiveForegroundAlerts.append(alert)
        }
    }

    public mutating func bufferUserAlertAction(_ alert: UrgentAlert, action: UrgentAlertAction) {
        let item = QueuedUrgentAlert(alert: alert, pendingAction: action)
        if let index = pendingUserAlertActions.firstIndex(where: { $0.id == alert.id }) {
            pendingUserAlertActions[index] = item
        } else {
            pendingUserAlertActions.append(item)
        }
    }

    public mutating func drain() -> DrainedEvents {
        let events = DrainedEvents(
            deviceToken: pendingDeviceToken,
            registrationErrorMessage: pendingRegistrationErrorMessage,
            passiveForegroundAlerts: pendingPassiveForegroundAlerts,
            userAlertActions: pendingUserAlertActions
        )
        pendingDeviceToken = nil
        pendingRegistrationErrorMessage = nil
        pendingPassiveForegroundAlerts.removeAll()
        pendingUserAlertActions.removeAll()
        return events
    }
}

/// Only a cold launch or return from background can acknowledge a displayed page.
/// Losing focus (e.g. Control Center) invalidates an open without rearming it.
public struct UrgentAlertOpen: Equatable, Sendable {
    public private(set) var openedAt: Date?
    public private(set) var candidate: String?
    private var armed = true

    public init() {}

    public mutating func activate(at date: Date) {
        guard armed else { return }
        armed = false
        openedAt = date
    }

    public mutating func leave(background: Bool) {
        openedAt = nil
        candidate = nil
        if background { armed = true }
    }

    /// A response or passive arrival already selected a page during activation.
    public mutating func invalidate() {
        armed = false
        leave(background: false)
    }

    public mutating func present(_ alert: UrgentAlert?) {
        guard let openedAt, let alert, alert.receivedAt <= openedAt else { return }
        candidate = alert.pageId
    }

    public mutating func consume(visiblePage: String?) -> String? {
        defer { leave(background: false) }
        return visiblePage == candidate ? candidate : nil
    }
}
