import AutomationMobileCore
import SwiftUI
import WidgetKit

/// Pure view for the Medium (4×2) 3-bot Home Screen widget.
/// Compiled into both `AutomationMobileWidgets` and `AutomationMobile` (for DEBUG `ImageRenderer` snapshots).
///
/// Designed for iOS 26 dark Home Screens and Liquid Glass tinted mode:
/// - Pure black canvas, 3 clean vertical bot tiles (monogram + SF Symbol + bot name).
/// - Zero health clutter, zero unread badges.
/// - Each tile deep-links straight into `automationmobile://bot/<id>?action=talk`.
/// - In `.accented` (Liquid Glass tinted) mode, avoids opaque black cutouts behind glyphs
///   and applies `.widgetAccentable()` selectively to accent strokes and badges while keeping
///   monograms crisp.
struct PinnedBotsWidgetView: View {
    let snapshot: WidgetSnapshot
    var simulatedTintedMode: Bool = false

    @Environment(\.widgetRenderingMode) private var renderingMode

    private var isTinted: Bool {
        simulatedTintedMode || renderingMode != .fullColor
    }

    private var bots: [WidgetBotItem] {
        snapshot.displayBots
    }

    var body: some View {
        HStack(spacing: 10) {
            ForEach(bots) { bot in
                if let url = WidgetDeepLink.talkToBotURL(botId: bot.id) {
                    Link(destination: url) {
                        botTile(bot)
                    }
                } else {
                    botTile(bot)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func botTile(_ bot: WidgetBotItem) -> some View {
        let accent = Color.widgetAccent(hex: bot.accentHex)

        return VStack(spacing: 10) {
            Spacer(minLength: 2)

            ZStack(alignment: .bottomTrailing) {
                Circle()
                    .fill(
                        isTinted
                            ? Color.primary.opacity(0.10)
                            : accent.opacity(0.22)
                    )
                    .frame(width: 50, height: 50)
                    .overlay(
                        Circle()
                            .strokeBorder(
                                isTinted ? Color.white.opacity(0.75) : accent.opacity(0.85),
                                lineWidth: 1.6
                            )
                            .widgetAccentable()
                    )

                Text(bot.monogram)
                    .font(.system(size: 18, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                    .frame(width: 50, height: 50)

                Image(systemName: bot.symbolName)
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(isTinted ? Color.white : accent)
                    .frame(width: 20, height: 20)
                    .background(
                        Circle()
                            .fill(isTinted ? Color.primary.opacity(0.14) : Color.black)
                    )
                    .overlay(
                        Circle()
                            .strokeBorder(
                                isTinted ? Color.white.opacity(0.72) : accent.opacity(0.65),
                                lineWidth: 1
                            )
                    )
                    .offset(x: 3, y: 3)
                    .widgetAccentable()
            }

            VStack(spacing: 3) {
                Text(bot.name)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.82)

                HStack(spacing: 3) {
                    Image(systemName: "mic.fill")
                        .font(.system(size: 8.5, weight: .semibold))
                    Text("Talk")
                        .font(.system(size: 10, weight: .medium))
                }
                .foregroundStyle(Color.white.opacity(isTinted ? 0.68 : 0.48))
            }

            Spacer(minLength: 2)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, 6)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color.white.opacity(isTinted ? 0.08 : 0.065))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(
                    isTinted ? Color.white.opacity(0.28) : accent.opacity(0.32),
                    lineWidth: 0.9
                )
                .widgetAccentable()
        )
    }
}

/// Honest standalone preview tile representing the `TalkControlWidget` `ControlWidgetButton`
/// (`Label("Talk", systemImage: "waveform.circle.fill")`) without mock metadata text.
struct TalkControlWidgetPreviewTile: View {
    var body: some View {
        VStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [
                                Color.widgetAccent(hex: "#3B82F6").opacity(0.45),
                                Color.white.opacity(0.10),
                            ],
                            center: .center,
                            startRadius: 4,
                            endRadius: 34
                        )
                    )
                    .frame(width: 68, height: 68)
                    .overlay(
                        Circle()
                            .strokeBorder(Color.white.opacity(0.28), lineWidth: 1.2)
                    )

                Image(systemName: "waveform.circle.fill")
                    .font(.system(size: 34, weight: .medium))
                    .foregroundStyle(.white)
            }

            Text("Talk")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white)
        }
        .padding(18)
        .frame(width: 164, height: 164)
        .background(
            RoundedRectangle(cornerRadius: 34, style: .continuous)
                .fill(Color(white: 0.11))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 34, style: .continuous)
                .strokeBorder(Color.white.opacity(0.18), lineWidth: 1)
        )
    }
}

extension Color {
    static func widgetAccent(hex: String) -> Color {
        let cleaned = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var int: UInt64 = 0
        Scanner(string: cleaned).scanHexInt64(&int)
        let r, g, b: Double
        if cleaned.count == 6 {
            r = Double((int >> 16) & 0xFF) / 255.0
            g = Double((int >> 8) & 0xFF) / 255.0
            b = Double(int & 0xFF) / 255.0
        } else {
            r = 0.23
            g = 0.51
            b = 0.96
        }
        return Color(red: r, green: g, blue: b)
    }
}
