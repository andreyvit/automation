import ActivityKit
import AVFAudio
import AutomationMobileCore
import Foundation
import Observation
import os
import SwiftUI
import UIKit
import UserNotifications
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
            return "Re-enroll with Automation Server"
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
    private static let logger = Logger(subsystem: "com.tarantsov.automation.mobile", category: "AppState")

    private enum DefaultsKey {
        static let onboardingCompleted = "mobile.onboardingCompleted"
        static let selectedBotId = "mobile.selectedBotId"
        static let keepScreenOnWhileCharging = "mobile.keepScreenOnWhileCharging"
        static let voiceBargeInEnabled = "mobile.voiceBargeInEnabled"
        static let lastConfigSyncDate = "mobile.lastConfigSyncDate"
    }

    let keychain: KeychainStore
    private(set) var botClient: MobileBotTransport?
    let healthSyncManager: HealthSyncManager
    let pushRegistrationManager: PushRegistrationManager
    let liveAudioSession: LiveAudioSession
    let audioCuePlayer: AudioCuePlayer

    var setupBundle: SetupBundle?
    var selectedBotId: String?
    var connectionStatus: T3ConnectionStatus = .disconnected
    var navigationError: String?
    var photoError: String?
    private(set) var preparingPhotos: [String: Int] = [:]
    var photoScope: String? {
        guard !pendingVoiceEngineRebuild, let bundle = installedVoiceEngineBundle,
              let origin = try? SetupBundle.normalizeOriginURL(bundle.skirosBaseURL) else { return nil }
        return origin.absoluteString + "|" + pushRegistrationManager.installationID
    }
    private var deliveryBackground = UIBackgroundTaskIdentifier.invalid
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
    private(set) var currentSpeed = LiveAudioSession.defaultSpeedTenths
    var activeUrgentAlert: UrgentAlert?
    var activeUrgentAlertValidationError: String?
    var unreadUrgentAlertBotIds: Set<String> = []
    var alertOpen = UrgentAlertOpen()
    private var urgentAlertStore = UrgentAlertStore()
    var audioRoutePreference: AudioRoutePreference
    var availableAudioRoutes: [AudioRoutePreference]
    var microphoneRoute: AudioRouteSnapshot?
    var activeRouteDescription: String
    var voiceBargeInEnabled: Bool
    #if DEBUG
    var debugPageResponse: PageResponseStatus = .idle
    var debugFrozenNow: Date?
    var debugAgentHoverID: String?
    var debugPresentOverflowSheet: Bool = false
    var isDebugFixtureMode: Bool = false
    #endif
    private var configMutationGeneration: UInt64 = 0
    private var activeEnrollOpID: UInt64 = 0
    private var activeSyncOpID: UInt64 = 0
    private var voiceEngineRebuildGeneration: UInt64 = 0
    private var pendingVoiceEngineRebuild: Bool = false
    private var installedVoiceEngineBundle: SetupBundle?

    var keepScreenOnWhileCharging: Bool {
        didSet {
            UserDefaults.standard.set(keepScreenOnWhileCharging, forKey: DefaultsKey.keepScreenOnWhileCharging)
            configureBatteryObserver()
            updateIdleTimer()
        }
    }

    private var voiceEngine: VoiceSessionEngine?
    private var voiceForeground = UIApplication.shared.applicationState == .active
    private var walk: Activity<WalkAttributes>?
    private var startingWalk = false
    private var lastWalkState: WalkAttributes.ContentState?
    private var walkObserver: Task<Void, Never>?
    private var voiceStateTask: Task<Void, Never>?
    private var eventListenerTask: Task<Void, Never>?
    private var batteryObserver: NSObjectProtocol?

    init(keychain: KeychainStore = KeychainStore()) {
        VoiceDiagnostics.record("launch")
        self.keychain = keychain
        let healthManager = HealthSyncManager()
        self.healthSyncManager = healthManager
        let pushManager = PushRegistrationManager(keychain: keychain)
        self.pushRegistrationManager = pushManager
        let defaults = UserDefaults.standard
        let savedBargeIn = defaults.object(forKey: DefaultsKey.voiceBargeInEnabled) == nil
            ? true
            : defaults.bool(forKey: DefaultsKey.voiceBargeInEnabled)

        let audioSession = LiveAudioSession()
        self.liveAudioSession = audioSession
        self.audioCuePlayer = AudioCuePlayer(audioSession: audioSession)
        let initialRouteSnapshot = audioSession.currentRouteSnapshot()
        self.audioRoutePreference = initialRouteSnapshot.preference
        self.availableAudioRoutes = initialRouteSnapshot.availableRoutes
        self.activeRouteDescription = initialRouteSnapshot.activeDescription
        self.microphoneRoute = initialRouteSnapshot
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

        self.setupBundle = storedBundle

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
        self.onboardingCompleted = savedCompleted && storedBundle != nil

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

        restoreSpeed(for: resolvedBotId)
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
        self.healthSyncManager = HealthSyncManager()
        self.pushRegistrationManager = PushRegistrationManager(debugPreview: true)
        let audioSession = LiveAudioSession()
        self.liveAudioSession = audioSession
        self.audioCuePlayer = AudioCuePlayer(audioSession: audioSession)
        self.audioRoutePreference = .phone
        self.availableAudioRoutes = AudioRoutePreference.allCases
        self.activeRouteDescription = "Phone Speaker"
        self.voiceBargeInEnabled = true
        self.onboardingCompleted = true
        self.keepScreenOnWhileCharging = true
        self.voiceState = VoiceUIState.empty()
        self.isDebugFixtureMode = debugFixturePlaceholder
    }
    #endif

    var needsOnboarding: Bool {
        #if DEBUG
        if isDebugFixtureMode { return false }
        #endif
        return !onboardingCompleted || setupBundle == nil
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
        voiceState.phase.isSessionActive || voiceState.isPlayMode || voiceState.isCapturing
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
        ActionButtonIntentCoordinator.recordPress()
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

    func retryHistory() {
        guard let id = voiceState.activeBot?.id else { return }
        Task { [voiceEngine] in await voiceEngine?.retryHistory(botID: id) }
    }

    func skipAllReplies() {
        guard let botID = voiceState.activeBot?.id else { return }
        Task { await voiceEngine?.skipAllReplies(botID: botID) }
    }

    func replayTurn(id: String) {
        guard !needsOnboarding else { return }
        Task { await voiceEngine?.replayTurn(id: id) }
    }

    var voicePresentation: VoiceCommand?

    private func performVoiceCommand(_ command: VoiceCommand) async {
        switch command {
        case .help, .settings, .close, .audio, .setup, .discardEnrollment, .importBundle, .onboarding: voicePresentation = command
        case .reconnect: await connectToServer()
        case .retryConfig:
            if pendingEnrolledCredentials != nil && !isEnrolling {
                do { _ = try await retryPendingEnrollmentConfigDownload() }
                catch { voicePresentation = .settings }
            }
        case .faster: setVoiceSpeed(currentSpeed + 1)
        case .slower: setVoiceSpeed(currentSpeed - 1)
        case .speed(let value): setVoiceSpeed(value)
        case .interrupt(let enabled): setVoiceBargeInEnabled(enabled)
        case .screen(let enabled): keepScreenOnWhileCharging = enabled
        case .output(let preference): selectAudioRoute(preference)
        case .mic(let kind):
            if let kind {
                guard let input = microphoneRoute?.inputs.first(where: { $0.kind == kind }) else {
                    voicePresentation = .audio
                    return
                }
                liveAudioSession.selectMicrophone(input.uid)
            } else { liveAudioSession.selectMicrophone(nil) }
        case .sync: if !isSyncingConfig { _ = await syncConfigFromServer() }
        case .health:
            if healthSyncManager.isConfigured && !healthSyncManager.isSyncing {
                _ = await healthSyncManager.syncNow(reason: "manual_settings", allowRetryAfterPermanentError: true)
            }
        case .push:
            guard !pushRegistrationManager.isRegistering else { return }
            await pushRegistrationManager.registerForRemoteNotificationsIfAuthorized()
            await pushRegistrationManager.uploadTokenIfNeeded(force: true)
        case .readAlert: readActiveUrgentAlertAloud()
        case .dismissAlert:
            if let alert = activeUrgentAlert { closeUrgentAlert(displayed: alert) }
        case .stop, .agent, .replay, .previous, .pause, .discardDictation, .sendAndStop, .stopAfterReply: break // Handled by the engine.
        }
    }

    func beginPhotoPreparation(botID: String) { preparingPhotos[botID, default: 0] += 1 }

    func endPhotoPreparation(botID: String) {
        guard let count = preparingPhotos[botID] else { return }
        preparingPhotos[botID] = count > 1 ? count - 1 : nil
    }

    func photoJPEG(id: String) async -> Data? {
        guard let voiceEngine, !pendingVoiceEngineRebuild else { return nil }
        let data = await voiceEngine.photoJPEG(id: id)
        guard self.voiceEngine === voiceEngine, !pendingVoiceEngineRebuild,
              voiceState.pendingPhotoIDs.contains(id) else { return nil }
        return data
    }

    func reportPhotoError(_ message: String) { photoError = message }

    func preparePhotoCapture() async -> Bool {
        guard let id = selectedBot?.id else { return false }
        if setupBundle?.bots.first(where: { $0.id == id })?.routeId?.isEmpty != false {
            guard await syncConfigFromServer() else {
                reportPhotoError("Connect to the server to update photo delivery, then try again.")
                return false
            }
        }
        guard let bundle = setupBundle, let engine = voiceEngine, !pendingVoiceEngineRebuild,
              let route = bundle.bots.first(where: { $0.id == id })?.routeId, !route.isEmpty else {
            reportPhotoError("Update the chat configuration before sending a photo.")
            return false
        }
        if selectedBot?.routeId != route {
            await engine.updateBots(bundle.mobileBots)
            guard engine === voiceEngine else { return false }
            let snapshot = await engine.currentState()
            guard engine === voiceEngine else { return false }
            applyVoiceState(snapshot)
        }
        return selectedBot?.id == id && selectedBot?.routeId == route
    }

    func sendPhoto(jpeg: Data, botID: String, routeID: String?, scope: String?) async throws {
        guard let scope, scope == photoScope, let voiceEngine, let routeID, !routeID.isEmpty,
              setupBundle?.bots.first(where: { $0.id == botID })?.routeId == routeID else {
            throw PhotoSendError.unavailable
        }
        try await voiceEngine.sendPhoto(jpeg: jpeg, botID: botID, routeID: routeID)
    }

    func retryVoiceMessage(id: String) { Task { [voiceEngine] in await voiceEngine?.retryVoiceMessage(id: id) } }
    func retryPhoto(id: String) { Task { await voiceEngine?.retryPhoto(id: id) } }
    func discardPhoto(id: String) { Task { await voiceEngine?.discardPhoto(id: id) } }

    private func finishDeliveryBackgroundTime() {
        guard deliveryBackground != .invalid else { return }
        UIApplication.shared.endBackgroundTask(deliveryBackground)
        deliveryBackground = .invalid
    }

    func clearVisibleDraft(botID: String) async {
        await voiceEngine?.clearVisibleDraft(botID: botID)
    }

    func discardCurrentDictation() async {
        await voiceEngine?.discardCurrentDictation()
    }

    func setVoiceForeground(_ active: Bool) {
        if active { liveAudioSession.refreshAudioRoute() }
        guard voiceForeground != active else { return }
        voiceForeground = active
        updateHeadsetControls()
        Task { [voiceEngine] in await voiceEngine?.setForeground(active) }
    }

    func startPlayMode() async {
        guard !needsOnboarding else { return }
        await voiceEngine?.startPlayMode()
    }

    func turnMicOn() async { await voiceEngine?.turnMicOn() }

    func turnMicOff() async { await voiceEngine?.turnMicOff() }

    func sendAndStop(awaitingOnly: Bool = false) async {
        await voiceEngine?.sendAndStop(awaitingOnly: awaitingOnly)
    }

    func stopVoiceSession(signalStop: Bool = false) async {
        await voiceEngine?.stopSession(preserveDraft: true, signalStop: signalStop)
    }

    func selectAudioRoute(_ preference: AudioRoutePreference) {
        VoiceDiagnostics.record("route", preference.rawValue)
        liveAudioSession.selectRouteOverride(preference)
    }

    func setVoiceBargeInEnabled(_ enabled: Bool) {
        voiceBargeInEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: DefaultsKey.voiceBargeInEnabled)
        Task { await voiceEngine?.setBargeInEnabled(enabled) }
    }

    // MARK: - Config, Enrollment & Lifecycle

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
                || installedBundle.skirosToken != bundle.skirosToken
                || installedBundle.skirosBaseURL != bundle.skirosBaseURL
                || hasRoutingChange
        } else {
            needsEngineRebuild = true
        }

        if !needsEngineRebuild {
            pendingVoiceEngineRebuild = false
            if installedBundle?.bots != bundle.bots, let engine = voiceEngine {
                let updatedBots = bundle.mobileBots
                installedVoiceEngineBundle = bundle
                Task { await engine.updateBots(updatedBots) }
            } else {
                installedVoiceEngineBundle = bundle
            }
        } else if voiceEngine != nil && isVoiceSessionActive {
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

    func selectBot(_ bot: BotProfile) {
        selectedBotId = bot.id
        UserDefaults.standard.set(bot.id, forKey: DefaultsKey.selectedBotId)
        revealQueuedUrgentAlertIfNeeded(for: bot.id)
        Task {
            await voiceEngine?.selectBot(id: bot.id)
        }
    }

    func completeOnboarding() {
        onboardingCompleted = true
        UserDefaults.standard.set(true, forKey: DefaultsKey.onboardingCompleted)
        rebuildVoiceEngine()
        Task { await connectToServer() }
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
        await connectToServer()
        await healthTask.value
        await pushTask.value
    }

    func connectToServer() async {
        guard let botClient else { return }
        startEventListenerIfNeeded()
        connectionStatus = .connecting
        do {
            try await botClient.connect()
            if self.botClient === botClient { connectionStatus = .connected(label: "Automation Server") }
        } catch {
            if self.botClient === botClient { connectionStatus = .error(error.localizedDescription) }
        }
    }

    func disconnect() async {
        await voiceEngine?.stopSession(preserveDraft: true)
        await voiceEngine?.resetSubscriptions()
        eventListenerTask?.cancel()
        eventListenerTask = nil
        await botClient?.disconnect()
        connectionStatus = .disconnected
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

        if preserveConversations, let previousEngine = voiceEngine,
           installedVoiceEngineBundle?.skirosBaseURL == setupBundle?.skirosBaseURL {
            Task { @MainActor [weak self] in
                guard let self else { return }
                let preserved = await previousEngine.exportPreservedBotStates()
                guard self.voiceEngineRebuildGeneration == targetRebuildGen else { return }
                if self.isVoiceSessionActive {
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
        eventListenerTask?.cancel()
        eventListenerTask = nil
        if let previous = botClient { Task { await previous.disconnect() } }
        botClient = nil
        let previousEngine = voiceEngine
        let shutdown = Task { await previousEngine?.shutdown() }
        finishDeliveryBackgroundTime()

        guard let bundle = setupBundle,
              let skirosURL = try? SetupBundle.normalizeOriginURL(bundle.skirosBaseURL),
              skirosURL.scheme == "https", !bundle.skirosToken.isEmpty else {
            voiceEngine = nil
            installedVoiceEngineBundle = nil
            applyVoiceState(.empty())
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
            if setupBundle != nil { connectionStatus = .error("Enroll with Automation Server") }
            return
        }

        let client = MobileBotTransport(origin: skirosURL, token: bundle.skirosToken, photos: { PhonePhotos() }, probeHandler: { url in
            let schemes = Bundle.main.object(forInfoDictionaryKey: "LSApplicationQueriesSchemes") as? [String] ?? []
            guard let scheme = url.scheme?.lowercased(), schemes.contains(scheme) else { return "unknown" }
            return UIApplication.shared.canOpenURL(url) ? "available" : "unavailable"
        })
        botClient = client
        let probe = HTTPReachabilityProbe(t3BaseURL: nil, skirosBaseURL: skirosURL)
        let scribeFactory = DefaultScribeSessionFactory(apiKey: bundle.elevenLabsKey)
        let ttsClient = ElevenTTSClient(apiKey: bundle.elevenLabsKey)
        let jevKey = bundle.jevKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let gatekeeper = JevTurnEndGatekeeper(apiKey: jevKey)

        let engine = VoiceSessionEngine(
            bots: bundle.mobileBots,
            initialBotId: selectedBotId,
            draftStore: VoiceDraftStore(server: skirosURL.absoluteString, installation: pushRegistrationManager.installationID),
            photoScope: skirosURL.absoluteString + "|" + pushRegistrationManager.installationID,
            reportPhotoError: { [weak self] message in self?.reportPhotoError(message) },
            actionButtonDefaultBotId: bundle.pinnedBots.first?.id ?? bundle.bots.first?.id,
            scribeFactory: scribeFactory,
            transport: client,
            ttsClient: ttsClient,
            audioCues: audioCuePlayer,
            audioIO: liveAudioSession,
            reachabilityProbe: probe,
            gatekeeper: gatekeeper,
            playbackClassifier: gatekeeper,
            bargeInEnabled: voiceBargeInEnabled,
            openLink: { [weak self] url in
                let navigating = url.scheme == "yandexnavi"
                guard UIApplication.shared.applicationState == .active else {
                    if navigating { self?.navigationError = "Open Automation Mobile and ask again to launch Yandex Navigator." }
                    return
                }
                if navigating { self?.navigationError = nil }
                UIApplication.shared.open(url, options: [:]) { [weak self] opened in
                    if !navigating && !opened { self?.navigationError = "iOS couldn’t open this link." }
                    if navigating && !opened {
                        self?.navigationError = "Couldn’t open Yandex Navigator. Check that the standalone app is installed."
                    }
                }
            },
            onCommand: { [weak self] command in await self?.performVoiceCommand(command) }
        )
        self.voiceEngine = engine
        self.installedVoiceEngineBundle = bundle
        if preserved.isEmpty {
            applyVoiceState(.empty(bots: bundle.bots, selectedBotId: selectedBotId))
        }

        liveAudioSession.setCallbacks(
            onRemotePlayPause: {
                if LiveAudioSession.headsetOutput {
                    Task { await engine.toggleHeadsetMic() }
                } else {
                    Task {
                        // A delayed headset command after disconnect must never send a draft.
                        guard case .speaking = await engine.currentState().phase else { return }
                        await engine.handleRemotePlayPauseInterrupt()
                    }
                }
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
            await shutdown.value
            guard !Task.isCancelled else { return }
            if !preserved.isEmpty {
                await engine.restorePreservedBotStates(preserved)
            }
            await engine.setForeground(self.voiceForeground)
            await engine.startObservingTransport()
            let stream = await engine.makeStateStream()
            for await snapshot in stream {
                if Task.isCancelled { break }
                self.applyVoiceState(snapshot)
                self.refreshWalk()
                if let activeId = snapshot.activeBot?.id, self.selectedBotId != activeId {
                    self.selectedBotId = activeId
                    UserDefaults.standard.set(activeId, forKey: DefaultsKey.selectedBotId)
                }
                self.updateIdleTimer()
                if self.pendingVoiceEngineRebuild && !self.isVoiceSessionActive {
                    self.pendingVoiceEngineRebuild = false
                    self.rebuildVoiceEngine(preserveConversations: true)
                    break
                }
            }
        }
    }

    private func applyVoiceState(_ snapshot: VoiceUIState) {
        let wasActive = isVoiceSessionActive
        let sending = snapshot.uploadingPhoto || snapshot.sendingVoice
        if sending && deliveryBackground == .invalid && !voiceState.uploadingPhoto && !voiceState.sendingVoice {
            deliveryBackground = UIApplication.shared.beginBackgroundTask(withName: "Send mobile message") { [weak self] in
                self?.finishDeliveryBackgroundTime()
            }
        } else if !sending {
            finishDeliveryBackgroundTime()
        }
        if voiceState.activeBot?.id != snapshot.activeBot?.id { restoreSpeed(for: snapshot.activeBot?.id) }
        voiceState = snapshot
        updateHeadsetControls()
        // Play can be silent between replies. Audio teardown does not end the session.
        if wasActive != isVoiceSessionActive {
            liveAudioSession.setVoiceSessionActive(isVoiceSessionActive)
        }
    }

    private func updateHeadsetControls() {
        let enabled = voiceState.isCapturing || (voiceForeground && voiceState.isPlayMode)
        liveAudioSession.setHeadsetControls(micOn: enabled ? !voiceState.isPlayMode : nil)
    }

    private func applyAudioRouteSnapshot(_ snapshot: AudioRouteSnapshot) {
        microphoneRoute = snapshot
        audioRoutePreference = snapshot.preference
        availableAudioRoutes = snapshot.availableRoutes
        activeRouteDescription = snapshot.activeDescription
    }

    private func startEventListenerIfNeeded() {
        guard eventListenerTask == nil else { return }
        eventListenerTask = Task { [weak self] in
            guard let self else { return }
            guard let client = self.botClient else { return }
            let stream = await client.makeEventStream()
            for await event in stream {
                if Task.isCancelled { break }
                switch event {
                case .authExpired:
                    self.connectionStatus = .authExpired
                case .disconnected(let reason):
                    self.connectionStatus = .error("Disconnected: \(reason)")
                case .reconnected:
                    self.connectionStatus = .connected(label: "Automation Server")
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
        if isVoiceSessionActive {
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

    func cancelUrgentPage(_ page: String) {
        let removed = activeUrgentAlert?.pageId == page
        if alertOpen.candidate == page { alertOpen.leave(background: false) }
        urgentAlertStore.cancelUrgentPage(page, bots: setupBundle?.bots ?? [])
        syncUrgentAlertPublishedState()
        if removed, let engine = voiceEngine {
            Task { await engine.stopUrgentAlertPlayback(alertId: page) }
        }
    }

    private func reconcileCanceledPages() {
        for page in urgentAlertStore.knownPages where PagerStopStore.isCanceled(page) {
            cancelUrgentPage(page)
        }
    }

    func presentPendingPage(openedAt: Date) async {
        reconcileCanceledPages()
        guard alertOpen.openedAt == openedAt, !needsOnboarding else { return }
        defer {
            if alertOpen.openedAt == openedAt, alertOpen.candidate == nil {
                alertOpen.leave(background: false)
            }
        }
        let original = activeUrgentAlert
        // Opening the app icon doesn't send a notification response. Recover the
        // newest pending page without treating it as a tap on a private audio route.
        let delivered = await UNUserNotificationCenter.current().deliveredNotifications()
        guard !Task.isCancelled, alertOpen.openedAt == openedAt, activeUrgentAlert == original,
              UIApplication.shared.applicationState == .active, !needsOnboarding else { return }
        reconcileCanceledPages()
        let alerts = delivered.compactMap {
            UrgentAlertParser.parseAPNsUserInfo($0.request.content.userInfo, receivedAt: $0.date)
        }
        let bots = setupBundle?.bots ?? []
        var pending = urgentAlertStore.pendingPageOnOpen(
            delivered: alerts, openedAt: openedAt, bots: bots, isStopped: PagerStopStore.isStopped
        )
        let resume = AlarmPageResume()
        if let stopped = resume.card(delivered: alerts, canceled: PagerStopStore.isCanceled),
           let id = stopped.decisionPageID {
            if urgentAlertStore.hasReplacement(for: stopped, delivered: alerts) {
                resume.clear(id)
            } else if pending == nil, case .matched = UrgentAlertStore.resolveBot(for: stopped, in: bots) {
                pending = stopped
            }
        }
        syncUrgentAlertPublishedState()
        guard let alert = pending else { return }
        if alert == activeUrgentAlert {
            alertOpen.present(alert)
            return
        }
        let effect = urgentAlertStore.receiveUserAction(
            alert, action: .openCard, isVoiceSessionActive: isVoiceSessionActive,
            isSpeaking: isSpeaking, isCapturingAudio: voiceState.isCapturing,
            activeBotId: selectedBotId, outputRoute: .unknown, bots: bots
        )
        syncUrgentAlertPublishedState()
        if case .presentCard(let resolved, let bot) = effect, let bot {
            if selectedBotId != bot.id { selectBotPreservingUrgentAlertState(bot) }
            alertOpen.present(resolved)
        }
    }

    func acknowledgeVisiblePage(_ page: String?) {
        guard UIApplication.shared.applicationState == .active,
              let id = page, activeUrgentAlert?.pageId == id,
              alertOpen.consume(visiblePage: id) == id else { return }
        if AlarmPageResume().candidate == id {
            AlarmPageResume().clear(id)
        } else if !PagerStopStore.isStopped(id) {
            WakeRequest.acknowledge(id)
            AlarmPageResume().clear(id)
        }
    }

    func replyWithOrb() {
        if let alert = activeUrgentAlert, alert.botId == voiceState.activeBot?.id, let id = alert.pageId {
            switch voiceState.phase {
            case .waitingForApproval, .listening(hasDraft: false), .offline: break
            case .paused where voiceState.canUndoDiscard: break
            default: WakeRequest.acknowledge(id)
            }
        }
        tapOrb()
    }

    func handleForegroundUrgentAlertNotification(_ alert: UrgentAlert) {
        reconcileCanceledPages()
        if let page = alert.pageId, PagerStopStore.isCanceled(page) { return }
        guard !needsOnboarding else { return }
        let bots = setupBundle?.bots ?? []
        urgentAlertStore.retireStoppedPredecessor(of: alert, bots: bots, isStopped: { PagerStopStore.status($0) == .stopped })
        let effect = urgentAlertStore.receivePassiveForeground(
            alert,
            isVoiceSessionActive: isVoiceSessionActive,
            isSpeaking: isSpeaking,
            activeBotId: selectedBotId,
            bots: bots
        )
        if effect != .queued, UIApplication.shared.applicationState == .active {
            alertOpen.invalidate()
        }
        syncUrgentAlertPublishedState()
    }

    func handleUrgentAlert(_ alert: UrgentAlert, action: UrgentAlertAction) {
        reconcileCanceledPages()
        if let page = alert.pageId, PagerStopStore.isCanceled(page) { return }
        guard !needsOnboarding else { return }
        let bots = setupBundle?.bots ?? []
        urgentAlertStore.retireStoppedPredecessor(of: alert, bots: bots, isStopped: { PagerStopStore.status($0) == .stopped })
        if alert.pageId != nil { alertOpen.invalidate() }
        let outputRoute = pushRegistrationManager.currentAudioOutputRouteKind()
        let effect = urgentAlertStore.receiveUserAction(
            alert,
            action: action,
            isVoiceSessionActive: isVoiceSessionActive,
            isSpeaking: isSpeaking,
            isCapturingAudio: voiceState.isCapturing,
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

    func readActiveUrgentAlertAloud(displayed: UrgentAlert? = nil) {
        reconcileCanceledPages()
        if let displayed, displayed != activeUrgentAlert { return }
        guard !needsOnboarding else { return }
        guard let alert = activeUrgentAlert else { return }
        if let id = alert.pageId { WakeRequest.acknowledge(id) }
        let matchedBot = setupBundle?.bots.first(where: { $0.id == alert.botId })
        speakUrgentAlertThroughEngine(alert, bot: matchedBot, isAutomatic: false)
    }

    private var pageResponses = PageResponses()

    func pageResponse(for alert: UrgentAlert) -> PageResponseStatus {
        #if DEBUG
        if isDebugFixtureMode { return debugPageResponse }
        #endif
        return pageResponses.status(for: alert)
    }

    func respond(to displayed: UrgentAlert, decision: PageDecision) {
        reconcileCanceledPages()
        guard urgentAlertStore.canAcknowledge(displayed),
              let request = pageResponses.begin(displayed, decision: decision) else { return }
        AlarmPageResume().clear(request.pageID)
        WakeRequest.acknowledge(request.pageID)
        let client = setupBundle.flatMap {
            try? SkirosAPIClient(baseURLString: $0.skirosBaseURL, bearerToken: $0.skirosToken)
        }
        Task { [weak self] in
            let result = await client?.respondToPage(request.pageID, decision: decision)
                ?? .terminal("Check your server setup. Close with X.")
            guard let self else { return }
            reconcileCanceledPages()
            if pageResponses.finish(request, result: result) {
                dismissActiveUrgentAlert(displayed: displayed)
            }
        }
    }

    func closeUrgentAlert(displayed: UrgentAlert) {
        reconcileCanceledPages()
        guard urgentAlertStore.canAcknowledge(displayed) else { return }
        if let id = displayed.pageId {
            AlarmPageResume().clear(id)
            if case .idle = pageResponses.status(for: displayed) { WakeRequest.acknowledge(id) }
        }
        dismissActiveUrgentAlert(displayed: displayed)
    }

    func dismissAcknowledgedPage(_ page: String) {
        if let alert = activeUrgentAlert, alert.pageId == page {
            dismissActiveUrgentAlert(displayed: alert)
        } else {
            urgentAlertStore.dismissPage(page, bots: setupBundle?.bots ?? [])
            syncUrgentAlertPublishedState()
        }
    }

    func dismissActiveUrgentAlert(displayed: UrgentAlert? = nil) {
        if let displayed, displayed != activeUrgentAlert { return }
        alertOpen.leave(background: false)
        let dismissedId = activeUrgentAlert?.pageId ?? activeUrgentAlert?.id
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
        alertOpen.leave(background: false)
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
                alertId: alert.pageId ?? alert.id,
                text: spokenText,
                botId: alert.botId,
                isAutomatic: isAutomatic,
                shouldProceedBeforePlayback: routeCheck
            )
        }
    }

    private func syncUrgentAlertPublishedState() {
        if let id = AlarmPageResume().candidate, urgentAlertStore.wasReplaced(id) {
            AlarmPageResume().clear(id)
        }
        pageResponses.present(urgentAlertStore.activeAlert)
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

#if DEBUG
import AVFoundation

extension AppState {
    func runEchoTest() async -> String {
        let previous = UIApplication.shared.isIdleTimerDisabled
        UIApplication.shared.isIdleTimerDisabled = true
        defer { UIApplication.shared.isIdleTimerDisabled = previous }
        do {
            guard AVAudioApplication.shared.recordPermission == .granted else {
                throw EchoProbe.Failure.microphonePermission
            }
            if CommandLine.arguments.contains("--route-check") {
                let audio = LiveAudioSession()
                let bytes = OSAllocatedUnfairLock(initialState: 0)
                let session = AVAudioSession.sharedInstance()
                func report(_ stage: String) {
                    let describe: (AVAudioSessionPortDescription) -> String = { "\($0.portType.rawValue) \($0.portName)" }
                    EchoProbe.log("\(stage) available=\((session.availableInputs ?? []).map(describe)) input=\(session.currentRoute.inputs.map(describe)) output=\(session.currentRoute.outputs.map(describe)) rate=\(session.sampleRate) bytes=\(bytes.withLock { $0 })")
                }
                report("before")
                try session.setCategory(.playAndRecord, mode: .default, options: [.allowBluetoothA2DP])
                try session.setActive(true)
                try await Task.sleep(for: .seconds(1))
                report("stereo")
                try session.setActive(false)
                try session.setCategory(.record, mode: .measurement)
                try session.setActive(true)
                try await Task.sleep(for: .seconds(1))
                report("record")
                try session.setActive(false)
                do {
                    try await audio.startCapture { chunk in bytes.withLock { $0 += chunk.count } }
                    report("started")
                    try await Task.sleep(for: .seconds(2))
                    report("settled")
                    let silence = AsyncThrowingStream<Data, Error> { continuation in
                        continuation.yield(Data(count: 24000))
                        continuation.finish()
                    }
                    try await audio.playPCM24kStream(silence)
                    report("played")
                } catch {
                    report("failed")
                    await audio.deactivateSession()
                    throw error
                }
                await audio.deactivateSession()
                EchoProbe.log("done route")
                return "Checked"
            }
            guard let bundle = try keychain.loadSetupBundle(), let voice = bundle.bots.first?.voiceId else {
                throw EchoProbe.Failure.noConfig
            }
            if CommandLine.arguments.contains("--intent-check") {
                let jev = JevTurnEndGatekeeper(apiKey: bundle.jevKey)
                for (index, text) in ["Uh-huh.", "I got it.", "Wait, I meant Tuesday.", "Repeat that, please.", "Yes, Andre, I-"].enumerated() {
                    let start = ContinuousClock.now
                    let result = await jev.playbackIntent(transcript: text, played: "Yes, Andrey. I got your whole phrase.")
                    EchoProbe.log("intent \(index) \(result) time=\(ContinuousClock.now - start)")
                }
                EchoProbe.log("done intent")
                return "Checked"
            }
            let probe = EchoProbe(key: bundle.elevenLabsKey, voice: voice)
            if CommandLine.arguments.contains("--capture-background") {
                let audio = LiveAudioSession()
                do {
                    try await audio.startCapture { _ in }
                    EchoProbe.log("switch")
                    try await Task.sleep(for: .seconds(4))
                    guard UIApplication.shared.applicationState == .background else { throw EchoProbe.Failure.route }
                    let passed = try await probe.backgroundPlayback(audio)
                    await audio.deactivateSession()
                    let stayed = UIApplication.shared.applicationState == .background
                    EchoProbe.log("done background=\(stayed) passed=\(passed && stayed)")
                    return passed && stayed ? "Passed" : "Failed"
                } catch {
                    await audio.deactivateSession()
                    throw error
                }
            }
            let passed = try await probe.run(external: CommandLine.arguments.contains("--echo-external"))
            return passed ? "Passed" : "Failed"
        } catch {
            EchoProbe.log("done failed \(EchoProbe.reason(error))")
            return "Failed"
        }
    }
}

private struct EchoProbe: Sendable {
    enum Failure: Error {
        case noConfig, microphonePermission, timeout, clipLength, route, monitor, render, capture, scribe
    }

    let key: String
    let voice: String

    static func log(_ message: String) {
        // devicectl --console may pipe stdout. Do not wait for stdio to flush before Mac say.
        FileHandle.standardOutput.write(Data("PROBE \(message)\n".utf8))
    }

    static func reason(_ error: Error) -> String {
        // Service errors may contain response bodies or request details.
        if let failure = error as? Failure { return String(describing: failure) }
        return String(describing: type(of: error))
    }

    private static func bounded<T: Sendable>(
        seconds: Int, _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask(operation: operation)
            group.addTask {
                try await Task.sleep(for: .seconds(seconds))
                throw Failure.timeout
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }

    private struct Clip: Sendable {
        var chunks: [(delay: Duration, pcm: Data)] = []
        var bytes = 0

        // Keep the original arrival gaps and chunk boundaries. Start at first PCM.
        func replay() -> AsyncThrowingStream<Data, Error> {
            AsyncThrowingStream { sink in
                let producer = Task {
                    let start = ContinuousClock.now
                    for chunk in chunks {
                        try await Task.sleep(until: start + chunk.delay, clock: .continuous)
                        sink.yield(chunk.pcm)
                    }
                    sink.finish()
                }
                sink.onTermination = { _ in producer.cancel() }
            }
        }
    }

    func backgroundPlayback(_ audio: LiveAudioSession) async throws -> Bool {
        let clip = Clip(chunks: [(.zero, Data(count: 144000))], bytes: 144000)
        await audio.stopCapture()
        let result = try await play(clip, audio: audio, external: false)
        return !result.interrupted
    }

    private func synthesize() async throws -> Clip {
        let client = ElevenTTSClient(apiKey: key)
        defer { withExtendedLifetime(client) {} }
        let stream = try await client.synthesizeReply(
            text: "Yes, Andrey. I got your whole phrase about fighting crosstalk, including the hesitation. Please check the calendar and tell me when the next meeting starts. Remember the purple umbrella.",
            voiceId: voice, timing: SpeechTiming()
        )
        var clip = Clip()
        var first: ContinuousClock.Instant?
        for try await pcm in stream {
            let now = ContinuousClock.now
            let start = first ?? now
            first = start
            clip.bytes += pcm.count
            guard clip.bytes <= 15 * 48_000 else {
                await client.cancelAll()
                throw Failure.clipLength
            }
            clip.chunks.append((now - start, pcm))
        }
        try Task.checkCancellation()
        guard clip.bytes >= 3 * 48_000 else { throw Failure.clipLength }
        return clip
    }

    func run(external: Bool) async throws -> Bool {
        Self.log("start pairs=2 external=\(external)")
        let clip = try await Self.bounded(seconds: 20) { try await synthesize() }
        Self.log("clip frames=\(clip.bytes / 2) chunks=\(clip.chunks.count)")
        var falsePositives = 0
        var echoTrials = 0
        var inconclusive = 0
        var detected = false
        for pair in 1...2 {
            let audio = LiveAudioSession()
            do {
                let trials = ["cold", "warm"] + (external && pair == 2 ? ["external"] : [])
                for trial in trials {
                    try Task.checkCancellation()
                    let control = trial == "external"
                    Self.log("trial pair=\(pair) kind=\(trial)")
                    let result = try await Self.bounded(seconds: 25) {
                        try await play(clip, audio: audio, external: control)
                    }
                    if control {
                        detected = result.interrupted && result.afterCue
                        Self.log("external detected=\(detected)")
                        continue
                    }
                    if result.interrupted { falsePositives += 1 }
                    do {
                        if try await checkEcho(result.capture) { echoTrials += 1 }
                    } catch {
                        try Task.checkCancellation()
                        inconclusive += 1
                        Self.log("scribe inconclusive=\(Self.reason(error))")
                    }
                }
            } catch {
                await audio.deactivateSession()
                throw error
            }
            await audio.deactivateSession()
        }
        let passed = falsePositives == 0 && echoTrials == 0 && inconclusive == 0 && (!external || detected)
        Self.log("done trials=4 falsePositives=\(falsePositives) echoTrials=\(echoTrials) inconclusive=\(inconclusive) passed=\(passed)")
        return passed
    }

    private struct Measurement: Sendable {
        var loudSamples = 0
        var cueScheduled = false
        var cueTime: ContinuousClock.Instant?
        var routeLost = false
        var interrupted = false
        var afterCue = false
        var capture = Data()
    }

    private static func speakerphone() -> Bool {
        let session = AVAudioSession.sharedInstance()
        let route = session.currentRoute
        return session.mode == .voiceChat && session.outputVolume > 0
            && route.inputs.map(\.portType) == [.builtInMic]
            && route.outputs.map(\.portType) == [.builtInSpeaker]
    }

    private func play(_ clip: Clip, audio: LiveAudioSession, external: Bool) async throws -> Measurement {
        let measurement = OSAllocatedUnfairLock(initialState: Measurement())
        await audio.startBargeInMonitoring(enabled: true) { _ in
            measurement.withLock {
                $0.interrupted = true
                if let cue = $0.cueTime {
                    // A confirmation already in flight when the host gets the cue isn't a positive control.
                    $0.afterCue = ContinuousClock.now - cue >= .milliseconds(150)
                }
            }
        }
        let session = AVAudioSession.sharedInstance()
        let route = session.currentRoute
        Self.log("route inputs=\(route.inputs.map { $0.portType.rawValue }) outputs=\(route.outputs.map { $0.portType.rawValue }) mode=\(session.mode.rawValue) volume=\(session.outputVolume)")
        guard Self.speakerphone() else { throw Failure.route }
        guard let mixer = audio.debugEchoMixer() else { throw Failure.monitor }
        audio.setCallbacks(onRemotePlayPause: nil, onRouteDisconnected: nil) { _ in
            if !Self.speakerphone() { measurement.withLock { $0.routeLost = true } }
        }
        defer { audio.setCallbacks(onRemotePlayPause: nil, onRouteDisconnected: nil, onRouteChanged: nil) }
        // Measure the mix after ducking and TimePitch. A drained player alone can be silent.
        mixer.installTap(onBus: 0, bufferSize: 1024, format: nil) { buffer, _ in
            guard let channel = buffer.floatChannelData?[0] else { return }
            var loud = 0
            for i in 0..<Int(buffer.frameLength) where abs(channel[i * buffer.stride]) > 0.005 {
                loud += 1
            }
            let threshold = Int(buffer.format.sampleRate * 0.20)
            let cue = measurement.withLock { [loud] value in
                value.loudSamples += loud
                guard external, !value.cueScheduled, value.loudSamples > threshold else {
                    return false
                }
                value.cueScheduled = true
                return true
            }
            if cue {
                DispatchQueue.main.async {
                    measurement.withLock { $0.cueTime = .now }
                    Self.log("SAY_NOW")
                }
            }
        }
        defer { mixer.removeTap(onBus: 0) }
        try await audio.playPCM24kStream(clip.replay())
        try Task.checkCancellation()
        let ended = ContinuousClock.now
        let rendered = audio.renderedSpeechSeconds() ?? 0
        let monitoring = audio.debugEchoMonitorActive()
        // Discard any false interruption's handoff buffer. Only new post-playback audio goes to Scribe.
        await audio.stopBargeInMonitoring()
        if !external {
            try await audio.startCapture { chunk in
                measurement.withLock { $0.capture.append(chunk) }
            }
            let gap = ContinuousClock.now - ended
            try await Task.sleep(for: .milliseconds(1250))
            await audio.stopCapture()
            Self.log("capture gap=\(gap) bytes=\(measurement.withLock { $0.capture.count })")
            guard gap < .milliseconds(150) else { throw Failure.capture }
        }
        let result = measurement.withLock { $0 }
        Self.log("play rendered=\(rendered) loudSamples=\(result.loudSamples) interrupted=\(result.interrupted)")
        guard !result.routeLost, Self.speakerphone() else { throw Failure.route }
        guard monitoring || result.interrupted else { throw Failure.monitor }
        guard result.loudSamples > 2400 || CommandLine.arguments.contains("--capture-background"), rendered >= Double(clip.bytes) / 48_000 * 0.9 else { throw Failure.render }
        guard external || result.capture.count >= 32_000 else { throw Failure.capture }
        return result
    }

    private func checkEcho(_ capture: Data) async throws -> Bool {
        let scribe = DefaultScribeSessionFactory(apiKey: key).makeSession()
        do {
            let echo = try await Self.bounded(seconds: 7) {
                let events = await scribe.makeEventStream()
                try await scribe.start()
                var matches = 0
                for await event in events {
                    switch event {
                    case .connected:
                        await withTaskCancellationHandler {
                            await scribe.sendAudio(capture)
                            await scribe.commit()
                        } onCancel: {
                            Task { await scribe.stop() }
                        }
                    case .partial(let text), .committed(let text):
                        let words = Set(text.lowercased().split { !$0.isLetter })
                        let hits = words.intersection(["andrey", "andre", "phrase", "fighting", "crosstalk", "hesitation", "calendar", "meeting", "starts", "remember", "purple", "umbrella"])
                        matches = max(matches, hits.count)
                        if case .committed = event {
                            Self.log("scribe finalWords=\(words.count) maxMatches=\(matches)")
                            return matches > 0
                        }
                    case .disconnected: throw Failure.scribe
                    case .turnProbability: break
                    }
                }
                throw Failure.scribe
            }
            await scribe.stop()
            return echo
        } catch {
            await scribe.stop()
            throw error
        }
    }
}
#endif

extension AppState {

    private func restoreSpeed(for id: String?) {
        currentSpeed = AgentSpeed.read(for: id)
        liveAudioSession.setSpeakingSpeed(tenths: currentSpeed)
    }

    func setVoiceSpeed(_ value: Int) {
        VoiceDiagnostics.record("speed", String(value))
        let speed = min(20, max(5, value))
        guard let id = selectedBot?.id else { return }
        AgentSpeed.save(speed, for: id)
        currentSpeed = speed
        liveAudioSession.setSpeakingSpeed(tenths: speed)
        refreshWalk()
    }

    func bindWalkActions() {
        WalkActions.start = { [weak self] in
            guard let self else { throw WalkError.unavailable }
            try await self.startWalk()
        }
        WalkActions.stop = { [weak self] in
            guard let self, self.walk != nil else { return }
            await self.stopVoiceSession()
            self.endWalk()
        }
        WalkActions.changeSpeed = { [weak self] delta in
            guard let self, self.walk != nil else { return }
            self.setVoiceSpeed(self.currentSpeed + delta)
        }
        for stale in Activity<WalkAttributes>.activities {
            Task { [id = stale.id] in await Self.publishWalk(id: id, state: nil) }
        }
    }

    private func startWalk() async throws {
        guard !startingWalk else { return }
        guard !needsOnboarding, let voiceEngine, setupBundle?.bots.contains(where: { $0.id == "chief" }) == true,
              AVAudioApplication.shared.recordPermission == .granted else { throw WalkError.unavailable }
        startingWalk = true
        defer { startingWalk = false }
        if walk == nil {
            let state = WalkAttributes.ContentState(status: "Connecting", speed: currentSpeed)
            let activity = try Activity.request(attributes: WalkAttributes(),
                content: ActivityContent(state: state, staleDate: nil), pushType: nil)
            walk = activity
            lastWalkState = state
            walkObserver = Task { [weak self] in
                for await status in activity.activityStateUpdates {
                    guard !Task.isCancelled, self?.walk?.id == activity.id else { return }
                    if status == .dismissed || status == .ended {
                        self?.endWalk()
                        await self?.stopVoiceSession()
                        return
                    }
                }
            }
        }
        startEventListenerIfNeeded()
        guard await voiceEngine.startListeningForBot(id: "chief"), walk != nil else {
            endWalk()
            throw WalkError.unavailable
        }
        startingWalk = false
        refreshWalk(await voiceEngine.currentState())
    }

    private func refreshWalk(_ snapshot: VoiceUIState? = nil) {
        guard let walk, !startingWalk else { return }
        let current = snapshot ?? voiceState
        guard current.activeBot?.id == "chief" else { endWalk(); return }
        let status: String
        switch current.phase {
        case .paused, .idle, .offline: endWalk(); return
        case .speaking: status = "Speaking"
        case .working, .queued, .waitingForApproval: status = "Working"
        default: status = "Listening"
        }
        let state = WalkAttributes.ContentState(status: status, speed: currentSpeed)
        guard lastWalkState != state else { return }
        lastWalkState = state
        Task { [id = walk.id] in await Self.publishWalk(id: id, state: state) }
    }

    private func endWalk() {
        guard let walk else { return }
        self.walk = nil
        walkObserver?.cancel()
        walkObserver = nil
        lastWalkState = nil
        Task { [id = walk.id] in await Self.publishWalk(id: id, state: nil) }
    }

    nonisolated private static func publishWalk(id: String, state: WalkAttributes.ContentState?) async {
        guard let activity = Activity<WalkAttributes>.activities.first(where: { $0.id == id }) else { return }
        if let state {
            await activity.update(ActivityContent(state: state, staleDate: nil))
        } else {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
    }
}
