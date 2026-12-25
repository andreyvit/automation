import AutomationMobileCore
import AVFAudio
import Foundation
import Observation
import UIKit
import UserNotifications

/// UserDefaults-backed persistence adapter for `PushRegistrationCoordinator`.
private final class UserDefaultsPushRegistrationPersistence: PushRegistrationPersistence, @unchecked Sendable {
    private enum Key {
        static let lastUploadedToken = "mobile.push.lastUploadedToken"
        static let lastUploadedEnvironment = "mobile.push.lastUploadedEnvironment"
        static let lastUploadedBaseURL = "mobile.push.lastUploadedBaseURL"
        static let lastRegisteredAt = "mobile.push.lastRegisteredAt"
    }

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func load() -> PersistedPushRegistration {
        let env = defaults.string(forKey: Key.lastUploadedEnvironment)
            .flatMap(APNsEnvironment.init(rawValue:))
        return PersistedPushRegistration(
            lastUploadedToken: defaults.string(forKey: Key.lastUploadedToken),
            lastUploadedEnvironment: env,
            lastUploadedBaseURL: defaults.string(forKey: Key.lastUploadedBaseURL),
            lastRegisteredAt: defaults.string(forKey: Key.lastRegisteredAt)
        )
    }

    func save(_ state: PersistedPushRegistration) {
        defaults.set(state.lastUploadedToken, forKey: Key.lastUploadedToken)
        defaults.set(state.lastUploadedEnvironment?.rawValue, forKey: Key.lastUploadedEnvironment)
        defaults.set(state.lastUploadedBaseURL, forKey: Key.lastUploadedBaseURL)
        defaults.set(state.lastRegisteredAt, forKey: Key.lastRegisteredAt)
    }
}

#if DEBUG
private final class InMemoryPushRegistrationPersistence: PushRegistrationPersistence, @unchecked Sendable {
    private var state = PersistedPushRegistration()

    func load() -> PersistedPushRegistration {
        state
    }

    func save(_ state: PersistedPushRegistration) {
        self.state = state
    }
}
#endif

/// Manages APNs Time Sensitive notification categories, stable installation identity,
/// environment detection, device token uploads via `PushRegistrationCoordinator`,
/// and conservative audio output route classification for urgent alert playback policy.
@MainActor
@Observable
final class PushRegistrationManager {
    private enum DefaultsKey {
        static let installationIDFallback = "mobile.push.installationID"
    }

    let installationID: String
    private(set) var apnsEnvironment: APNsEnvironment
    private(set) var currentDeviceToken: String?
    private(set) var lastUploadedToken: String?
    private(set) var lastUploadedEnvironment: APNsEnvironment?
    private(set) var lastUploadedBaseURL: String?
    private(set) var lastRegisteredAt: String?
    private(set) var apnsRegistrationError: String?
    private(set) var skirosUploadError: String?
    private(set) var hasPermanentError: Bool = false
    private(set) var isRegistering: Bool = false
    private(set) var isConfigured: Bool = false
    private(set) var authorizationStatus: UNAuthorizationStatus = .notDetermined
    private(set) var timeSensitiveSetting: UNNotificationSetting = .notSupported

    var lastRegistrationError: String? {
        skirosUploadError ?? apnsRegistrationError
    }

    var canRegister: Bool {
        switch authorizationStatus {
        case .authorized, .provisional, .ephemeral: true
        default: false
        }
    }

    var hasRegisteredCurrentToken: Bool {
        guard let currentDeviceToken else { return false }
        return currentDeviceToken == lastUploadedToken && lastUploadedEnvironment == apnsEnvironment && !isRegistering
    }

    var statusSummaryLine: String {
        if authorizationStatus == .denied { return "Push · notifications disabled" }
        if authorizationStatus == .notDetermined { return "Push · permission needed" }
        if !isConfigured {
            return "Push · not configured"
        }
        if let lastRegistrationError {
            return "Push · error (\(lastRegistrationError))"
        }
        if isRegistering { return "Push · registering…" }
        if hasRegisteredCurrentToken {
            return "Push · \(apnsEnvironment.rawValue) · registered"
        }
        return "Push · \(apnsEnvironment.rawValue) · waiting for token"
    }

    private let coordinator: PushRegistrationCoordinator
    private var stateObserverTask: Task<Void, Never>?

