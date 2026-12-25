import Synchronization
import UserNotifications

final class NotificationService: UNNotificationServiceExtension {
    private let expired = Mutex(false)

    override func didReceive(_ request: UNNotificationRequest,
                             withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
        // The original APNs alert has no sound, including on a system timeout.
        guard let content = request.content.mutableCopy() as? UNMutableNotificationContent else {
            contentHandler(request.content)
            return
        }
        content.sound = nil
        if PagerNotification.process(content.userInfo), !expired.withLock({ $0 }) {
            content.sound = UNNotificationSound(named: UNNotificationSoundName("Wake.wav"))
        }
        contentHandler(content)
    }

    override func serviceExtensionTimeWillExpire() {
        expired.withLock { $0 = true }
    }
}
