import AutomationMobileCore
import SwiftUI

/// High-contrast dark urgent alert card pinned near the top of the true-black voice screen.
struct UrgentAlertCard: View {
    let alert: UrgentAlert
    let botName: String
    let accentColor: Color
    var validationError: String? = nil
    var response: PageResponseStatus = .idle
    let onRespond: (PageDecision) -> Void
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

            ViewThatFits(in: .vertical) {
                content
                ScrollView { content }
                    .scrollBounceBehavior(.basedOnSize)
                    .defaultScrollAnchor(response == .idle ? .top : .bottom)
                    .id(responseError != nil)
            }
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

    private var content: some View {
        VStack(alignment: .leading, spacing: 12) {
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

            if alert.decisionPageID != nil {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) { decisions }
                    VStack(spacing: 10) { decisions }
                }
                if let responseError {
                    Text(responseError)
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(Color.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                legacyButton
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var responseError: String? {
        switch response {
        case .idle, .sending: nil
        case let .retry(decision, message): "\(message) Tap “\(decision.buttonTitle)” to retry."
        case let .terminal(message): message
        }
    }

    @ViewBuilder private var decisions: some View {
        decisionButton(.declined)
        decisionButton(.accepted)
    }

    private func decisionButton(_ decision: PageDecision) -> some View {
        let sending = response == .sending(decision)
        let enabled: Bool = switch response {
        case .idle: true
        case let .retry(choice, _): choice == decision
        case .sending, .terminal: false
        }
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        return Button {
            onRespond(decision)
        } label: {
            HStack(spacing: 7) {
                Image(systemName: decision == .accepted ? "checkmark" : "clock")
                    .font(.system(size: 15, weight: .semibold))
                    .frame(width: 18, height: 18)
                    .opacity(sending ? 0 : 1)
                    .overlay {
                        if sending {
                            ProgressView().controlSize(.small).tint(.white)
                        }
                    }
                    .accessibilityHidden(true)
                Text(decision.buttonTitle)
                    .font(.headline)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: 46)
            .background(decision == .accepted ? Color(red: 0.12, green: 0.34, blue: 0.68) : Color(white: 0.25), in: shape)
            .opacity(enabled || sending ? 1 : 0.65)
        }
        .buttonStyle(DecisionButtonStyle())
        .disabled(!enabled)
        .accessibilityValue(sending ? "Sending" : "")
    }

    private var legacyButton: some View {
        Button(action: onDismiss) {
            HStack(spacing: 8) {
                Image(systemName: "checkmark")
                    .font(.body.weight(.semibold))
                Text("Acknowledge")
                    .font(.headline)
            }
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, minHeight: 46)
            .padding(.horizontal, 16)
            .background(accentColor, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(TactileButtonStyle(shape: RoundedRectangle(cornerRadius: 12)))
        .accessibilityLabel("Acknowledge")
        .accessibilityHint("Closes the alert")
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
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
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
            .accessibilityHint(alert.decisionPageID == nil ? "Closes the alert" : "Marks the page as seen and closes it")
        }
    }
}

private struct DecisionButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.8 : 1)
    }
}

private extension PageDecision {
    var buttonTitle: String {
        switch self {
        case .accepted: "I'm on it"
        case .declined: "Not now"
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
                pageId: "0123456789abcdef0123456789abcdef",
                title: "Schedule Conflict",
                body: "Your 2:00 PM check-in overlaps with airport transit. Press the orb to reschedule."
            ),
            botName: "Planner",
            accentColor: Color(hex: "#3B82F6"),
            onRespond: { _ in },
            onDismiss: {}
        )
        .padding()
    }
    .preferredColorScheme(.dark)
}
