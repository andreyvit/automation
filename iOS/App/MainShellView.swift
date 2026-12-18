import AutomationMobileCore
import SwiftUI

struct MainShellView: View {
    @Bindable var appState: AppState
    @State private var showSettings = false
    @State private var showOverflowBots = false

    private var activeAccent: Color {
        if let hex = appState.selectedBot?.accentHex {
            return Color(hex: hex)
        }
        return .blue
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            VStack(spacing: 0) {
                topBotStrip
                    .padding(.horizontal, 16)
                    .padding(.top, 12)

                connectionBar
                    .padding(.horizontal, 20)
                    .padding(.top, 14)

                Spacer()

                VStack(spacing: 10) {
                    if let bot = appState.selectedBot {
                        Text(bot.name)
                            .font(.title2.weight(.semibold))
                            .foregroundStyle(.white)
                        Text("Turn policy: \(bot.turnPolicy.rawValue) · max ~\(appState.maxWords) words")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("No bot selected")
                            .font(.title3)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 24)

                Spacer()

                placeholderOrbZone
            }
        }
        .preferredColorScheme(.dark)
        .sheet(isPresented: $showSettings) {
            SettingsView(appState: appState)
        }
        .confirmationDialog("More Bots", isPresented: $showOverflowBots, titleVisibility: .visible) {
            ForEach(appState.overflowBots) { bot in
                Button(bot.name) {
                    appState.selectBot(bot)
                }
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    // MARK: - Top Bot Strip

    private var topBotStrip: some View {
        HStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(appState.pinnedBots) { bot in
                        let selected = appState.selectedBot?.id == bot.id
                        Button {
                            appState.selectBot(bot)
                        } label: {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(Color(hex: bot.accentHex))
                                    .frame(width: 8, height: 8)
                                Text(bot.name)
                                    .font(.subheadline.weight(selected ? .semibold : .regular))
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(
                                selected ? Color.white.opacity(0.16) : Color.white.opacity(0.06),
                                in: Capsule()
                            )
                            .foregroundStyle(selected ? .white : .white.opacity(0.72))
                        }
                    }

                    if !appState.overflowBots.isEmpty {
                        Button {
                            showOverflowBots = true
                        } label: {
                            Image(systemName: "ellipsis")
                                .font(.subheadline.weight(.semibold))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 10)
                                .background(Color.white.opacity(0.06), in: Capsule())
                                .foregroundStyle(.white.opacity(0.8))
                        }
                        .accessibilityLabel("More bots")
                    }
                }
            }

            Button {
                showSettings = true
            } label: {
                Image(systemName: "gearshape.fill")
                    .font(.body)
                    .padding(10)
                    .background(Color.white.opacity(0.06), in: Circle())
                    .foregroundStyle(.white.opacity(0.8))
            }
            .accessibilityLabel("Settings")
        }
    }

    // MARK: - Connection Status Bar

    private var connectionBar: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(appState.connectionStatus.indicatorColor)
                .frame(width: 8, height: 8)

            Text(appState.connectionStatus.labelText)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)

            Spacer()

            if appState.connectionStatus.needsRepair {
                Button("Re-pair") {
                    showSettings = true
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white)
            } else if case .disconnected = appState.connectionStatus {
                Button("Connect") {
                    Task { await appState.connectIfPaired() }
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white)
            } else if case .error = appState.connectionStatus {
                Button("Retry") {
                    Task { await appState.connectIfPaired() }
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.white.opacity(0.05), in: Capsule())
    }

    // MARK: - Bottom Orb Shell Placeholder

    private var placeholderOrbZone: some View {
        VStack(spacing: 16) {
            ZStack {
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [activeAccent.opacity(0.85), activeAccent.opacity(0.22), .clear],
                            center: .center,
                            startRadius: 12,
                            endRadius: 96
                        )
                    )
                    .frame(width: 176, height: 176)

                Circle()
                    .strokeBorder(activeAccent.opacity(0.65), lineWidth: 1.5)
                    .frame(width: 112, height: 112)

                Image(systemName: "waveform")
                    .font(.system(size: 30, weight: .medium))
                    .foregroundStyle(.white.opacity(0.9))
            }

            Text("Tap to talk · Voice loop ready in next step")
                .font(.footnote.weight(.medium))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 290)
        .padding(.bottom, 20)
    }
}
