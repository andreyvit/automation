import AutomationMobileCore
import Foundation
import UIKit
import UserNotifications

/// Bridges `UIApplicationDelegate` APNs token callbacks and `UNUserNotificationCenterDelegate`
/// foreground/tap notifications into `AppState`, buffering cold-launch APNs tokens, passive
/// foreground arrivals (`willPresent`), and explicit user notification actions (`didReceive`)
/// separately until SwiftUI finishes binding `AppState`.
@MainActor
final class AutomationMobileAppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    private weak var appState: AppState?
    private var coldLaunchBuffer = ColdLaunchNotificationBuffer()

    func bind(appState: AppState) {
        if self.appState === appState {
            return
        }
        self.appState = appState

        let drained = coldLaunchBuffer.drain()
        if let token = drained.deviceToken {
            appState.pushRegistrationManager.didRegisterForRemoteNotifications(deviceToken: token)
        }
        if let errorMessage = drained.registrationErrorMessage {
            appState.pushRegistrationManager.didFailToRegisterForRemoteNotifications(
                error: NSError(
                    domain: "com.andreyvit.AutomationMobile.APNs",
                    code: -1,
                    userInfo: [NSLocalizedDescriptionKey: errorMessage]
                )
            )
        }
        // Drain passive foreground arrivals strictly through the passive foreground handler
        // so they are never dropped and never misclassified as user taps.
        for passiveAlert in drained.passiveForegroundAlerts {
            appState.handleForegroundUrgentAlertNotification(passiveAlert)
        }
        for userEvent in drained.userAlertActions {
            appState.handleUrgentAlert(userEvent.alert, action: userEvent.pendingAction)
        }
    }

    // MARK: - UIApplicationDelegate

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        PushRegistrationManager.registerNotificationCategories()
        return true
    }

    func application(
        _ application: UIApplication,
        didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
    ) {
        if let appState {
            appState.pushRegistrationManager.didRegisterForRemoteNotifications(deviceToken: deviceToken)
        } else {
            coldLaunchBuffer.bufferDeviceToken(deviceToken)
        }
    }

    func application(
        _ application: UIApplication,
        didFailToRegisterForRemoteNotificationsWithError error: Error
    ) {
        if let appState {
            appState.pushRegistrationManager.didFailToRegisterForRemoteNotifications(error: error)
        } else {
            coldLaunchBuffer.bufferRegistrationError(error.localizedDescription)
        }
    }

    // MARK: - UNUserNotificationCenterDelegate

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        let alert = UrgentAlertParser.parseAPNsUserInfo(notification.request.content.userInfo)
        let completion = UncheckedSendableClosure(completionHandler)

        Task { @MainActor [weak self] in
            let isSpeaking = self?.appState?.isSpeaking ?? false
            if let alert {
                if let appState = self?.appState {
                    appState.handleForegroundUrgentAlertNotification(alert)
                } else {
                    self?.coldLaunchBuffer.bufferPassiveForegroundAlert(alert)
                }
            }
            let options: UNNotificationPresentationOptions =
                UrgentAlertRoutingPolicy.shouldSuppressForegroundSound(isSpeaking: isSpeaking)
                ? [.banner, .list]
                : [.banner, .sound, .list]
            completion.handler(options)
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let alert = UrgentAlertParser.parseAPNsUserInfo(response.notification.request.content.userInfo)
        let action = UrgentAlertAction.from(notificationActionIdentifier: response.actionIdentifier)
        let completion = UncheckedSendableClosure(completionHandler)

        Task { @MainActor [weak self] in
            if let alert, let action {
                self?.deliverOrBufferUserAction(alert: alert, action: action)
            }
            completion.handler()
        }
    }

    private func deliverOrBufferUserAction(alert: UrgentAlert, action: UrgentAlertAction) {
        if let appState {
            appState.handleUrgentAlert(alert, action: action)
        } else {
            coldLaunchBuffer.bufferUserAlertAction(alert, action: action)
        }
    }
}

/// Bridges ObjC completion handler closures from `UNUserNotificationCenterDelegate`
/// into `Task { @MainActor in ... }` under Swift 6 strict concurrency.
private struct UncheckedSendableClosure<Handler>: @unchecked Sendable {
    let handler: Handler

    init(_ handler: Handler) {
        self.handler = handler
    }
}
