import AutomationMobileCore
import Foundation

enum PagerNotification {
    static func process(_ info: [AnyHashable: Any], store: PagerStopStore.Markers = PagerStopStore.markers,
                        now: () -> Date = Date.init, cancelAlarm: (UUID) -> Void,
                        deliver: (Bool) -> Void) {
        guard let delivery = PagerDelivery(info),
              let aps = info["aps"] as? [String: Any],
              let mutable = aps["mutable-content"] as? NSNumber,
              CFGetTypeID(mutable) != CFBooleanGetTypeID(), mutable == 1 else { deliver(false); return }

        if delivery.canceled {
            _ = store.stop(delivery.id)
            if let uuid = PagerStopStore.alarmID(delivery.id) { cancelAlarm(uuid) }
            deliver(false)
            return
        }
        guard info["canceled"] == nil, aps["sound"] == nil,
              let expiry = delivery.expiry,
              UrgentAlertParser.parseAPNsUserInfo(info) != nil else { deliver(false); return }
        store.handoff(delivery.id) { active in
            let remaining = expiry.timeIntervalSince(now())
            // A suspended reader may have outlived the writer's lock budget.
            deliver(active && remaining > 0 && remaining <= 901 && store.status(delivery.id) == .active)
        }
    }
}
