import AutomationMobileCore
import Foundation
import Observation
import SwiftUI
import UIKit

enum T3ConnectionStatus: Equatable {
    case disconnected
    case connecting
    case connected(label: String)
    case authExpired
    case error(String)

    var labelText: String {
        switch self {
        case .disconnected:
            return "Disconnected"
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
    private enum DefaultsKey {
        static let onboardingCompleted = "mobile.onboardingCompleted"
        static let selectedBotId = "mobile.selectedBotId"
        static let maxWords = "mobile.maxWords"
        static let keepScreenOnWhileCharging = "mobile.keepScreenOnWhileCharging"
    }

    let keychain: KeychainStore
    let auth: T3DPoPAuth
    let t3Client: T3PairedClient

    var setupBundle: SetupBundle?
    var credentials: T3SessionCredentials?
    var selectedBotId: String?
    var connectionStatus: T3ConnectionStatus = .disconnected
    var onboardingCompleted: Bool

    var maxWords: Int {
        didSet {
            UserDefaults.standard.set(maxWords, forKey: DefaultsKey.maxWords)
        }
    }

    var keepScreenOnWhileCharging: Bool {
        didSet {
            UserDefaults.standard.set(keepScreenOnWhileCharging, forKey: DefaultsKey.keepScreenOnWhileCharging)
            configureBatteryObserver()
            updateIdleTimer()
        }
    }

    private var eventListenerTask: Task<Void, Never>?
    private var batteryObserver: NSObjectProtocol?

    init(keychain: KeychainStore = KeychainStore()) {
        self.keychain = keychain
        let authActor = T3DPoPAuth(store: keychain)
        self.auth = authActor
        self.t3Client = T3PairedClient(auth: authActor)

        let storedBundle = try? keychain.loadSetupBundle()
        let storedCredentials = try? keychain.loadCredentials()
        self.setupBundle = storedBundle
        self.credentials = storedCredentials

        let defaults = UserDefaults.standard
        let savedCompleted = defaults.bool(forKey: DefaultsKey.onboardingCompleted)
        self.onboardingCompleted = savedCompleted && storedBundle != nil && storedCredentials != nil

        let savedMaxWords = defaults.integer(forKey: DefaultsKey.maxWords)
        self.maxWords = savedMaxWords > 0 ? savedMaxWords : (storedBundle?.maxWords ?? SetupBundle.defaultMaxWords)
        self.keepScreenOnWhileCharging = defaults.bool(forKey: DefaultsKey.keepScreenOnWhileCharging)

        let savedBotId = defaults.string(forKey: DefaultsKey.selectedBotId)
        if let savedBotId, storedBundle?.bots.contains(where: { $0.id == savedBotId }) == true {
            self.selectedBotId = savedBotId
        } else {
            self.selectedBotId = storedBundle?.pinnedBots.first?.id ?? storedBundle?.bots.first?.id
        }

        configureBatteryObserver()
        updateIdleTimer()
    }

    var needsOnboarding: Bool {
        !onboardingCompleted || setupBundle == nil || credentials == nil
    }

    var selectedBot: BotProfile? {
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

    @discardableResult
    func importSetupBundle(jsonText: String) throws -> SetupBundle {
        let bundle = try SetupBundle.decodeJSON(jsonText)
        try keychain.saveSetupBundle(bundle)
        setupBundle = bundle
        maxWords = bundle.maxWords
        if selectedBot == nil {
            selectBot(bundle.pinnedBots.first ?? bundle.bots[0])
        }
        return bundle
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
        connectionStatus = .connecting
        do {
            let paired = try await t3Client.pair(input: input, clientLabel: UIDevice.current.name)
            credentials = paired
            connectionStatus = .connected(label: paired.environmentLabel)
            return paired
        } catch {
            connectionStatus = .error(error.localizedDescription)
            throw error
        }
    }

    func selectBot(_ bot: BotProfile) {
        selectedBotId = bot.id
        UserDefaults.standard.set(bot.id, forKey: DefaultsKey.selectedBotId)
        if case .connected = connectionStatus {
            Task {
                _ = try? await t3Client.subscribeThread(threadId: bot.threadId)
            }
        }
    }

    func completeOnboarding() {
        onboardingCompleted = true
        UserDefaults.standard.set(true, forKey: DefaultsKey.onboardingCompleted)
    }

    func connectIfPaired() async {
        guard let credentials else {
            connectionStatus = .disconnected
            return
        }
        connectionStatus = .connecting
        startEventListenerIfNeeded()
        do {
            try await t3Client.connect()
            if let bot = selectedBot {
                _ = try await t3Client.subscribeThread(threadId: bot.threadId)
            }
            connectionStatus = .connected(label: credentials.environmentLabel)
        } catch T3WebSocketError.authExpired {
            connectionStatus = .authExpired
        } catch {
            connectionStatus = .error(error.localizedDescription)
        }
    }

    func disconnect() async {
        eventListenerTask?.cancel()
        eventListenerTask = nil
        await t3Client.disconnect()
        if case .connected = connectionStatus {
            connectionStatus = .disconnected
        }
    }

    func clearPairing() async {
        await disconnect()
        try? await auth.clearSession()
        credentials = nil
        connectionStatus = .disconnected
    }

    func resetOnboarding() async {
        await disconnect()
        onboardingCompleted = false
        UserDefaults.standard.set(false, forKey: DefaultsKey.onboardingCompleted)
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
                case .reconnected:
                    if let label = self.credentials?.environmentLabel {
                        self.connectionStatus = .connected(label: label)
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
        guard keepScreenOnWhileCharging else {
            UIApplication.shared.isIdleTimerDisabled = false
            return
        }
        let state = UIDevice.current.batteryState
        UIApplication.shared.isIdleTimerDisabled = (state == .charging || state == .full)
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
