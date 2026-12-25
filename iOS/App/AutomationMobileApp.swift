import AppIntents
import AutomationMobileCore
import Combine
import SwiftUI

@main
struct AutomationMobileApp: App {
    @UIApplicationDelegateAdaptor(AutomationMobileAppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase
    @State private var appState: AppState
    #if DEBUG
    private static let echoTest = CommandLine.arguments.contains("--echo-test")
    @State private var echoStatus = "Ready"
    #endif

    init() {
        #if DEBUG
        if Self.echoTest {
            // Keep the live bot transport, intents, push handlers and normal views unbound.
            _appState = State(initialValue: AppState(debugFixturePlaceholder: true))
            return
        }
        if let fixture = DebugUIStateHarness.makeAppStateIfRequested() {
            _appState = State(initialValue: fixture)
            return
        }
        #endif
        let state = AppState()
        state.bindWalkActions()
        _appState = State(initialValue: state)
    }

    var body: some Scene {
        WindowGroup {
            #if DEBUG
            if Self.echoTest {
                Text("Speakerphone test · \(echoStatus)")
                    .task {
                        guard echoStatus == "Ready" else { return }
                        echoStatus = "Running"
                        echoStatus = await appState.runEchoTest()
                    }
            } else {
                appContent
            }
            #else
            appContent
            #endif
        }
    }

    private var deviceClient: MobileBotTransport? {
        guard !appState.needsOnboarding, scenePhase != .background ||
            appState.voiceState.isCapturing || appState.voiceState.phase.isSessionActive else { return nil }
        return appState.botClient
    }

    private var appContent: some View {
        Group {
            if appState.needsOnboarding {
                OnboardingView(appState: appState)
            } else {
                MainShellView(appState: appState)
            }
        }
        .preferredColorScheme(.dark)
        .task(id: deviceClient.map(ObjectIdentifier.init)) { [client = deviceClient] in
            await client?.serveDeviceRequests()
        }
        .onAppear {
            bindCoordinators()
            #if DEBUG
            DebugUIStateHarness.renderWidgetsIfRequested()
            #if targetEnvironment(simulator)
            if appState.isDebugFixtureMode {
                Task { await DebugUIStateHarness.checkWalkActivity() }
            }
            #endif
            #endif
        }
        .onOpenURL { url in
            #if DEBUG
            guard !appState.isDebugFixtureMode else { return }
            #endif
            bindCoordinators()
            appState.handleIncomingURL(url)
        }
        .task {
            bindCoordinators()
            #if DEBUG
            guard !appState.isDebugFixtureMode else { return }
            #endif
            // Cold-launch auto-connect when already onboarded.
            guard !appState.needsOnboarding else { return }
            async let connection: Void = appState.connectToServer()
            await appState.pushRegistrationManager.registerForRemoteNotificationsIfAuthorized()
            await connection
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            updateAlertOpen(phase)
            // Control Center and permission prompts can briefly make the scene inactive.
            if phase != .inactive { appState.setVoiceForeground(phase == .active) }
        }
        .task(id: scenePhase) {
            #if DEBUG
            guard !appState.isDebugFixtureMode else { return }
            #endif
            guard scenePhase == .active, !appState.needsOnboarding,
                  !appState.isVoiceSessionActive, appState.activeUrgentAlert == nil else { return }
            await WakeAlarmPermission.offerAtLaunch()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            updateAlertOpen(scenePhase)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
            updateAlertOpen(.inactive)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
            updateAlertOpen(.background)
        }
        .onChange(of: scenePhase) { _, newPhase in
            #if DEBUG
            guard !appState.isDebugFixtureMode else { return }
            #endif
            switch newPhase {
            case .active:
                guard !appState.needsOnboarding else { return }
                Task { await appState.handleForegroundActivation() }
            case .background:
                appState.healthSyncManager.scheduleBackgroundRefresh()
                // The HTTP transport has no idle socket. A scene change must never
                // cancel a run or stop capture while its UI snapshot is catching up.
            default:
                break
            }
        }
    }

    private func updateAlertOpen(_ phase: ScenePhase) {
        #if DEBUG
        guard !appState.isDebugFixtureMode else { return }
        #endif
        // UIKit and SwiftUI can report activation in either order.
        if phase != .active {
            appState.alertOpen.leave(background: phase == .background)
        } else if UIApplication.shared.applicationState == .active {
            appState.alertOpen.activate(at: Date())
            if appState.needsOnboarding { appState.alertOpen.leave(background: false) }
        }
    }

    private func bindCoordinators() {
        #if DEBUG
        guard !appState.isDebugFixtureMode else { return }
        #endif
        appDelegate.bind(appState: appState)
        // Always bind immediately (even during onboarding) so blocked Action Button presses
        // are drained and discarded by `pressActionButton()` instead of firing later.
        ActionButtonIntentCoordinator.chief.bind { [appState] in
            appState.startListeningForBot(id: "chief")
        }
        ActionButtonIntentCoordinator.shared.bind { [appState] in
            appState.pressActionButton()
        }
    }
}

struct TalkToChiefIntent: AppIntent {
    static let title: LocalizedStringResource = "Talk to Chief of Staff"
    static let description = IntentDescription("Open Chief of Staff and start listening without sending a draft.")
    static let openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult {
        ActionButtonIntentCoordinator.chief.trigger()
        return .result()
    }
}

struct MobileShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: WalkWithChiefIntent(),
                    phrases: ["Walk with Chief in \(.applicationName)"],
                    shortTitle: "Walk with Chief", systemImageName: "figure.walk")
        AppShortcut(intent: TalkToChiefIntent(),
                    phrases: ["Talk to Chief of Staff in \(.applicationName)"],
                    shortTitle: "Talk to Chief of Staff",
                    systemImageName: "waveform.circle.fill")
    }
}
