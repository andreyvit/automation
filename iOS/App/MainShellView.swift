import SwiftUI

struct MainShellView: View {
    @Bindable var appState: AppState

    var body: some View {
        VoiceScreenView(appState: appState)
    }
}
