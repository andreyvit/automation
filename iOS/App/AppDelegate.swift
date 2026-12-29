import AlarmKit
import AppIntents
import SwiftUI
import AutomationMobileCore
import Foundation
import Network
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
        // iOS can relaunch us for a visit before any scene appears.
        VisitMonitor.shared.resume()
        UNUserNotificationCenter.current().delegate = self
        PushRegistrationManager.registerNotificationCategories()
        NotificationCenter.default.addObserver(self, selector: #selector(resumeAcknowledgements),
                                               name: UIApplication.didBecomeActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(resumeAcknowledgements),
                                               name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
        WakeRequest.recover()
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

    @objc private func resumeAcknowledgements() {
        WakeRequest.recover()
    }

    private func retireCard(_ id: String) {
        coldLaunchBuffer.cancelUrgentPage(id)
        appState?.cancelUrgentPage(id)
    }

    // MARK: - UNUserNotificationCenterDelegate

    func application(_ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any]) async -> UIBackgroundFetchResult {
        WakeRequest.resumePending()
        guard let wake = PagerDelivery(userInfo) else { return .noData }
        switch WakeRequest.receive(wake) {
        case .stopped:
            if wake.canceled { retireCard(wake.id) }
            return .newData
        case .unknown: return .noData
        case .active: break
        }
        guard let alert = UrgentAlertParser.parseAPNsUserInfo(userInfo) else { return .noData }
        return await WakeRequest.ring(wake, alert: alert) ? .newData : .noData
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        let wake = PagerDelivery(notification.request.content.userInfo)
        let hasSound = notification.request.content.sound != nil
        let alert = UrgentAlertParser.parseAPNsUserInfo(notification.request.content.userInfo)
        let completion = UncheckedSendableClosure(completionHandler)

        Task { @MainActor [weak self] in
            if let wake {
                WakeRequest.resumePending()
                switch WakeRequest.receive(wake) {
                case .stopped:
                    if wake.canceled { self?.retireCard(wake.id) }
                    completion.handler(wake.canceled ? [.banner, .list] : [])
                    return
                case .unknown:
                    completion.handler([.banner, .list])
                    return
                case .active:
                    break
                }
            }
            // A loud E1 can replace a visible E2. Update the card through the
            // passive path before scheduling the alarm, without acknowledging it.
            let isSpeaking = self?.appState?.isSpeaking ?? false
            if let alert {
                if let appState = self?.appState {
                    appState.handleForegroundUrgentAlertNotification(alert)
                } else {
                    self?.coldLaunchBuffer.bufferPassiveForegroundAlert(alert)
                }
            }
            if let wake, let expiry = wake.expiry {
                PagerStopStore.markers.handoff(wake.id) { active in
                    let remaining = expiry.timeIntervalSinceNow
                    let audible = active && hasSound && remaining > 0 && remaining <= 901
                    completion.handler(audible ? [.banner, .sound, .list] : [.banner, .list])
                }
                if let alert { _ = await WakeRequest.ring(wake, alert: alert) }
                return
            }
            let options: UNNotificationPresentationOptions =
                !hasSound || UrgentAlertRoutingPolicy.shouldSuppressForegroundSound(isSpeaking: isSpeaking)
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
        let wake = PagerDelivery(response.notification.request.content.userInfo)
        let acknowledged = PagerDelivery.acknowledges(response.actionIdentifier)
        let action = UrgentAlertAction.from(notificationActionIdentifier: response.actionIdentifier)
        let completion = UncheckedSendableClosure(completionHandler)

        Task { @MainActor [weak self] in
            if let wake, wake.canceled || PagerStopStore.isCanceled(wake.id) {
                WakeRequest.stop(wake.id)
                self?.retireCard(wake.id)
                completion.handler()
                return
            }
            if let wake, acknowledged {
                WakeRequest.acknowledge(wake.id)
                AlarmPageResume().clear(wake.id)
                if action == nil {
                    self?.coldLaunchBuffer.cancelUrgentPage(wake.id)
                    self?.appState?.dismissAcknowledgedPage(wake.id)
                }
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

extension AlarmManager.AlarmConfiguration {
    static func wakeAlarm(after seconds: TimeInterval, attributes: AlarmAttributes<Metadata>,
                          stopIntent: (any LiveActivityIntent)? = nil) -> Self {
        .alarm(schedule: .fixed(Date().addingTimeInterval(seconds)), attributes: attributes,
               stopIntent: stopIntent, sound: .named("WakeRamp50.wav"))
    }
}

struct AcknowledgeWake: LiveActivityIntent {
    static let title: LocalizedStringResource = "Stop wake-up"
    static let isDiscoverable = false
    @Parameter(title: "Wake-up") var wakeID: String
    init() {}
    init(_ id: String) { wakeID = id }
    func perform() async throws -> some IntentResult {
        await WakeRequest.stopFromAlarm(wakeID)
        return .result()
    }
}

@MainActor
enum WakeRequest {
    private static let outbox = PagerAckOutbox()
    private static var pending = [String: Task<Void, Never>]()

    private static func status(_ id: String) -> PagerStopStore.Status {
        if UserDefaults.standard.bool(forKey: "mobile.failedStop." + id)
            || UserDefaults.standard.string(forKey: "mobile.acknowledgedWake") == id {
            return .stopped
        }
        return PagerStopStore.status(id)
    }

    static func receive(_ wake: PagerDelivery) -> PagerStopStore.Status {
        if wake.canceled {
            stop(wake.id)
            return .stopped
        }
        let state = status(wake.id)
        if state == .stopped { cancelAlarm(wake.id) }
        return state
    }

    static func stop(_ id: String) {
        AlarmPageResume().clear(id)
        if !PagerStopStore.stop(id) {
            // Keep the app from rearming even if the shared container is temporarily unwritable.
            UserDefaults.standard.set(true, forKey: "mobile.failedStop." + id)
        }
        cancelAlarm(id)
    }

    private static func cancelAlarm(_ id: String) {
        guard let uuid = PagerStopStore.alarmID(id) else { return }
        try? AlarmManager.shared.stop(id: uuid)
        try? AlarmManager.shared.cancel(id: uuid)
    }

    static func ring(_ wake: PagerDelivery, alert: UrgentAlert) async -> Bool {
        let manager = AlarmManager.shared
        guard let alarmID = PagerStopStore.alarmID(wake.id), manager.authorizationState == .authorized else { return false }
        return await wake.ring {
            status(wake.id) != .active
        } hasAlarm: {
            try manager.alarms.contains { $0.id == alarmID }
        } schedule: { fireDate in
            let presentation = AlarmPresentation(alert: .init(title: "\(alert.title)", stopButton:
                .init(text: "I’m awake", textColor: .white, systemImageName: "checkmark")))
            let attributes = AlarmAttributes(presentation: presentation, metadata: WakeMetadata(), tintColor: .orange)
            guard fireDate > Date() else { throw CancellationError() }
            AlarmPageResume().scheduled(alert)
            _ = try await AlarmManager.shared.schedule(id: alarmID, configuration: .alarm(
                schedule: .fixed(fireDate), attributes: attributes, stopIntent: AcknowledgeWake(wake.id),
                sound: .named("WakeRamp50.wav")))
        } cancel: {
            cancelAlarm(wake.id)
        }
    }

    static func stopFromAlarm(_ id: String) {
        guard PagerStopStore.alarmID(id) != nil, status(id) != .stopped else { return }
        acknowledge(id)
        AlarmPageResume().stopped(id)
    }

    static func acknowledge(_ id: String) {
        guard PagerStopStore.alarmID(id) != nil else { return }
        // A tap or app open may already have acknowledged the displayed page.
        guard status(id) != .stopped else {
            cancelAlarm(id)
            resumePending()
            return
        }
        // A single durable record both suppresses retries and requests the POST.
        if !PagerStopStore.stopAndAcknowledge(id) {
            outbox.enqueue(id)
            UserDefaults.standard.set(true, forKey: "mobile.failedStop." + id)
        }
        cancelAlarm(id)
        resumePending()
    }

    private static var monitor: NWPathMonitor?
    private static var retry = PagerRetryState()
    private static var delayed: Task<Void, Never>?

    static func recover() {
        // Reconcile extension-only cancellations and interrupted local stops.
        let prefix = "mobile.failedStop."
        for key in UserDefaults.standard.dictionaryRepresentation().keys where key.hasPrefix(prefix) {
            let id = String(key.dropFirst(prefix.count))
            if outbox.ids.contains(id) { continue }
            if PagerStopStore.stop(id) { UserDefaults.standard.removeObject(forKey: key) }
        }
        if let alarms = try? AlarmManager.shared.alarms {
            for alarm in alarms {
                let id = alarm.id.uuidString.replacingOccurrences(of: "-", with: "").lowercased()
                if status(id) == .stopped { cancelAlarm(id) }
            }
        }
        resumePending()
    }

    static func resumePending() {
        // Also migrate pre-upgrade IDs and repair private fallbacks before transmission.
        for id in outbox.ids where PagerStopStore.stopAndAcknowledge(id) {
            UserDefaults.standard.removeObject(forKey: "mobile.failedStop." + id)
        }
        let ids = Set(outbox.ids + PagerStopStore.pendingIDs())
        guard !ids.isEmpty else {
            monitor?.cancel()
            monitor = nil
            delayed?.cancel()
            delayed = nil
            retry = PagerRetryState()
            return
        }
        if monitor == nil {
            let path = NWPathMonitor()
            monitor = path
            path.pathUpdateHandler = { [weak path] update in
                let online = update.status == .satisfied
                Task { @MainActor in
                    guard let path, monitor === path else { return }
                    if retry.pathChanged(online: online) { resumePending() }
                }
            }
            path.start(queue: DispatchQueue(label: "mobile.pager.reconnect"))
        }
        delayed?.cancel()
        delayed = nil
        for id in ids where pending[id] == nil { startAck(id) }
    }

    private static func startAck(_ id: String) {
        let background = UIApplication.shared.beginBackgroundTask(withName: "Acknowledge page") {
            pending[id]?.cancel()
        }
        pending[id] = Task {
            defer {
                pending[id] = nil
                if background != .invalid { UIApplication.shared.endBackgroundTask(background) }
                if pending.isEmpty { finishBatch() }
            }
            await PagerDelivery.retryAck { timeout in
                guard await sendAck(id, timeout: timeout) else { return false }
                // Retain the private queue until shared suppression survives a restart.
                if PagerStopStore.markDelivered(id) { outbox.sent(id) }
                return true
            }
        }
    }

    private static func finishBatch() {
        guard !outbox.ids.isEmpty || !PagerStopStore.pendingIDs().isEmpty else {
            resumePending()
            return
        }
        // A server outage can end without a network path transition.
        guard let seconds = retry.nextDelay(active: UIApplication.shared.applicationState == .active) else { return }
        delayed = Task {
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            guard UIApplication.shared.applicationState == .active else { return }
            resumePending()
        }
    }

    nonisolated private static func sendAck(_ id: String, timeout: TimeInterval) async -> Bool {
        guard let config = try? KeychainStore().loadSetupBundle(),
              let base = URL(string: config.skirosBaseURL), base.scheme == "https" else { return false }
        let transport = SkirosAPIClient.makeNoRedirectHTTPTransport()
        defer { transport.finishTasksAndInvalidate() }
        let request = HTTPRequest(method: "POST", url: base.appending(path: "v1/mobile/wake/ack"),
            headers: ["Authorization": "Bearer " + config.skirosToken, "Content-Type": "application/json"],
            body: try? JSONEncoder().encode(["wakeId": id]), timeoutInterval: timeout)
        guard let response = try? await transport.send(request) else { return false }
        return (200..<300).contains(response.statusCode)
    }
}
