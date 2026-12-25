import AutomationMobileCore
import Foundation

enum PagerNotification {
    static func process(_ info: [AnyHashable: Any], store: PagerStopStore.Markers = PagerStopStore.markers,
                        now: () -> Date = Date.init) -> Bool {
        guard let delivery = PagerDelivery(info),
              let aps = info["aps"] as? [String: Any],
              let mutable = aps["mutable-content"] as? NSNumber,
              CFGetTypeID(mutable) != CFBooleanGetTypeID(), mutable == 1 else { return false }

        // Cancellations need no routable alert. The host handles blocking AlarmKit calls.
        if delivery.canceled {
            _ = store.stop(delivery.id)
            return false
        }
        guard info["canceled"] == nil, aps["sound"] == nil,
              let expiry = delivery.expiry,
              UrgentAlertParser.parseAPNsUserInfo(info) != nil,
              !store.isStopped(delivery.id) else { return false }
        let remaining = expiry.timeIntervalSince(now())
        return remaining > 0 && remaining <= 901
    }
}
