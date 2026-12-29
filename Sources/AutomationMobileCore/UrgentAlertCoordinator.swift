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

private extension UrgentAlert {
    func sameDestination(_ other: UrgentAlert) -> Bool {
        id == other.id && botId == other.botId
    }

    func sameAttempt(_ other: UrgentAlert) -> Bool {
        sameDestination(other) && pageId == other.pageId
    }

    var priority: Int {
        switch level {
        case "E1": 3
        case "E2": 2
        default: pageId == nil ? 0 : 1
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
    // A lower level can be fresh after cancellation, but a page we already
    // saw replaced must not return when its successor stops.
    private var replacedPages: [String] = []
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
        guard let alert = resolveAndCache(rawAlert) else { return .queued }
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

        removeFromQueue(alert)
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
            guard let page = alert.pageId, !replacedPages.contains(page), !isStopped(page) else { continue }
            if let other = newest[alert.id], !Self.supersedes(alert, other) { continue }
            newest[alert.id] = alert
        }

        var unseen: UrgentAlert?
        for alert in newest.values {
            guard let id = alert.pageId else { continue }
            retireStoppedPredecessor(of: alert, bots: bots, isStopped: isStopped)
            let queued = queuedAlerts.first { $0.alert.sameDestination(alert) }
            let current = activeAlert.flatMap { $0.sameDestination(alert) ? $0 : nil }
            if let known = current ?? queued?.alert ?? cachedAlert(id: alert.id), known.sameDestination(alert), known.pageId != nil {
                guard known.pageId != id, Self.supersedes(alert, known) else { continue }
            }
            if current != nil {
                guard let updated = resolveAndCache(alert) else { continue }
                activeAlert = updated
                activeValidationError = nil
            } else if queued != nil {
                guard let updated = resolveAndCache(alert) else { continue }
                enqueue(alert: updated, action: .openCard)
            } else if alert.receivedAt > (unseen?.receivedAt ?? .distantPast) {
                unseen = alert
            }
        }
        if let current = activeAlert, let id = current.pageId, !isStopped(id) { return current }
        return unseen
    }

    public func wasReplaced(_ id: String) -> Bool { replacedPages.contains(id) }

    public func hasReplacement(for alert: UrgentAlert, delivered: [UrgentAlert]) -> Bool {
        guard let id = alert.pageId, !wasReplaced(id) else { return true }
        let known = [activeAlert, cachedAlert(id: alert.id)].compactMap { $0 } + queuedAlerts.map(\.alert)
        return (known + delivered).contains {
            $0.sameDestination(alert) && $0.pageId != nil && $0.pageId != id &&
                (Self.supersedes($0, alert) || $0.receivedAt > alert.receivedAt)
        }
    }