    init(
        keychain: KeychainStore = KeychainStore(),
        defaults: UserDefaults = .standard
    ) {
        let resolvedInstallationID = Self.loadOrCreateInstallationID(keychain: keychain, defaults: defaults)
        let detectedEnvironment = Self.detectAPNsEnvironment()
        let persistence = UserDefaultsPushRegistrationPersistence(defaults: defaults)
        let persisted = persistence.load()

        self.installationID = resolvedInstallationID
        self.apnsEnvironment = detectedEnvironment
        self.lastUploadedToken = persisted.lastUploadedToken
        self.lastUploadedEnvironment = persisted.lastUploadedEnvironment
        self.lastUploadedBaseURL = persisted.lastUploadedBaseURL
        self.lastRegisteredAt = persisted.lastRegisteredAt

        self.coordinator = PushRegistrationCoordinator(
            installationID: resolvedInstallationID,
            apnsEnvironment: detectedEnvironment,
            metadata: Self.currentDeviceMetadata(),
            persistence: persistence
        )

        let coord = self.coordinator
        self.stateObserverTask = Task { @MainActor [weak self] in
            let stream = await coord.makeStateStream()
            for await snapshot in stream {
                if Task.isCancelled { break }
                self?.apply(snapshot)
            }
        }
    }

    #if DEBUG
    /// Isolated in-memory initializer strictly for `#if DEBUG` UI fixtures so screenshot runs
    /// never touch Keychain, `UserDefaults`, or APNs registration state.
    init(debugPreview: Bool) {
        _ = debugPreview
        let persistence = InMemoryPushRegistrationPersistence()
        self.installationID = "debug-preview-installation"
        self.apnsEnvironment = .sandbox
        self.coordinator = PushRegistrationCoordinator(
            installationID: "debug-preview-installation",
            apnsEnvironment: .sandbox,
            metadata: PushDeviceMetadata(
                bundleId: "com.tarantsov.automation.mobile",
                deviceName: "iPhone Simulator",
                appVersion: "0.1.0"
            ),
            persistence: persistence
        )
    }
    #endif

    // MARK: - Notification Categories

    /// Registers the `URGENT_BOT_ALERT` notification category and foreground-authenticated
    /// `READ_ALOUD` / `REPLY_BY_VOICE` actions with `UNUserNotificationCenter`.
    static func registerNotificationCategories() {
        let readAloudAction = UNNotificationAction(
            identifier: UrgentAlert.readAloudActionIdentifier,
            title: "Read aloud",
            options: [.foreground, .authenticationRequired]
        )
        let replyByVoiceAction = UNNotificationAction(
            identifier: UrgentAlert.replyByVoiceActionIdentifier,
            title: "Reply by voice",
            options: [.foreground, .authenticationRequired]
        )
        let urgentCategory = UNNotificationCategory(
            identifier: UrgentAlert.categoryIdentifier,
            actions: [readAloudAction, replyByVoiceAction],
            intentIdentifiers: [],
            options: []
        )
        let wake = UNNotificationCategory(identifier: "WAKE_UP", actions: [readAloudAction, replyByVoiceAction],
                                          intentIdentifiers: [])
        UNUserNotificationCenter.current().setNotificationCategories([urgentCategory, wake])
    }

    func registerNotificationCategories() {
        Self.registerNotificationCategories()
    }

    // MARK: - Configuration & Authorization

    func configure(skirosBaseURL: String, bearerToken: String) {
        let metadata = Self.currentDeviceMetadata()
        let coord = coordinator
        Task {
            await coord.updateDeviceMetadata(metadata)
            await coord.configure(skirosBaseURL: skirosBaseURL, bearerToken: bearerToken)
        }
    }

    func refreshNotificationSettings() async {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        authorizationStatus = settings.authorizationStatus
        timeSensitiveSetting = settings.timeSensitiveSetting
    }

    func registerForRemoteNotificationsIfAuthorized() async {
        registerNotificationCategories()
        await refreshNotificationSettings()
        guard canRegister else { return }
        UIApplication.shared.registerForRemoteNotifications()
        await coordinator.updateDeviceMetadata(Self.currentDeviceMetadata())
        await coordinator.retryIfNeededOnForeground(force: false)
    }

    @discardableResult
    func requestAuthorizationAndRegister() async -> Bool {
        await refreshNotificationSettings()
        if authorizationStatus == .denied || authorizationStatus == .authorized {
            if let url = URL(string: UIApplication.openNotificationSettingsURLString) {
                await UIApplication.shared.open(url)
            }
            return canRegister
        }
        registerNotificationCategories()
        do {
            let granted = try await UNUserNotificationCenter.current().requestAuthorization(
                options: [.alert, .sound, .badge]
            )
            await registerForRemoteNotificationsIfAuthorized()
            return granted
        } catch {
            apnsRegistrationError = error.localizedDescription
            await coordinator.didFailAPNsRegistration(errorMessage: error.localizedDescription)
            return false
        }
    }

    // MARK: - APNs Delegate Callbacks

    func didRegisterForRemoteNotifications(deviceToken data: Data) {
        let hex = APNsTokenEncoder.hexString(from: data)
        guard !hex.isEmpty else { return }

        let env = Self.detectAPNsEnvironment()
        let metadata = Self.currentDeviceMetadata()
        let coord = coordinator
        Task {
            await coord.updateDeviceMetadata(metadata)
            await coord.didRegisterDeviceToken(hex, environment: env)
        }
    }

