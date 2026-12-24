import AppIntents
import SwiftUI
import WidgetKit

/// Single ControlWidget covering the iPhone Action Button, Control Center, and Lock Screen control.
struct TalkControlWidget: ControlWidget {
    static let kind = "com.andreyvit.AutomationMobile.Control.Talk"

    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: Self.kind) {
            ControlWidgetButton(action: TalkToBotIntent()) {
                Label("Talk", systemImage: "waveform.circle.fill")
            }
        }
        .displayName("Talk to Bot")
        .description("Launch directly into listening with your default bot or control an active voice session.")
    }
}
