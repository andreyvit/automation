import AutomationMobileCore
import SwiftUI

/// High-contrast dark urgent alert card pinned near the top of the true-black voice screen.
///
/// Features only a single prominent **Read aloud** button plus a compact dismiss button —
/// the giant bottom orb already serves as the Reply control.
struct UrgentAlertCard: View {
    let alert: UrgentAlert
    let botName: String
    let accentColor: Color
    var isReadingAloud: Bool = false
    var validationError: String? = nil
    let onReadAloud: () -> Void
    let onDismiss: () -> Void

    private var trimmedTitle: String {
        alert.title.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var trimmedBody: String {
        alert.body.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var showsDistinctTitle: Bool {
        !trimmedTitle.isEmpty && trimmedTitle.caseInsensitiveCompare(botName) != .orderedSame
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            headerRow

            VStack(alignment: .leading, spacing: 6) {
                if showsDistinctTitle {
                    Text(trimmedTitle)
                        .font(.headline.weight(.bold))
                        .foregroundStyle(.white)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if !trimmedBody.isEmpty {
                    Text(trimmedBody)
                        .font(.body)
                        .foregroundStyle(Color.white.opacity(0.92))
                        .fixedSize(horizontal: false, vertical: true)
                } else if !showsDistinctTitle {
                    Text("Urgent alert from \(botName)")
                        .font(.body)
                        .foregroundStyle(Color.white.opacity(0.92))
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let validationError, !validationError.isEmpty {
                    Text(validationError)
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(Color.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Button(action: onReadAloud) {
                HStack(spacing: 8) {
                    Image(systemName: isReadingAloud ? "waveform" : "speaker.wave.2.fill")
                        .font(.body.weight(.semibold))
                    Text(isReadingAloud ? "Reading aloud…" : "Read aloud")
                        .font(.headline)
                }
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity, minHeight: 46)
                .padding(.horizontal, 16)
                .background(accentColor, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .buttonStyle(TactileButtonStyle(shape: RoundedRectangle(cornerRadius: 12)))
            .accessibilityLabel(isReadingAloud ? "Reading urgent alert aloud" : "Read urgent alert aloud")
            .accessibilityHint("Reads this alert aloud in \(botName)'s voice")
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color(white: 0.11))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(accentColor.opacity(0.65), lineWidth: 1.5)
        )
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Urgent alert from \(botName)")
    }

    private static let urgentCoral = Color(red: 1.0, green: 0.271, blue: 0.227) // #FF453A

    private var headerRow: some View {
        HStack(alignment: .center, spacing: 8) {
            Circle()
                .fill(accentColor)
                .frame(width: 10, height: 10)
                .accessibilityHidden(true)

            Text(botName)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .lineLimit(1)

            Text("Urgent")
                .font(.caption.weight(.bold))
                .foregroundStyle(.white)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Self.urgentCoral.opacity(0.28), in: Capsule())
                .overlay(
                    Capsule()
                        .strokeBorder(Self.urgentCoral.opacity(0.85), lineWidth: 1)
                )
                .accessibilityLabel("Time sensitive urgent badge")

            Spacer(minLength: 8)

            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.footnote.weight(.bold))
                    .foregroundStyle(Color.white.opacity(0.78))
                    .frame(width: 32, height: 32)
                    .background(Color.white.opacity(0.12), in: Circle())
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Circle())
            }
            .buttonStyle(TactileButtonStyle(shape: Circle().inset(by: 6)))
            .accessibilityLabel("Dismiss urgent alert")
            .accessibilityHint("Hides this urgent alert card")
        }
    }
}

#Preview {
    ZStack {
        Color.black.ignoresSafeArea()
        UrgentAlertCard(
            alert: UrgentAlert(
                id: "alt_preview_01",
                botId: "planner",
                title: "Schedule Conflict",
                body: "Your 2:00 PM check-in overlaps with airport transit. Tap Read aloud or press the orb to reschedule."
            ),
            botName: "Planner",
            accentColor: Color(hex: "#3B82F6"),
            isReadingAloud: false,
            onReadAloud: {},
            onDismiss: {}
        )
        .padding()
    }
    .preferredColorScheme(.dark)
}