    func didFailToRegisterForRemoteNotifications(error: Error) {
        let message = error.localizedDescription
        let coord = coordinator
        Task {
            await coord.didFailAPNsRegistration(errorMessage: message)
        }
    }

    func uploadTokenIfNeeded(force: Bool = false) async {
        guard canRegister else { return }
        await coordinator.updateDeviceMetadata(Self.currentDeviceMetadata())
        if force {
            await coordinator.retryIfNeededOnForeground(force: true)
        } else {
            await coordinator.uploadIfNeeded(force: false)
        }
    }

    // MARK: - Audio Output Route Inspection

    /// Inspects `AVAudioSession.sharedInstance().currentRoute.outputs` and delegates to
    /// `UrgentAlertRoutingPolicy.classifyAudioOutputRoute` so ambiguous Bluetooth speakers,
    /// generic USB audio, and line-out default safely to `.unknown`.
    static func currentAudioOutputRouteKind() -> AudioOutputRouteKind {
        let outputs: [(portType: String, portName: String)] = AVAudioSession.sharedInstance()
            .currentRoute
            .outputs
            .map { output in
                (portType: canonicalPortType(output.portType), portName: output.portName)
            }
        return UrgentAlertRoutingPolicy.classifyAudioOutputRoute(outputs: outputs)
    }

    func currentAudioOutputRouteKind() -> AudioOutputRouteKind {
        Self.currentAudioOutputRouteKind()
    }

    private static func canonicalPortType(_ port: AVAudioSession.Port) -> String {
        switch port {
        case .carAudio:
            return "CarAudio"
        case .bluetoothA2DP:
            return "BluetoothA2DPOutput"
        case .bluetoothHFP:
            return "BluetoothHFP"
        case .bluetoothLE:
            return "BluetoothLEOutput"
        case .headphones:
            return "Headphones"
        case .builtInSpeaker:
            return "Speaker"
        case .builtInReceiver:
            return "Receiver"
        case .usbAudio:
            return "USBAudio"
        case .lineOut:
            return "LineOut"
        default:
            return port.rawValue
        }
    }

    // MARK: - Environment & Metadata Helpers

    /// Detects APNs environment from `embedded.mobileprovision` (`aps-environment`) when present,
    /// falling back to `#if DEBUG -> .sandbox #else -> .production #endif`.
    static func detectAPNsEnvironment() -> APNsEnvironment {
        if let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
           let data = try? Data(contentsOf: url),
           let detected = APNsEnvironment.detect(fromMobileProvisionData: data) {
            return detected
        }
        #if DEBUG
        return .sandbox
        #else
        return .production
        #endif
    }

    private static func currentDeviceMetadata() -> PushDeviceMetadata {
        let bundleId = Bundle.main.bundleIdentifier ?? "com.tarantsov.automation.mobile"
        let rawDeviceName = UIDevice.current.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let deviceName = rawDeviceName.isEmpty ? "iPhone" : rawDeviceName
        let rawVersion = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let version = rawVersion.flatMap { $0.isEmpty ? nil : $0 } ?? "0.1.0"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        let appVersion = build.map { "\(version) (\($0))" } ?? version
        return PushDeviceMetadata(bundleId: bundleId, deviceName: deviceName, appVersion: appVersion)
    }

    private static func loadOrCreateInstallationID(
        keychain: KeychainStore,
        defaults: UserDefaults
    ) -> String {
        if let existing = try? keychain.loadInstallationID(), !existing.isEmpty {
            return existing
        }
        if let fallback = defaults.string(forKey: DefaultsKey.installationIDFallback),
           !fallback.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let trimmed = fallback.trimmingCharacters(in: .whitespacesAndNewlines)
            try? keychain.saveInstallationID(trimmed)
            return trimmed
        }
        let fresh = UUID().uuidString.lowercased()
        try? keychain.saveInstallationID(fresh)
        defaults.set(fresh, forKey: DefaultsKey.installationIDFallback)
        return fresh
    }

    private func apply(_ snapshot: PushRegistrationState) {
        apnsEnvironment = snapshot.apnsEnvironment
        currentDeviceToken = snapshot.currentDeviceToken
        lastUploadedToken = snapshot.lastUploadedToken
        lastUploadedEnvironment = snapshot.lastUploadedEnvironment
        lastUploadedBaseURL = snapshot.lastUploadedBaseURL
        lastRegisteredAt = snapshot.lastRegisteredAt
        apnsRegistrationError = snapshot.apnsRegistrationError
        skirosUploadError = snapshot.skirosUploadError
        hasPermanentError = snapshot.hasPermanentUploadError
        isRegistering = snapshot.isRegistering
        isConfigured = snapshot.isConfigured
    }
}
