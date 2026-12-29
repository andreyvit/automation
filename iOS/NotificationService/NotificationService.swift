import AlarmKit
import UserNotifications

final class NotificationService: UNNotificationServiceExtension {
    private let lock = NSLock()
    private var completion: ((Bool) -> Void)?
    private var expired = false

    override func didReceive(_ request: UNNotificationRequest,
                             withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
        // The original APNs alert has no sound, including on a system timeout.
        guard let content = request.content.mutableCopy() as? UNMutableNotificationContent else {
            contentHandler(request.content)
            return
        }
        content.sound = nil
        let alreadyExpired = lock.withLock {
            completion = { audible in
                if audible {
                    content.sound = UNNotificationSound(named: UNNotificationSoundName("WakeRamp50.wav"))
                }
                contentHandler(content)
            }
            return expired
        }
        if alreadyExpired { finish(false); return }
        PagerNotification.process(content.userInfo) { uuid in
            // Best effort. iOS may restrict access to the scheduling app, which
            // also reconciles the persisted stop at its next opportunity.
            try? AlarmManager.shared.stop(id: uuid)
            try? AlarmManager.shared.cancel(id: uuid)
        } deliver: { audible in
            finish(audible)
        }
    }

    private func finish(_ audible: Bool) {
        let callback = lock.withLock {
            defer { completion = nil }
            return completion
        }
        callback?(audible)
    }

    override func serviceExtensionTimeWillExpire() {
        let callback = lock.withLock {
            expired = true
            defer { completion = nil }
            return completion
        }
        callback?(false)
    }
}
