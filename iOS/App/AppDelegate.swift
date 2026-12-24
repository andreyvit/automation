import AlarmKit
import AppIntents
import SwiftUI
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
                    domain: "com.tarantsov.automation.mobile.APNs",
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

    func application(_ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any]) async -> UIBackgroundFetchResult {
        guard let wake = WakeRequest(userInfo) else { return .noData }
        return await wake.ring() ? .newData : .noData
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        let wake = WakeRequest(notification.request.content.userInfo)
        let alert = UrgentAlertParser.parseAPNsUserInfo(notification.request.content.userInfo)
        let completion = UncheckedSendableClosure(completionHandler)

        Task { @MainActor [weak self] in
            if let wake {
                completion.handler([.banner, .sound, .list])
                _ = await wake.ring()
                return
            }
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
        let wake = WakeRequest(response.notification.request.content.userInfo)
        let acknowledged = ["AWAKE", UNNotificationDefaultActionIdentifier].contains(response.actionIdentifier)
        let action = UrgentAlertAction.from(notificationActionIdentifier: response.actionIdentifier)
        let completion = UncheckedSendableClosure(completionHandler)

        Task { @MainActor [weak self] in
            if let wake, acknowledged {
                await WakeRequest.acknowledge(wake.id)
            }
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

private struct WakeMetadata: AlarmMetadata {}

struct AcknowledgeWake: LiveActivityIntent {
    static let title: LocalizedStringResource = "Stop wake-up"
    static let isDiscoverable = false
    @Parameter(title: "Wake-up") var wakeID: String
    init() {}
    init(_ id: String) { wakeID = id }
    func perform() async throws -> some IntentResult {
        await WakeRequest.acknowledge(wakeID)
        return .result()
    }
}

private struct WakeRequest: Sendable {
    let id: String
    let title: String
    let expiry: Date

    init?(_ info: [AnyHashable: Any]) {
        guard (info["aps"] as? [String: Any])?["category"] as? String == "WAKE_UP",
              let id = info["wakeId"] as? String, id.count == 32,
              id.allSatisfy({ $0.isHexDigit }),
              let until = info["wakeUntil"] as? NSNumber,
              let alert = UrgentAlertParser.parseAPNsUserInfo(info) else { return nil }
        self.id = id
        title = alert.title
        expiry = Date(timeIntervalSince1970: until.doubleValue)
    }

    @MainActor private static var scheduling = Set<String>()
    private static let lastAck = "mobile.acknowledgedWake"

    @MainActor func ring() async -> Bool {
        let manager = AlarmManager.shared
        if UserDefaults.standard.string(forKey: Self.lastAck) == id {
            await Self.acknowledge(id)
            return false
        }
        guard (4...901).contains(expiry.timeIntervalSinceNow), manager.authorizationState == .authorized,
              Self.scheduling.insert(id).inserted else { return false }
        defer { Self.scheduling.remove(id) }
        guard let alarmID = Self.alarmID(id) else { return false }
        if let alarms = try? manager.alarms, alarms.contains(where: { $0.id == alarmID }) { return false }
        let presentation = AlarmPresentation(alert: .init(title: "\(title)", stopButton:
            .init(text: "I’m awake", textColor: .white, systemImageName: "checkmark")))
        let attributes = AlarmAttributes(presentation: presentation, metadata: WakeMetadata(), tintColor: .orange)
        do {
            _ = try await manager.schedule(id: alarmID, configuration: .alarm(
                schedule: .fixed(Date().addingTimeInterval(3)), attributes: attributes, stopIntent: AcknowledgeWake(id)))
            if UserDefaults.standard.string(forKey: Self.lastAck) == id { try? manager.cancel(id: alarmID) }
            return true
        } catch { return false }
    }

    private static func alarmID(_ id: String) -> UUID? {
        guard id.count == 32, id.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return nil }
        var text = id
        for offset in [20,16,12,8] { text.insert("-", at: text.index(text.startIndex, offsetBy: offset)) }
        return UUID(uuidString: text)
    }

    @MainActor static func acknowledge(_ id: String) async {
        guard let uuid = alarmID(id) else { return }
        UserDefaults.standard.set(id, forKey: lastAck)
        try? AlarmManager.shared.cancel(id: uuid)
        guard let config = try? KeychainStore().loadSetupBundle(),
              let base = URL(string: config.skirosBaseURL), base.scheme == "https" else { return }
        let transport = SkirosAPIClient.makeNoRedirectHTTPTransport()
        defer { transport.finishTasksAndInvalidate() }
        let request = HTTPRequest(method: "POST", url: base.appending(path: "v1/mobile/wake/ack"),
            headers: ["Authorization": "Bearer " + config.skirosToken, "Content-Type": "application/json"],
            body: try? JSONEncoder().encode(["wakeId": id]), timeoutInterval: 5)
        _ = try? await transport.send(request)
    }
}
