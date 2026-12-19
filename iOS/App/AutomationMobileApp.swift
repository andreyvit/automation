import SwiftUI

@main
struct AutomationMobileApp: App {
    @UIApplicationDelegateAdaptor(AutomationMobileAppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase
    @State private var appState: AppState

    init() {
        #if DEBUG
        if let fixture = DebugUIStateHarness.makeAppStateIfRequested() {
            _appState = State(initialValue: fixture)
            return
        }
        #endif
        _appState = State(initialValue: AppState())
    }

    var body: some Scene {
        WindowGroup {
            Group {
                if appState.needsOnboarding {
                    OnboardingView(appState: appState)
                } else {
                    MainShellView(appState: appState)
                }
            }
            .preferredColorScheme(.dark)
            .onAppear {
                bindCoordinators()
                #if DEBUG
                DebugUIStateHarness.renderWidgetsIfRequested()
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
                // Cold-launch auto-connect when already onboarded and paired.
                guard !appState.needsOnboarding else { return }
                await appState.pushRegistrationManager.registerForRemoteNotificationsIfAuthorized()
                await appState.connectIfPaired()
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
                    // Keep active voice turns alive via UIBackgroundModes=audio;
                    // release socket/audio immediately when idle.
                    guard !appState.isVoiceSessionActive else { return }
                    Task { await appState.disconnect() }
                default:
                    break
                }
            }
        }
    }

    private func bindCoordinators() {
        #if DEBUG
        guard !appState.isDebugFixtureMode else { return }
        #endif
        appDelegate.bind(appState: appState)
        // Always bind immediately (even during onboarding) so blocked Action Button presses
        // are drained and discarded by `pressActionButton()` instead of firing later.
        ActionButtonIntentCoordinator.shared.bind { [appState] in
            appState.pressActionButton()
        }
    }
}
