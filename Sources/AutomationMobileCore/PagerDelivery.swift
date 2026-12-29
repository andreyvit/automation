import Foundation

/// Cancellation may arrive without a routable alert. Only WAKE_UP can arm an alarm.
public struct PagerDelivery: Sendable {
    public let id: String
    public let canceled: Bool
    public let expiry: Date?

    public init?(_ info: [AnyHashable: Any]) {
        guard let category = (info["aps"] as? [String: Any])?["category"] as? String,
              category == UrgentAlert.categoryIdentifier || category == "WAKE_UP",
              let id = (info["pageId"] ?? info["wakeId"]) as? String,
              id.utf8.count == 32, id.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return nil }
        if info["pageId"] != nil, id != id.lowercased() { return nil }
        self.id = id
        canceled = info["canceled"] as? Bool == true
        if category == "WAKE_UP" {
            guard info["wakeId"] as? String == id, let until = info["wakeUntil"] as? NSNumber else { return nil }
            expiry = Date(timeIntervalSince1970: until.doubleValue)
        } else {
            expiry = nil
        }
    }

    public static func acknowledges(_ action: String) -> Bool {
        switch action {
        case "AWAKE", UrgentAlert.acknowledgeActionIdentifier, UrgentAlertAction.defaultNotificationActionIdentifier,
             UrgentAlert.readAloudActionIdentifier, UrgentAlert.replyByVoiceActionIdentifier:
            return true
        default:
            return false
        }
    }

    @MainActor private static var scheduling = Set<String>()

    @MainActor public func ring(
        isStopped: () -> Bool, hasAlarm: () throws -> Bool,
        schedule: (Date) async throws -> Void, cancel: () -> Void,
        now: () -> Date = Date.init
    ) async -> Bool {
        guard !canceled, let expiry, (4...901).contains(expiry.timeIntervalSince(now())),
              Self.scheduling.insert(id).inserted else { return false }
        defer { Self.scheduling.remove(id) }
        do {
            // Fail closed if AlarmKit can't tell us whether this page is already ringing.
            guard !isStopped(), try !hasAlarm(), !isStopped() else { return false }
            // A suspension during the checks can consume the remaining grant.
            // Hand off an absolute date so later delays cannot extend it.
            let ready = now()
            guard (4...901).contains(expiry.timeIntervalSince(ready)) else { return false }
            try await schedule(ready.addingTimeInterval(3))
            if isStopped() || now() >= expiry {
                cancel()
                return false
            }
            return true
        } catch { return false }
    }

    @MainActor public static func retryAck(
        budget: Duration = .seconds(25), interval: Duration = .seconds(2),
        send: (TimeInterval) async -> Bool
    ) async {
        let deadline = ContinuousClock.now + budget
        while !Task.isCancelled {
            let remaining = (deadline - .now).components
            let seconds = Double(remaining.seconds) + Double(remaining.attoseconds) / 1e18
            guard seconds > 0, !(await send(min(seconds, 5))) else { return }
            do { try await Task.sleep(until: min(.now + interval, deadline), clock: .continuous) }
            catch { return }
        }
    }
}

/// Only explicit interactions enqueue a POST. Shared stop markers also include server cancellations.
@MainActor public struct PagerAckOutbox {
    private let defaults: UserDefaults
    private let key = "mobile.pendingPagerAcknowledgements"

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public var ids: [String] { defaults.stringArray(forKey: key) ?? [] }

    public func enqueue(_ id: String) {
        let current = ids
        if !current.contains(id) { defaults.set(current + [id], forKey: key) }
    }

    public func sent(_ id: String) {
        defaults.set(ids.filter { $0 != id }, forKey: key)
    }
}
