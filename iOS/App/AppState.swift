import AutomationMobileCore
import Foundation
import Observation
import os
import SwiftUI
import UIKit
import WidgetKit

enum T3ConnectionStatus: Equatable {
    case disconnected
    case paired(label: String)
    case connecting
    case connected(label: String)
    case authExpired
    case error(String)

    var labelText: String {
        switch self {
        case .disconnected:
            return "Disconnected"
        case .paired(let label):
            return "Paired · \(label)"
        case .connecting:
            return "Connecting…"
        case .connected(let label):
            return "Connected · \(label)"
        case .authExpired:
            return "Pairing expired · Re-pair T3"
        case .error(let message):
            return message
        }
    }

    var indicatorColor: Color {
        switch self {
        case .disconnected:
            return .gray
        case .paired:
            return .blue
        case .connecting:
            return .orange
        case .connected:
            return .green
        case .authExpired, .error:
            return .red
        }
    }

    var needsRepair: Bool {
        if case .authExpired = self { return true }
        return false
    }
}

@MainActor
@Observable
final class AppState {
    private static let logger = Logger(subsystem: "com.andreyvit.AutomationMobile", category: "AppState")

    private enum DefaultsKey {
        static let onboardingCompleted = "mobile.onboardingCompleted"
        static let selectedBotId = "mobile.selectedBotId"
        static let maxWords = "mobile.maxWords"
        static let keepScreenOnWhileCharging = "mobile.keepScreenOnWhileCharging"
        static let audioRoutePreference = "mobile.audioRoutePreference"
        static let voiceBargeInEnabled = "mobile.voiceBargeInEnabled"
        static let lastConfigSyncDate = "mobile.lastConfigSyncDate"
    }

    let keychain: KeychainStore
    let auth: T3DPoPAuth
    let t3Client: T3PairedClient
    let healthSyncManager: HealthSyncManager
    let pushRegistrationManager: PushRegistrationManager
    let liveAudioSession: LiveAudioSession
    let audioCuePlayer: AudioCuePlayer

    var setupBundle: SetupBundle?
    var credentials: T3SessionCredentials?
    var selectedBotId: String?
    var connectionStatus: T3ConnectionStatus = .disconnected
    var keychainError: String?
    var onboardingCompleted: Bool
    var isEnrolling: Bool = false
    var isSyncingConfig: Bool = false
    var lastConfigSyncDate: Date?
    var configSyncError: String?
    var configNeedsReenrollment: Bool = false
    var pendingEnrollmentInput: MobileEnrollInput?
    var pendingEnrollmentLinkError: String?
    var pendingEnrolledCredentials: PendingEnrolledServerCredentials?
    var voiceState: VoiceUIState
    var activeUrgentAlert: UrgentAlert?
    var activeUrgentAlertValidationError: String?
    var unreadUrgentAlertBotIds: Set<String> = []
    private var urgentAlertStore = UrgentAlertStore()
    var defaultAudioRoutePreference: AudioRoutePreference
    var audioRoutePreference: AudioRoutePreference
    var availableAudioRoutes: [AudioRoutePreference]
    var activeRouteDescription: String
    var voiceBargeInEnabled: Bool
    #if DEBUG
    var debugFrozenNow: Date?
    var debugPresentOverflowSheet: Bool = false
    var isDebugFixtureMode: Bool = false
    #endif
    private var selectionGeneration: UInt64 = 0
    private var disconnectGeneration: UInt64 = 0
    private var configMutationGeneration: UInt64 = 0
    private var activeEnrollOpID: UInt64 = 0
    private var activeSyncOpID: UInt64 = 0
    private var voiceEngineRebuildGeneration: UInt64 = 0
    private var pendingVoiceEngineRebuild: Bool = false
    private var installedVoiceEngineBundle: SetupBundle?
    private var activeSubscriptionTask: Task<Void, Never>?
    private var inFlightConnectTask: Task<Void, Never>?

    var maxWords: Int {
        didSet {
            UserDefaults.standard.set(maxWords, forKey: DefaultsKey.maxWords)
            let updated = maxWords
            Task { await voiceEngine?.updateMaxWords(updated) }
        }
    }

    var keepScreenOnWhileCharging: Bool {
        didSet {
            UserDefaults.standard.set(keepScreenOnWhileCharging, forKey: DefaultsKey.keepScreenOnWhileCharging)
            configureBatteryObserver()
            updateIdleTimer()
        }
    }

    private var voiceEngine: VoiceSessionEngine?
    private var voiceStateTask: Task<Void, Never>?
    private var eventListenerTask: Task<Void, Never>?
    private var batteryObserver: NSObjectProtocol?

