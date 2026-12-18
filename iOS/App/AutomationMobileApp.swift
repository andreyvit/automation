import SwiftUI

@main
struct AutomationMobileApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @State private var appState = AppState()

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
            .onChange(of: scenePhase) { _, newPhase in
                switch newPhase {
                case .active:
                    guard !appState.needsOnboarding else { return }
                    Task { await appState.connectIfPaired() }
                case .background:
                    Task { await appState.disconnect() }
                default:
                    break
                }
            }
        }
    }
}