    private static func supersedes(_ incoming: UrgentAlert, _ existing: UrgentAlert) -> Bool {
        if incoming.priority != existing.priority { return incoming.priority > existing.priority }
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
        guard let alert = resolveAndCache(rawAlert) else { return .queued }
        let resolution = Self.resolveBot(for: alert, in: bots)

        guard case .matched(let bot) = resolution else {
            let message = resolution.validationErrorMessage ?? "Alert target does not match any configured bot."
            preserveCurrentActiveInQueueIfDifferent(from: alert)
            removeFromQueue(alert)
            activeAlert = alert
            activeValidationError = message
            return .presentValidationError(alert: alert, message: message)
        }

        switch action {
        case .readAloud:
            // Explicit user notification action ("Read aloud"): honor immediately without swallowing!
            preserveCurrentActiveInQueueIfDifferent(from: alert)
            removeFromQueue(alert)
            activeAlert = alert
            activeValidationError = nil
            return .switchAndReadAloud(alert: alert, bot: bot, isAutomatic: false)

        case .replyByVoice:
            // Explicit user notification action ("Reply by voice"): switch cleanly & listen!
            preserveCurrentActiveInQueueIfDifferent(from: alert)
            removeFromQueue(alert)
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

            preserveCurrentActiveInQueueIfDifferent(from: alert)
            removeFromQueue(alert)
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
        preserveCurrentActiveInQueueIfDifferent(from: item.alert)
        activeAlert = item.alert
        activeValidationError = Self.resolveBot(for: item.alert, in: bots).validationErrorMessage
        return item
    }

    private var promotedAlert: UrgentAlert?
    private var acknowledgeAfter: ContinuousClock.Instant?

    public func canAcknowledge(_ displayed: UrgentAlert, now: ContinuousClock.Instant = .now) -> Bool {
        guard activeAlert == displayed else { return false }
        if displayed == promotedAlert, let acknowledgeAfter { return now >= acknowledgeAfter }
        return true
    }

    /// Acknowledging a notification hides its card but leaves sibling reply actions valid.
    public mutating func dismissPage(_ page: String, bots: [BotProfile]) {
        queuedAlerts.removeAll { $0.alert.pageId == page }
        if activeAlert?.pageId == page { dismissActiveAlert(bots: bots) }
    }

    /// Dismisses ONLY the current `activeAlert` (by ID) and promotes the next queued alert
    /// for the same bot (if any). Newer queued alerts for this bot and all alerts for other bots
    /// are NEVER deleted.
    @discardableResult
    public mutating func dismissActiveAlert(bots: [BotProfile], now: ContinuousClock.Instant = .now) -> QueuedUrgentAlert? {
        guard let current = activeAlert else { return nil }
        removeFromQueue(current)
        activeAlert = nil
        activeValidationError = nil

        promotedAlert = nil
        acknowledgeAfter = nil
        // Promote the next queued alert for the same bot if one is waiting.
        if let nextIndex = queuedAlerts.firstIndex(where: { $0.alert.botId == current.botId }) {
            let next = queuedAlerts.remove(at: nextIndex)
            activeAlert = next.alert
            // Don't let the second half of a double tap acknowledge a different page.
            promotedAlert = next.alert
            acknowledgeAfter = now + .milliseconds(600)
            activeValidationError = Self.resolveBot(for: next.alert, in: bots).validationErrorMessage
            return next
        }
        return nil
    }

    // MARK: - Private Cache & Queue Helpers

    public var knownPages: Set<String> {
        var ids = Set(recentAlertsById.values.compactMap(\.pageId))
        ids.formUnion(queuedAlerts.compactMap { $0.alert.pageId })
        if let page = activeAlert?.pageId { ids.insert(page) }
        return ids
    }

    /// Keep acknowledged cards readable until another attempt replaces them.
    public mutating func retireStoppedPredecessor(
        of incoming: UrgentAlert, bots: [BotProfile], isStopped: (String) -> Bool
    ) {
        guard let page = incoming.pageId, !replacedPages.contains(page) else { return }
        let known = [activeAlert, recentAlertsById[incoming.id]].compactMap { $0 } + queuedAlerts.map(\.alert)
        for old in known where old.id == incoming.id {
            if let id = old.pageId, id != page, isStopped(id) {
                cancelUrgentPage(id, bots: bots)
            }
        }
    }

    public mutating func cancelUrgentPage(_ page: String, bots: [BotProfile]) {
        rememberReplacement(page)
        queuedAlerts.removeAll { $0.alert.pageId == page }
        for key in recentAlertOrder where recentAlertsById[key]?.pageId == page {
            recentAlertsById.removeValue(forKey: key)
        }
        recentAlertOrder.removeAll { recentAlertsById[$0] == nil }
        if activeAlert?.pageId == page { dismissActiveAlert(bots: bots) }
    }

    private mutating func rememberReplacement(_ page: String) {
        guard !replacedPages.contains(page) else { return }
        replacedPages.append(page)
        if replacedPages.count > maxCachedAlerts { replacedPages.removeFirst() }
    }

    private mutating func resolveAndCache(_ incoming: UrgentAlert) -> UrgentAlert? {
        if let page = incoming.pageId, replacedPages.contains(page) { return nil }
        // A bare link retrieves the whole card. Never combine text from
        // a legacy notification or link with a different attempt's ID.
        let current = activeAlert.flatMap { $0.sameDestination(incoming) ? $0 : nil }
        let cached = recentAlertsById[incoming.id].flatMap { $0.sameDestination(incoming) ? $0 : nil }
        let known = current ?? queuedAlerts.first { $0.alert.sameDestination(incoming) }?.alert ?? cached
        if let known, known.pageId != incoming.pageId {
            if incoming.pageId == nil && incoming.title.isEmpty && incoming.body.isEmpty { return known }
            guard Self.supersedes(incoming, known) else { return nil }
            // Explicit actions and immediately visible upgrades must also
            // retire a queued predecessor.
            if let page = known.pageId { rememberReplacement(page) }
            removeFromQueue(known)
        }
        let merged: UrgentAlert
        if let existing = known, existing.sameAttempt(incoming) {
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
                legacyWake: incoming.legacyWake,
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

    private mutating func enqueue(alert: UrgentAlert, action: UrgentAlertAction) {
        if let index = queuedAlerts.firstIndex(where: { $0.alert.sameDestination(alert) }) {
            let existingAction = queuedAlerts[index].pendingAction
            let mergedAction = action == .openCard && queuedAlerts[index].alert.sameAttempt(alert) ? existingAction : action
            queuedAlerts[index] = QueuedUrgentAlert(alert: alert, pendingAction: mergedAction)
        } else {
            queuedAlerts.append(QueuedUrgentAlert(alert: alert, pendingAction: action))
        }
    }

    private mutating func preserveCurrentActiveInQueueIfDifferent(from incoming: UrgentAlert) {
        guard let current = activeAlert, !current.sameDestination(incoming) else { return }
        if !queuedAlerts.contains(where: { $0.alert.sameAttempt(current) }) {
            queuedAlerts.insert(QueuedUrgentAlert(alert: current, pendingAction: .openCard), at: 0)
        }
    }

    private mutating func removeFromQueue(_ alert: UrgentAlert) {
        queuedAlerts.removeAll { $0.alert.sameAttempt(alert) }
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
        if let index = pendingPassiveForegroundAlerts.firstIndex(where: { $0.sameAttempt(alert) }) {
            pendingPassiveForegroundAlerts[index] = alert
        } else {
            pendingPassiveForegroundAlerts.append(alert)
        }
    }

    public mutating func bufferUserAlertAction(_ alert: UrgentAlert, action: UrgentAlertAction) {
        let item = QueuedUrgentAlert(alert: alert, pendingAction: action)
        if let index = pendingUserAlertActions.firstIndex(where: { $0.alert.sameAttempt(alert) }) {
            pendingUserAlertActions[index] = item
        } else {
            pendingUserAlertActions.append(item)
        }
    }

    public mutating func cancelUrgentPage(_ page: String) {
        pendingPassiveForegroundAlerts.removeAll { $0.pageId == page }
        pendingUserAlertActions.removeAll { $0.alert.pageId == page }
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