    init(keychain: KeychainStore = KeychainStore()) {
        self.keychain = keychain
        let authActor = T3DPoPAuth(store: keychain)
        self.auth = authActor
        self.t3Client = T3PairedClient(auth: authActor)
        let healthManager = HealthSyncManager()
        self.healthSyncManager = healthManager
        let pushManager = PushRegistrationManager(keychain: keychain)
        self.pushRegistrationManager = pushManager
        let defaults = UserDefaults.standard
        let savedRoute = defaults.string(forKey: DefaultsKey.audioRoutePreference)
            .flatMap(AudioRoutePreference.init(rawValue:)) ?? .phone
        let savedBargeIn = defaults.object(forKey: DefaultsKey.voiceBargeInEnabled) == nil
            ? true
            : defaults.bool(forKey: DefaultsKey.voiceBargeInEnabled)

        let audioSession = LiveAudioSession(initialRoutePreference: savedRoute)
        self.liveAudioSession = audioSession
        self.audioCuePlayer = AudioCuePlayer(audioSession: audioSession)
        self.defaultAudioRoutePreference = savedRoute
        self.audioRoutePreference = savedRoute
        let initialRouteSnapshot = audioSession.currentRouteSnapshot()
        self.availableAudioRoutes = initialRouteSnapshot.availableRoutes
        self.activeRouteDescription = initialRouteSnapshot.activeDescription
        self.voiceBargeInEnabled = savedBargeIn

        var loadErrors: [String] = []
        var bundleLoadFailed = false
        let storedBundle: SetupBundle?
        do {
            storedBundle = try keychain.loadSetupBundle()
        } catch {
            storedBundle = nil
            bundleLoadFailed = true
            loadErrors.append("Setup bundle load failed: \(error.localizedDescription)")
        }

        let storedCredentials: T3SessionCredentials?
        do {
            storedCredentials = try keychain.loadCredentials()
        } catch {
            storedCredentials = nil
            loadErrors.append("T3 session load failed: \(error.localizedDescription)")
        }

        self.setupBundle = storedBundle
        self.credentials = storedCredentials

        do {
            if let loadedPending = try keychain.loadPendingEnrollment() {
                let validOrigin = (try? MobileEnrollInput.normalizeHTTPSOrigin(
                    loadedPending.skirosBaseURL,
                    requireExplicitHTTPS: true
                )) != nil
                let validToken = !loadedPending.skirosToken.isEmpty
                    && loadedPending.skirosToken.trimmingCharacters(in: .whitespacesAndNewlines) == loadedPending.skirosToken
                let matchesInstallation = loadedPending.installationID == pushManager.installationID
                    && UUID(uuidString: loadedPending.installationID) != nil
                if validOrigin && validToken && matchesInstallation {
                    self.pendingEnrolledCredentials = loadedPending
                } else {
                    self.pendingEnrolledCredentials = nil
                    do {
                        try keychain.clearPendingEnrollment()
                    } catch {
                        loadErrors.append("Failed to clear mismatched pending enrollment: \(error.localizedDescription)")
                    }
                }
            } else {
                self.pendingEnrolledCredentials = nil
            }
        } catch {
            self.pendingEnrolledCredentials = nil
            loadErrors.append("Pending enrollment load failed: \(error.localizedDescription)")
        }

        self.lastConfigSyncDate = defaults.object(forKey: DefaultsKey.lastConfigSyncDate) as? Date
        if !loadErrors.isEmpty {
            self.keychainError = loadErrors.joined(separator: " ")
        }
        if let storedCredentials {
            self.connectionStatus = .paired(label: storedCredentials.environmentLabel)
        }

        if let storedBundle {
            healthManager.configure(
                skirosBaseURL: storedBundle.skirosBaseURL,
                bearerToken: storedBundle.skirosToken
            )
            pushManager.configure(
                skirosBaseURL: storedBundle.skirosBaseURL,
                bearerToken: storedBundle.skirosToken
            )
        }
        healthManager.startMonitoringAtLaunch()
        pushManager.registerNotificationCategories()

        let savedCompleted = defaults.bool(forKey: DefaultsKey.onboardingCompleted)
        self.onboardingCompleted = savedCompleted && storedBundle != nil && storedCredentials != nil

        let savedMaxWords = defaults.integer(forKey: DefaultsKey.maxWords)
        self.maxWords = savedMaxWords > 0 ? savedMaxWords : (storedBundle?.maxWords ?? SetupBundle.defaultMaxWords)
        self.keepScreenOnWhileCharging = defaults.bool(forKey: DefaultsKey.keepScreenOnWhileCharging)

        let savedBotId = defaults.string(forKey: DefaultsKey.selectedBotId)
        let resolvedBotId: String?
        if let savedBotId, storedBundle?.bots.contains(where: { $0.id == savedBotId }) == true {
            resolvedBotId = savedBotId
        } else {
            resolvedBotId = storedBundle?.pinnedBots.first?.id ?? storedBundle?.bots.first?.id
        }
        self.selectedBotId = resolvedBotId
        self.voiceState = VoiceUIState.empty(bots: storedBundle?.bots ?? [], selectedBotId: resolvedBotId)

        if let storedBundle {
            syncWidgetSnapshot(from: storedBundle)
        } else if !bundleLoadFailed {
            clearWidgetSnapshot()
        }
        configureBatteryObserver()
        rebuildVoiceEngine()
        updateIdleTimer()
    }

    #if DEBUG
    /// Lightweight deterministic initializer used strictly by `DebugUIStateHarness`
    /// so simulator screenshot captures never touch Keychain, HealthKit, or live networking.
    init(debugFixturePlaceholder: Bool) {
        let keychain = KeychainStore()
        self.keychain = keychain
        let authActor = T3DPoPAuth(store: keychain)
        self.auth = authActor
        self.t3Client = T3PairedClient(auth: authActor)
        self.healthSyncManager = HealthSyncManager()
        self.pushRegistrationManager = PushRegistrationManager(debugPreview: true)
        let audioSession = LiveAudioSession(initialRoutePreference: .phone)
        self.liveAudioSession = audioSession
        self.audioCuePlayer = AudioCuePlayer(audioSession: audioSession)
        self.defaultAudioRoutePreference = .phone
        self.audioRoutePreference = .phone
        self.availableAudioRoutes = AudioRoutePreference.allCases
        self.activeRouteDescription = "Phone Speaker"
        self.voiceBargeInEnabled = true
        self.onboardingCompleted = true
        self.maxWords = SetupBundle.defaultMaxWords
        self.keepScreenOnWhileCharging = true
        self.voiceState = VoiceUIState.empty()
        self.isDebugFixtureMode = debugFixturePlaceholder
    }
    #endif

    var needsOnboarding: Bool {
        #if DEBUG
        if isDebugFixtureMode { return false }
        #endif
        return !onboardingCompleted || setupBundle == nil || credentials == nil
    }

    var selectedBot: BotProfile? {
        if let active = voiceState.activeBot {
            return active
        }
        guard let bots = setupBundle?.bots else { return nil }
        if let selectedBotId, let match = bots.first(where: { $0.id == selectedBotId }) {
            return match
        }
        return bots.first(where: \.pinned) ?? bots.first
    }

    var pinnedBots: [BotProfile] {
        setupBundle?.pinnedBots ?? []
    }

    var overflowBots: [BotProfile] {
        setupBundle?.overflowBots ?? []
    }

    var isVoiceSessionActive: Bool {
        voiceState.phase.isSessionActive
    }

    // MARK: - Voice Actions

    func tapOrb() {
        guard !needsOnboarding else { return }
        Task { await voiceEngine?.tapOrb() }
    }

    func longPressOrb() {
        guard !needsOnboarding else { return }
        Task { await voiceEngine?.longPressOrb() }
    }

    func pressActionButton() {
        guard !needsOnboarding else { return }
        Task { await voiceEngine?.pressActionButton() }
    }

    /// Safe public URL handler for `automationmobile://action-button`: starts/focuses listening
    /// or interrupts speaking, and NEVER submits an existing draft.
    func handlePublicActionButtonURL() {
        guard !needsOnboarding else { return }
        Task { await voiceEngine?.activateFromPublicURL() }
    }

