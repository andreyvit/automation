import AppIntents
import SwiftUI
import WidgetKit

/// Single ControlWidget covering the iPhone Action Button, Control Center, and Lock Screen control.
struct TalkControlWidget: ControlWidget {
    static let kind = "com.tarantsov.automation.mobile.Control.Talk"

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

import ActivityKit

struct WalkControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "com.tarantsov.automation.mobile.Control.Walk") {
            ControlWidgetButton(action: WalkWithChiefIntent()) {
                Label("Walk with Chief", systemImage: "figure.walk")
            }
        }
        .displayName("Walk with Chief")
        .description("Start talking to Chief of Staff while your iPhone stays locked.")
    }
}

struct WalkActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: WalkAttributes.self) { context in
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Chief of Staff").font(.headline)
                    Text(context.state.status).font(.subheadline).foregroundStyle(.secondary)
                }
                .minimumScaleFactor(0.75)
                Spacer(minLength: 0)
                speedControl(context.state.speed)
                Button(intent: EndWalkIntent()) {
                    Image(systemName: "stop.fill").frame(width: 44, height: 44)
                        .background(.red, in: Circle()).foregroundStyle(.white)
                }.accessibilityLabel("End voice session")
            }
            .buttonStyle(.plain)
            .padding(16)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) { Text("Chief of Staff") }
                DynamicIslandExpandedRegion(.trailing) { Text(context.state.status) }
                DynamicIslandExpandedRegion(.bottom) {
                    HStack {
                        speedControl(context.state.speed)
                        Spacer()
                        Button("End", intent: EndWalkIntent()).tint(.red)
                    }
                }
            } compactLeading: {
                Image(systemName: "waveform").foregroundStyle(.blue)
            } compactTrailing: {
                Text("\(Double(context.state.speed) / 10, specifier: "%.1f")×")
            } minimal: { Image(systemName: "waveform") }
        }
    }

    private func speedControl(_ speed: Int) -> some View {
        HStack(spacing: 0) {
            ForEach([false, true], id: \.self) { faster in
                if faster { Text("\(Double(speed) / 10, specifier: "%.1f")×").monospacedDigit() }
                Button(intent: WalkSpeedIntent(faster: faster)) {
                    Image(systemName: faster ? "plus" : "minus").font(.title3.bold())
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .disabled(faster ? speed >= 20 : speed <= 5)
                .accessibilityLabel(faster ? "Speak faster" : "Speak slower")
            }
        }.buttonStyle(.plain).background(.quaternary, in: Capsule())
    }
}