    func startListeningForBot(id botId: String) {
        guard !needsOnboarding else { return }
        guard let bot = setupBundle?.bots.first(where: { $0.id == botId }) else {
            return
        }
        if selectedBotId != bot.id {
            selectedBotId = bot.id
            UserDefaults.standard.set(bot.id, forKey: DefaultsKey.selectedBotId)
        }
        Task {
            _ = await voiceEngine?.startListeningForBot(id: bot.id)
        }
    }

    func undoDiscard() {
        guard !needsOnboarding else { return }
        Task { await voiceEngine?.undoDiscard() }
    }

    func replayTurn(id: String) {
        guard !needsOnboarding else { return }
        Task { await voiceEngine?.replayTurn(id: id) }
    }

    func stopVoiceSession() async {
        await voiceEngine?.stopSession(preserveDraft: true)
    }

    func selectAudioRoute(_ preference: AudioRoutePreference) {
        audioRoutePreference = preference
        liveAudioSession.selectRouteOverride(preference)
        let snapshot = liveAudioSession.currentRouteSnapshot()
        availableAudioRoutes = snapshot.availableRoutes
        activeRouteDescription = snapshot.activeDescription
    }

    func setDefaultAudioRoute(_ preference: AudioRoutePreference) {
        defaultAudioRoutePreference = preference
        UserDefaults.standard.set(preference.rawValue, forKey: DefaultsKey.audioRoutePreference)
        liveAudioSession.setDefaultRoutePreference(preference)
        let snapshot = liveAudioSession.currentRouteSnapshot()
        audioRoutePreference = snapshot.preference
        availableAudioRoutes = snapshot.availableRoutes
        activeRouteDescription = snapshot.activeDescription
    }

    func setVoiceBargeInEnabled(_ enabled: Bool) {
        voiceBargeInEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: DefaultsKey.voiceBargeInEnabled)
        Task { await voiceEngine?.setBargeInEnabled(enabled) }
    }

    func openInT3(threadId: String? = nil) {
        let targetThreadId = threadId ?? voiceState.openInT3ThreadId ?? selectedBot?.threadId
        let matchedBot = targetThreadId.flatMap { id in
            setupBundle?.bots.first(where: { $0.threadId == id })
        } ?? selectedBot
        let rawEnvId = matchedBot?.environmentId.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let targetEnvironmentId = rawEnvId.isEmpty ? credentials?.environmentId : rawEnvId

        if let baseURL = credentials?.baseURL ?? setupBundle?.t3OriginURL {
            var url = baseURL
            if let targetEnvironmentId, !targetEnvironmentId.isEmpty,
               let targetThreadId, !targetThreadId.isEmpty {
                url = baseURL
                    .appendingPathComponent("threads")
                    .appendingPathComponent(targetEnvironmentId)
                    .appendingPathComponent(targetThreadId)
            } else if let targetThreadId, !targetThreadId.isEmpty {
                url = baseURL
                    .appendingPathComponent("threads")
                    .appendingPathComponent(targetThreadId)
            }
            UIApplication.shared.open(url)
        }
        Task { await voiceEngine?.acknowledgeOpenInT3() }
    }

    // MARK: - Config, Enrollment, Pairing & Lifecycle

    @discardableResult
    func importSetupBundle(jsonText: String) throws -> SetupBundle {
        let bundle = try SetupBundle.decodeJSON(jsonText)
        configMutationGeneration &+= 1
        try applyValidatedSetupBundle(bundle, syncedFromServer: false, completedPendingEnrollment: nil)
        return bundle
    }

    /// Two-step Rotating OTP enrollment against Automation Server:
    /// 1. `POST /v1/mobile/enroll` (auth-only, single attempt, no redirects, no Bearer token)
    ///    returning `{ installationID, skirosToken }`.
    /// 2. Immediate `GET /v1/mobile/config` using the newly minted `skirosToken`, with strict
    ///    origin pinning against `host` and exact echoed token verification.
    ///
    /// If step 1 succeeds and step 2 transiently fails, the freshly minted `(host, skirosToken)`
    /// is retained in `pendingEnrolledCredentials` (Keychain + memory) so the user can 1-tap
    /// retry `GET /v1/mobile/config` without minting a new OTP code — while NEVER overwriting
    /// any existing working `setupBundle` until step 2 succeeds and validates.
    @discardableResult
    func enrollWithServer(host: String, code: String) async throws -> SetupBundle {
        guard !isEnrolling else {
            throw SkirosAPIError.invalidParameter("Enrollment is already in progress.")
        }
        let parsed = try MobileEnrollInput.parse(host: host, code: code)
        configMutationGeneration &+= 1
        let targetGeneration = configMutationGeneration
        activeEnrollOpID &+= 1
        let opID = activeEnrollOpID
        isEnrolling = true
        configSyncError = nil
        defer {
            if activeEnrollOpID == opID {
                isEnrolling = false
            }
        }

        let rawDeviceName = UIDevice.current.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let deviceName = rawDeviceName.isEmpty ? "iPhone" : rawDeviceName
        let currentInstallationID = pushRegistrationManager.installationID

        let response: MobileEnrollResponse
        do {
            response = try await SkirosAPIClient.enrollDevice(
                baseURLString: parsed.baseURL.absoluteString,
                code: parsed.code,
                installationID: currentInstallationID,
                deviceName: deviceName
            )
        } catch {
            guard configMutationGeneration == targetGeneration else {
                throw CancellationError()
            }
            throw error
        }

        guard configMutationGeneration == targetGeneration else {
            throw CancellationError()
        }

        let pending = PendingEnrolledServerCredentials(
            skirosBaseURL: parsed.baseURL.absoluteString,
            skirosToken: response.skirosToken,
            installationID: response.installationID,
            enrolledAt: Date()
        )
        pendingEnrolledCredentials = pending
        do {
            try keychain.savePendingEnrollment(pending)
        } catch {
            keychainError = "Failed to save pending enrollment: \(error.localizedDescription)"
            Self.logger.error("Failed to persist pending enrollment in Keychain: \(error.localizedDescription, privacy: .public)")
        }

        return try await downloadConfigUsingPendingEnrollment(pending, expectedGeneration: targetGeneration)
    }

    /// Retries `GET /v1/mobile/config` using credentials minted by a prior successful
    /// `POST /v1/mobile/enroll` whose initial config fetch failed transiently.
    @discardableResult
    func retryPendingEnrollmentConfigDownload() async throws -> SetupBundle {
        guard !isEnrolling else {
            throw SkirosAPIError.invalidParameter("Enrollment is already in progress.")
        }
        guard let pending = pendingEnrolledCredentials else {
            throw SkirosAPIError.missingBearerToken
        }
        guard pending.installationID == pushRegistrationManager.installationID,
              UUID(uuidString: pending.installationID) != nil else {
            discardPendingEnrollment()
            throw SkirosAPIError.invalidParameter("Pending enrollment belongs to another installation. Mint a new code and enroll again.")
        }

        configMutationGeneration &+= 1
        let targetGeneration = configMutationGeneration
        activeEnrollOpID &+= 1
        let opID = activeEnrollOpID
        isEnrolling = true
        configSyncError = nil
        defer {
            if activeEnrollOpID == opID {
                isEnrolling = false
            }
        }
        return try await downloadConfigUsingPendingEnrollment(pending, expectedGeneration: targetGeneration)
    }

    func discardPendingEnrollment() {
        pendingEnrolledCredentials = nil
        clearPendingEnrollmentFromKeychain()
        configSyncError = nil
    }

    func cancelPendingEnrollmentInput() {
        pendingEnrollmentInput = nil
        pendingEnrollmentLinkError = nil
    }

    /// Refreshes `SetupBundle` via `GET /v1/mobile/config` using ONLY the saved enrolled
    /// `skirosBaseURL` and `skirosToken`.
    ///
    /// On ANY failure (network error, 5xx, 401 `invalid_token`, redirect, origin mismatch,
    /// token mismatch, invalid JSON, Keychain error), leaves the existing working `setupBundle`
    /// in Keychain and memory completely untouched. Stale completions after a newer enrollment,
    /// manual import, or reset are discarded safely.
    @discardableResult
    func syncConfigFromServer() async -> Bool {
        guard !isSyncingConfig && !isEnrolling else { return false }
        guard let existing = setupBundle else {
            configSyncError = "No Automation Server enrollment configured."
            return false
        }
        let baseURLString = existing.skirosBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let token = existing.skirosToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !baseURLString.isEmpty, !token.isEmpty else {
            configSyncError = "Automation Server URL or device token is missing. Enroll with your server first."
            return false
        }

        let targetGeneration = configMutationGeneration
        activeSyncOpID &+= 1
        let opID = activeSyncOpID
        isSyncingConfig = true
        configSyncError = nil
        defer {
            if activeSyncOpID == opID {
                isSyncingConfig = false
            }
        }

        do {
            let client = try SkirosAPIClient(baseURLString: baseURLString, bearerToken: token)
            let fetched = try await client.fetchMobileConfig()
            guard configMutationGeneration == targetGeneration else {
                return false
            }
            try applyValidatedSetupBundle(fetched, syncedFromServer: true, completedPendingEnrollment: nil)
            return true
        } catch let apiError as SkirosAPIError {
            guard configMutationGeneration == targetGeneration else {
                return false
            }
            switch apiError {
            case .invalidDeviceToken:
                configNeedsReenrollment = true
            case .unauthorized(let statusCode, _) where statusCode == 401:
                configNeedsReenrollment = true
            default:
                break
            }
            configSyncError = apiError.localizedDescription
            return false
        } catch {
            guard configMutationGeneration == targetGeneration else {
                return false
            }
            configSyncError = error.localizedDescription
            return false
        }
    }

    private func downloadConfigUsingPendingEnrollment(
        _ pending: PendingEnrolledServerCredentials,
        expectedGeneration: UInt64
    ) async throws -> SetupBundle {
        do {
            let client = try SkirosAPIClient(
                baseURLString: pending.skirosBaseURL,
                bearerToken: pending.skirosToken
            )
            let fetched = try await client.fetchMobileConfig()
            guard configMutationGeneration == expectedGeneration else {
                throw CancellationError()
            }
            try applyValidatedSetupBundle(fetched, syncedFromServer: true, completedPendingEnrollment: pending)
            return fetched
        } catch is CancellationError {
            throw CancellationError()
        } catch let apiError as SkirosAPIError {
            guard configMutationGeneration == expectedGeneration else {
                throw CancellationError()
            }
            switch apiError {
            case .invalidDeviceToken:
                if pendingEnrolledCredentials == pending {
                    pendingEnrolledCredentials = nil
                    clearPendingEnrollmentFromKeychain()
                }
            case .unauthorized(let statusCode, _) where statusCode == 401:
                if pendingEnrolledCredentials == pending {
                    pendingEnrolledCredentials = nil
                    clearPendingEnrollmentFromKeychain()
                }
            default:
                break
            }
            configSyncError = apiError.localizedDescription
            throw apiError
        } catch {
            guard configMutationGeneration == expectedGeneration else {
                throw CancellationError()
            }
            configSyncError = error.localizedDescription
            throw error
        }
    }

    private func clearPendingEnrollmentFromKeychain() {
        do {
            try keychain.clearPendingEnrollment()
        } catch {
            keychainError = "Failed to clear pending enrollment: \(error.localizedDescription)"
            Self.logger.error("Failed to clear pending enrollment in Keychain: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func applyValidatedSetupBundle(
        _ bundle: SetupBundle,
        syncedFromServer: Bool,
        completedPendingEnrollment: PendingEnrolledServerCredentials?
    ) throws {
        try keychain.saveSetupBundle(bundle)
        keychainError = nil
        setupBundle = bundle
        maxWords = bundle.maxWords

        if let completedPending = completedPendingEnrollment,
           pendingEnrolledCredentials == completedPending {
            pendingEnrolledCredentials = nil
            clearPendingEnrollmentFromKeychain()
        }

        configSyncError = nil
        configNeedsReenrollment = false
        if syncedFromServer {
            let now = Date()
            lastConfigSyncDate = now
            UserDefaults.standard.set(now, forKey: DefaultsKey.lastConfigSyncDate)
        }
        healthSyncManager.configure(skirosBaseURL: bundle.skirosBaseURL, bearerToken: bundle.skirosToken)
        pushRegistrationManager.configure(skirosBaseURL: bundle.skirosBaseURL, bearerToken: bundle.skirosToken)
        if selectedBotId == nil || !bundle.bots.contains(where: { $0.id == selectedBotId }) {
            let first = bundle.pinnedBots.first ?? bundle.bots[0]
            selectedBotId = first.id
            UserDefaults.standard.set(first.id, forKey: DefaultsKey.selectedBotId)
        }
        syncWidgetSnapshot(from: bundle)

        // Compare against the bundle actually installed in `voiceEngine` (not the latest saved
        // `setupBundle`) so a second unchanged refresh can NEVER cancel a deferred key/routing rebuild.
        let installedBundle = installedVoiceEngineBundle
        let hasRoutingChange: Bool
        if let installedBundle {
            hasRoutingChange = Self.hasThreadRoutingChange(from: installedBundle.bots, to: bundle.bots)
        } else {
            hasRoutingChange = true
        }

        let needsEngineRebuild: Bool
        if voiceEngine == nil || installedBundle == nil {
            needsEngineRebuild = true
        } else if let installedBundle {
            needsEngineRebuild =
                installedBundle.elevenLabsKey != bundle.elevenLabsKey
                || installedBundle.jevKey != bundle.jevKey
                || installedBundle.t3BaseURL != bundle.t3BaseURL
                || installedBundle.skirosBaseURL != bundle.skirosBaseURL
                || hasRoutingChange
        } else {
            needsEngineRebuild = true
        }

        if !needsEngineRebuild {
            pendingVoiceEngineRebuild = false
            if installedBundle?.bots != bundle.bots, let engine = voiceEngine {
                let updatedBots = bundle.bots
                installedVoiceEngineBundle = bundle
                Task { await engine.updateBots(updatedBots) }
            } else {
                installedVoiceEngineBundle = bundle
            }
        } else if voiceEngine != nil && voiceState.phase.isSessionActive {
            // Defer ALL engine and bot-list mutations while a key/host/thread-routing rebuild
            // is pending during an active voice turn so `installedVoiceEngineBundle` always
            // matches the live engine's exact routing table.
            pendingVoiceEngineRebuild = true
        } else {
            pendingVoiceEngineRebuild = false
            rebuildVoiceEngine(preserveConversations: voiceEngine != nil)
        }
    }

    /// Returns `true` when any existing bot ID was removed or changed its `threadId` destination.
    private static func hasThreadRoutingChange(from oldBots: [BotProfile], to newBots: [BotProfile]) -> Bool {
        let newById = Dictionary(uniqueKeysWithValues: newBots.map { ($0.id, $0) })
        for oldBot in oldBots {
            guard let updated = newById[oldBot.id], updated.threadId == oldBot.threadId else {
                return true
            }
        }
        return false
    }

    private func syncWidgetSnapshot(from bundle: SetupBundle) {
        let snapshot = WidgetSnapshot.from(bots: bundle.bots)
        do {
            let saved = try snapshot.saveToAppGroup()
            if !saved {
                Self.logger.warning("Widget snapshot App Group container unavailable; skipping widget write.")
            }
        } catch {
            Self.logger.error("Failed to save widget snapshot: \(error.localizedDescription, privacy: .public)")
        }
        WidgetCenter.shared.reloadAllTimelines()
    }

    private func clearWidgetSnapshot() {
        do {
            _ = try WidgetSnapshot.clearFromAppGroup()
        } catch {
            Self.logger.error("Failed to clear stale widget snapshot: \(error.localizedDescription, privacy: .public)")
        }
        WidgetCenter.shared.reloadAllTimelines()
    }

    @discardableResult
    func pairT3(rawInput: String) async throws -> T3SessionCredentials {
        let parsed = try T3PairingInput.parse(rawInput, fallbackBaseURL: setupBundle?.t3OriginURL)
        return try await pair(input: parsed)
    }

    @discardableResult
    func pairT3(host: String, code: String) async throws -> T3SessionCredentials {
        let parsed = try T3PairingInput.parse(host: host, code: code)
        return try await pair(input: parsed)
    }

    private func pair(input: T3PairingInput) async throws -> T3SessionCredentials {
        let previousStatus = connectionStatus
        connectionStatus = .connecting
        do {
            // Pair first without wiping the active session/drafts; `t3Client.pair` tears down
            // the old socket ONLY after authentication against the new server succeeds.
            let paired = try await t3Client.pair(input: input, clientLabel: UIDevice.current.name)
            disconnectGeneration &+= 1
            selectionGeneration &+= 1
            activeSubscriptionTask?.cancel()
            activeSubscriptionTask = nil
            inFlightConnectTask?.cancel()
            inFlightConnectTask = nil
            await voiceEngine?.resetForNewPairing()
            keychainError = nil
            credentials = paired
            connectionStatus = .paired(label: paired.environmentLabel)
            rebuildVoiceEngine()
            return paired
        } catch {
            // Preserve the previous session, drafts, and connection on failed pairing attempts,
            // without overwriting a newer connection error that arrived while pairing was in flight.
            if case .connecting = connectionStatus {
                connectionStatus = (credentials != nil) ? previousStatus : .error(error.localizedDescription)
            }
            throw error
        }
    }

    func selectBot(_ bot: BotProfile) {
        selectedBotId = bot.id
        UserDefaults.standard.set(bot.id, forKey: DefaultsKey.selectedBotId)
        revealQueuedUrgentAlertIfNeeded(for: bot.id)
        Task {
            await voiceEngine?.selectBot(id: bot.id)
        }
        selectionGeneration &+= 1
        let targetGeneration = selectionGeneration
        let targetBotId = bot.id
        let targetThreadId = bot.threadId

        let shouldResubscribe: Bool
        let label: String
        switch connectionStatus {
        case .connected(let currentLabel):
            shouldResubscribe = true
            label = currentLabel
        case .connecting:
            shouldResubscribe = credentials != nil
            label = credentials?.environmentLabel ?? "T3"
        default:
            shouldResubscribe = false
            label = ""
        }

        guard shouldResubscribe else { return }
        activeSubscriptionTask?.cancel()
        connectionStatus = .connecting
        activeSubscriptionTask = Task {
            do {
                _ = try await t3Client.subscribeThread(threadId: targetThreadId)
                try await t3Client.waitUntilSynchronized(threadId: targetThreadId)
                guard !Task.isCancelled,
                      self.selectionGeneration == targetGeneration,
                      self.selectedBotId == targetBotId else {
                    return
                }
                self.connectionStatus = .connected(label: label)
            } catch is CancellationError {
                return
            } catch T3WebSocketError.authExpired {
                guard self.selectionGeneration == targetGeneration else { return }
                self.connectionStatus = .authExpired
            } catch {
                guard self.selectionGeneration == targetGeneration else { return }
                self.connectionStatus = .error(error.localizedDescription)
            }
        }
    }

    func completeOnboarding() {
        onboardingCompleted = true
        UserDefaults.standard.set(true, forKey: DefaultsKey.onboardingCompleted)
        rebuildVoiceEngine()
        Task { await connectIfPaired() }
        Task {
            await healthSyncManager.startBackgroundDeliveryIfNeeded()
            _ = await healthSyncManager.syncNow(reason: "onboarding_complete")
        }
        Task {
            await pushRegistrationManager.registerForRemoteNotificationsIfAuthorized()
        }
    }

    func handleForegroundActivation() async {
        let shouldSyncHealth = healthSyncManager.isConfigured && !healthSyncManager.hasPermanentError
        let healthTask = Task {
            if shouldSyncHealth {
                _ = await healthSyncManager.syncNow(reason: "foreground")
            }
        }
        let pushTask = Task {
            await pushRegistrationManager.registerForRemoteNotificationsIfAuthorized()
        }
        await connectIfPaired()
        await healthTask.value
        await pushTask.value
    }

    func connectIfPaired() async {
        guard let credentials else {
            connectionStatus = .disconnected
            return
        }
        if await t3Client.isConnected, case .connected = connectionStatus {
            return
        }
        if let existingTask = inFlightConnectTask {
            await existingTask.value
            return
        }

        let targetDisconnectGen = disconnectGeneration
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.inFlightConnectTask = nil }

            self.activeSubscriptionTask?.cancel()
            self.connectionStatus = .connecting
            self.startEventListenerIfNeeded()
            await self.voiceEngine?.startObservingTransport()
            do {
                _ = try await self.t3Client.verifyPairedEnvironment()
                try await self.t3Client.connect()
                guard self.disconnectGeneration == targetDisconnectGen else { return }

                // Subscribe the latest requested bot (preserving any cold widget/Action Button target).
                var attempts = 0
                while attempts < 4 {
                    attempts += 1
                    guard self.disconnectGeneration == targetDisconnectGen else { return }
                    guard let bot = self.selectedBot else { break }
                    let expectedBotId = bot.id
                    _ = try await self.t3Client.subscribeThread(threadId: bot.threadId)
                    try await self.t3Client.waitUntilSynchronized(threadId: bot.threadId)
                    guard self.disconnectGeneration == targetDisconnectGen else { return }
                    if self.selectedBotId == expectedBotId {
                        break
                    }
                }
                guard self.disconnectGeneration == targetDisconnectGen else { return }
                self.connectionStatus = .connected(label: credentials.environmentLabel)
            } catch T3WebSocketError.authExpired {
                guard self.disconnectGeneration == targetDisconnectGen else { return }
                self.connectionStatus = .authExpired
            } catch T3AuthError.sessionExpired {
                guard self.disconnectGeneration == targetDisconnectGen else { return }
                self.connectionStatus = .authExpired
            } catch T3AuthError.environmentMismatch {
                guard self.disconnectGeneration == targetDisconnectGen else { return }
                self.connectionStatus = .authExpired
            } catch {
                guard self.disconnectGeneration == targetDisconnectGen else { return }
                self.connectionStatus = .error(error.localizedDescription)
            }
        }
        inFlightConnectTask = task
        await task.value
    }

    func disconnect() async {
        disconnectGeneration &+= 1
        activeSubscriptionTask?.cancel()
        activeSubscriptionTask = nil
        inFlightConnectTask?.cancel()
        inFlightConnectTask = nil
        selectionGeneration &+= 1
        await voiceEngine?.stopSession(preserveDraft: true)
        await voiceEngine?.resetSubscriptions()
        eventListenerTask?.cancel()
        eventListenerTask = nil
        await t3Client.disconnect()
        if let credentials {
            if case .connected = connectionStatus {
                connectionStatus = .paired(label: credentials.environmentLabel)
            } else if case .connecting = connectionStatus {
                connectionStatus = .paired(label: credentials.environmentLabel)
            }
        } else {
            connectionStatus = .disconnected
        }
    }

    func clearPairing() async throws {
        await disconnect()
        do {
            try await auth.clearSession()
            keychainError = nil
            credentials = nil
            connectionStatus = .disconnected
        } catch {
            keychainError = "Failed to clear Keychain session: \(error.localizedDescription)"
            throw error
        }
    }

    func resetOnboarding() async {
        configMutationGeneration &+= 1
        activeEnrollOpID &+= 1
        activeSyncOpID &+= 1
        isEnrolling = false
        isSyncingConfig = false
        pendingEnrolledCredentials = nil
        clearPendingEnrollmentFromKeychain()
        pendingEnrollmentInput = nil
        pendingEnrollmentLinkError = nil
        configSyncError = nil
        configNeedsReenrollment = false
        pendingVoiceEngineRebuild = false

        await disconnect()
        onboardingCompleted = false
        UserDefaults.standard.set(false, forKey: DefaultsKey.onboardingCompleted)
        if setupBundle == nil {
            clearWidgetSnapshot()
        }
    }

    // MARK: - Voice Engine Wiring

    private func rebuildVoiceEngine(preserveConversations: Bool = false) {
        voiceEngineRebuildGeneration &+= 1
        let targetRebuildGen = voiceEngineRebuildGeneration

        if preserveConversations, let previousEngine = voiceEngine {
            Task { @MainActor [weak self] in
                guard let self else { return }
                let preserved = await previousEngine.exportPreservedBotStates()
                guard self.voiceEngineRebuildGeneration == targetRebuildGen else { return }
                if self.voiceState.phase.isSessionActive {
                    self.pendingVoiceEngineRebuild = true
                    return
                }
                self.installFreshVoiceEngine(restoring: preserved)
            }
            return
        }

        installFreshVoiceEngine(restoring: [:])
    }

    private func installFreshVoiceEngine(restoring preserved: [String: VoiceSessionEngine.PreservedBotState]) {
        voiceStateTask?.cancel()
        voiceStateTask = nil
        let previousEngine = voiceEngine
        if let previousEngine {
            Task { await previousEngine.shutdown() }
        }

        let previousInstalledThreads = Set(installedVoiceEngineBundle?.bots.map(\.threadId) ?? [])

        guard let bundle = setupBundle else {
            voiceEngine = nil
            installedVoiceEngineBundle = nil
            voiceState = VoiceUIState.empty()
            for oldThreadId in previousInstalledThreads.sorted() {
                Task { try? await self.t3Client.unsubscribeThread(threadId: oldThreadId) }
            }
            liveAudioSession.setCallbacks(
                onRemotePlayPause: nil,
                onRouteDisconnected: nil,
                onRouteChanged: { [weak self] snapshot in
                    Task { @MainActor in
                        self?.applyAudioRouteSnapshot(snapshot)
                    }
                }
            )
            updateIdleTimer()
            return
        }

        let skirosURL = try? SetupBundle.normalizeOriginURL(bundle.skirosBaseURL)
        let effectiveT3Origin = credentials?.baseURL ?? bundle.t3OriginURL
        let probe = HTTPReachabilityProbe(
            t3BaseURL: effectiveT3Origin,
            skirosBaseURL: skirosURL
        )
        let scribeFactory = DefaultScribeSessionFactory(apiKey: bundle.elevenLabsKey)
        let ttsClient = ElevenTTSClient(apiKey: bundle.elevenLabsKey)
        let jevKey = bundle.jevKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let gatekeeper: any TurnEndGatekeeper = JevTurnEndGatekeeper(apiKey: jevKey)

        let engine = VoiceSessionEngine(
            bots: bundle.bots,
            initialBotId: selectedBotId,
            actionButtonDefaultBotId: bundle.pinnedBots.first?.id ?? bundle.bots.first?.id,
            config: VoiceTimingConfig(maxWords: maxWords),
            scribeFactory: scribeFactory,
            transport: t3Client,
            ttsClient: ttsClient,
            audioCues: audioCuePlayer,
            audioIO: liveAudioSession,
            reachabilityProbe: probe,
            gatekeeper: gatekeeper,
            bargeInEnabled: voiceBargeInEnabled
        )
        self.voiceEngine = engine
        self.installedVoiceEngineBundle = bundle
        let nextThreads = Set(bundle.bots.map(\.threadId))
        let removedThreads = previousInstalledThreads.subtracting(nextThreads)
        for oldThreadId in removedThreads.sorted() {
            Task { try? await self.t3Client.unsubscribeThread(threadId: oldThreadId) }
        }
        if preserved.isEmpty {
            self.voiceState = VoiceUIState.empty(bots: bundle.bots, selectedBotId: selectedBotId)
        }

        liveAudioSession.setCallbacks(
            onRemotePlayPause: {
                Task { await engine.handleRemotePlayPauseInterrupt() }
            },
            onRouteDisconnected: {
                Task { await engine.handleAudioRouteDisconnected() }
            },
            onRouteChanged: { [weak self] snapshot in
                Task { @MainActor in
                    self?.applyAudioRouteSnapshot(snapshot)
                }
            }
        )

        voiceStateTask = Task { [weak self] in
            guard let self else { return }
            if !preserved.isEmpty {
                await engine.restorePreservedBotStates(preserved)
            }
            await engine.startObservingTransport()
            let stream = await engine.makeStateStream()
            for await snapshot in stream {
                if Task.isCancelled { break }
                self.voiceState = snapshot
                if let activeId = snapshot.activeBot?.id, self.selectedBotId != activeId {
                    self.selectedBotId = activeId
                    UserDefaults.standard.set(activeId, forKey: DefaultsKey.selectedBotId)
                }
                if let threadToOpen = snapshot.openInT3ThreadId {
                    self.openInT3(threadId: threadToOpen)
                }
                self.updateIdleTimer()
                if self.pendingVoiceEngineRebuild && !snapshot.phase.isSessionActive {
                    self.pendingVoiceEngineRebuild = false
                    self.rebuildVoiceEngine(preserveConversations: true)
                    break
                }
            }
        }
    }

    private func applyAudioRouteSnapshot(_ snapshot: AudioRouteSnapshot) {
        audioRoutePreference = snapshot.preference
        availableAudioRoutes = snapshot.availableRoutes
        activeRouteDescription = snapshot.activeDescription
    }

    private func startEventListenerIfNeeded() {
        guard eventListenerTask == nil else { return }
        eventListenerTask = Task { [weak self] in
            guard let self else { return }
            let stream = await self.t3Client.makeEventStream()
            for await event in stream {
                if Task.isCancelled { break }
                switch event {
                case .authExpired:
                    self.connectionStatus = .authExpired
                case .disconnected(let reason):
                    self.connectionStatus = .error("Disconnected: \(reason)")
                case .reconnected:
                    if let bot = self.selectedBot, let label = self.credentials?.environmentLabel {
                        do {
                            try await self.t3Client.waitUntilSynchronized(threadId: bot.threadId)
                            self.connectionStatus = .connected(label: label)
                        } catch {
                            self.connectionStatus = .error(error.localizedDescription)
                        }
                    }
                default:
                    break
                }
            }
        }
    }

    private func configureBatteryObserver() {
        if let observer = batteryObserver {
            NotificationCenter.default.removeObserver(observer)
            batteryObserver = nil
        }
        UIDevice.current.isBatteryMonitoringEnabled = keepScreenOnWhileCharging
        guard keepScreenOnWhileCharging else { return }
        batteryObserver = NotificationCenter.default.addObserver(
            forName: UIDevice.batteryStateDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.updateIdleTimer()
            }
        }
    }

    private func updateIdleTimer() {
        if voiceState.phase.isSessionActive {
            UIApplication.shared.isIdleTimerDisabled = true
            return
        }
        guard keepScreenOnWhileCharging else {
            UIApplication.shared.isIdleTimerDisabled = false
            return
        }
        let state = UIDevice.current.batteryState
        UIApplication.shared.isIdleTimerDisabled = (state == .charging || state == .full)
    }

    // MARK: - Urgent Alerts & Push

    var isSpeaking: Bool {
        if case .speaking = voiceState.phase { return true }
        return false
    }

    var isReadingUrgentAlert: Bool {
        if case .speaking(let replyId) = voiceState.phase {
            return replyId.hasPrefix("urgent-alert:")
        }
        return false
    }

    func handleIncomingURL(_ url: URL) {
        // Enrollment deep links work both during onboarding and when already onboarded.
        // Never auto-enroll and never log the URL or OTP; stage for explicit user host confirmation.
        if url.scheme?.lowercased() == MobileEnrollInput.deepLinkScheme,
           url.host?.lowercased() == MobileEnrollInput.deepLinkHost {
            do {
                let parsed = try MobileEnrollInput.parse(url: url)
                pendingEnrollmentLinkError = nil
                pendingEnrollmentInput = parsed
            } catch {
                pendingEnrollmentInput = nil
                pendingEnrollmentLinkError = error.localizedDescription
            }
            return
        }

        guard !needsOnboarding else { return }
        if let alert = UrgentAlertParser.parseDeepLink(url) {
            handleUrgentAlert(alert, action: .openCard)
            return
        }
        if UrgentAlertParser.isActionButtonDeepLink(url) {
            handlePublicActionButtonURL()
            return
        }
        if let talkBotId = UrgentAlertParser.parseTalkToBotDeepLink(url) {
            startListeningForBot(id: talkBotId)
            return
        }
        if let botId = UrgentAlertParser.parseBotDeepLink(url),
           !isSpeaking,
           let bot = setupBundle?.bots.first(where: { $0.id == botId }) {
            selectBot(bot)
        }
    }

    func handleForegroundUrgentAlertNotification(_ alert: UrgentAlert) {
        guard !needsOnboarding else { return }
        let bots = setupBundle?.bots ?? []
        _ = urgentAlertStore.receivePassiveForeground(
            alert,
            isVoiceSessionActive: isVoiceSessionActive,
            isSpeaking: isSpeaking,
            activeBotId: selectedBotId,
            bots: bots
        )
        syncUrgentAlertPublishedState()
    }

    func handleUrgentAlert(_ alert: UrgentAlert, action: UrgentAlertAction) {
        guard !needsOnboarding else { return }
        let bots = setupBundle?.bots ?? []
        let outputRoute = pushRegistrationManager.currentAudioOutputRouteKind()
        let effect = urgentAlertStore.receiveUserAction(
            alert,
            action: action,
            isVoiceSessionActive: isVoiceSessionActive,
            isSpeaking: isSpeaking,
            isCapturingAudio: voiceState.phase.isListeningLike,
            activeBotId: selectedBotId,
            outputRoute: outputRoute,
            bots: bots
        )
        syncUrgentAlertPublishedState()

        switch effect {
        case .queued, .presentValidationError:
            break

        case .presentCard(_, let bot):
            if let bot, selectedBotId != bot.id {
                selectBotPreservingUrgentAlertState(bot)
            }

        case .switchAndReadAloud(let resolvedAlert, let bot, let isAutomatic):
            if selectedBotId != bot.id {
                selectedBotId = bot.id
                UserDefaults.standard.set(bot.id, forKey: DefaultsKey.selectedBotId)
            }
            speakUrgentAlertThroughEngine(resolvedAlert, bot: bot, isAutomatic: isAutomatic)

        case .switchAndReplyByVoice(_, let bot):
            if selectedBotId != bot.id {
                selectedBotId = bot.id
                UserDefaults.standard.set(bot.id, forKey: DefaultsKey.selectedBotId)
            }
            let engine = voiceEngine
            let targetBotId = bot.id
            Task {
                _ = await engine?.startListeningForBot(id: targetBotId)
            }
        }
    }

    func readActiveUrgentAlertAloud() {
        guard !needsOnboarding else { return }
        guard let alert = activeUrgentAlert else { return }
        let matchedBot = setupBundle?.bots.first(where: { $0.id == alert.botId })
        speakUrgentAlertThroughEngine(alert, bot: matchedBot, isAutomatic: false)
    }

    func dismissActiveUrgentAlert() {
        let dismissedId = activeUrgentAlert?.id
        let bots = setupBundle?.bots ?? []
        _ = urgentAlertStore.dismissActiveAlert(bots: bots)
        syncUrgentAlertPublishedState()

        if let dismissedId, let engine = voiceEngine {
            Task { await engine.stopUrgentAlertPlayback(alertId: dismissedId) }
        }
    }

    private func revealQueuedUrgentAlertIfNeeded(for botId: String) {
        let bots = setupBundle?.bots ?? []
        guard let next = urgentAlertStore.revealNextQueuedAlert(forBotId: botId, bots: bots) else {
            return
        }
        syncUrgentAlertPublishedState()

        let matchedBot = bots.first(where: { $0.id == next.alert.botId })
        switch next.pendingAction {
        case .readAloud:
            speakUrgentAlertThroughEngine(next.alert, bot: matchedBot, isAutomatic: false)
        case .replyByVoice:
            if let matchedBot,
               case .matched = UrgentAlertStore.resolveBot(for: next.alert, in: bots),
               let engine = voiceEngine {
                Task { _ = await engine.startListeningForBot(id: matchedBot.id) }
            }
        case .openCard:
            break
        }
    }

    private func selectBotPreservingUrgentAlertState(_ bot: BotProfile) {
        selectedBotId = bot.id
        UserDefaults.standard.set(bot.id, forKey: DefaultsKey.selectedBotId)
        Task {
            await voiceEngine?.selectBot(id: bot.id)
        }
    }

    private func speakUrgentAlertThroughEngine(
        _ alert: UrgentAlert,
        bot: BotProfile?,
        isAutomatic: Bool
    ) {
        guard let engine = voiceEngine else { return }
        let botName = bot?.name ?? alert.botId
        let summary = alert.spokenSummary
        let spokenText = summary.isEmpty ? "\(botName) sent an urgent alert." : summary
        let pushManager = pushRegistrationManager

        // Recheck live audio route immediately before starting automatic playback (Finding 6).
        let routeCheck: (@Sendable () async -> Bool)? = isAutomatic
            ? { @MainActor in
                let latestRoute = pushManager.currentAudioOutputRouteKind()
                return UrgentAlertRoutingPolicy.shouldAutoReadOnTap(
                    outputRoute: latestRoute,
                    action: .openCard
                )
            }
            : nil

        Task {
            _ = await engine.speakUrgentAlert(
                alertId: alert.id,
                text: spokenText,
                botId: alert.botId,
                isAutomatic: isAutomatic,
                shouldProceedBeforePlayback: routeCheck
            )
        }
    }

    private func syncUrgentAlertPublishedState() {
        activeUrgentAlert = urgentAlertStore.activeAlert
        activeUrgentAlertValidationError = urgentAlertStore.activeValidationError
        unreadUrgentAlertBotIds = urgentAlertStore.unreadBotIds
    }
}

extension Color {
    init(hex: String) {
        let cleaned = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var int: UInt64 = 0
        Scanner(string: cleaned).scanHexInt64(&int)
        let r, g, b: Double
        if cleaned.count == 6 {
            r = Double((int >> 16) & 0xFF) / 255.0
            g = Double((int >> 8) & 0xFF) / 255.0
            b = Double(int & 0xFF) / 255.0
        } else {
            r = 0.25
            g = 0.52
            b = 0.96
        }
        self.init(red: r, green: g, blue: b)
    }
}
