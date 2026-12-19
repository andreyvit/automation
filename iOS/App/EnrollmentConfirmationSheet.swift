import AutomationMobileCore
import SwiftUI

enum EnrollmentErrorFormatter {
    static func message(for error: Error) -> String {
        if let apiError = error as? SkirosAPIError {
            switch apiError {
            case .invalidEnrollmentCode(let message):
                return message ?? "Invalid enrollment code. Double-check the 8-character code and try again."
            case .expiredEnrollmentCode(let message):
                return message ?? "That enrollment code expired (120s limit). Mint a new code on your Automation Server."
            case .rateLimited(let retryAfterSeconds, let message):
                if let seconds = retryAfterSeconds, seconds > 0 {
                    let prefix = message.map { "\($0) " } ?? ""
                    return "\(prefix)Too many attempts. Wait \(seconds)s and mint a new code."
                }
                return message ?? "Too many attempts. Wait a moment and mint a new code."
            case .invalidDeviceToken(let message):
                return message ?? "Device token is invalid. Re-enroll with a fresh OTP code."
            case .redirectRejected(let statusCode):
                return "Server returned an HTTP \(statusCode) redirect. Redirects are blocked for security."
            case .originMismatch(let expected, _):
                return "Server config pointed to an unexpected host (expected \(expected)). Rejected."
            default:
                return apiError.localizedDescription
            }
        }
        return error.localizedDescription
    }
}

/// Explicit host-confirmation sheet required before calling `POST /v1/mobile/enroll`
/// for any link- or QR-supplied `automationmobile://enroll?...` input.
struct EnrollmentConfirmationSheet: View {
    @Bindable var appState: AppState
    let input: MobileEnrollInput
    var onEnrolled: ((SetupBundle) -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var revealFullCode = false
    @State private var errorMessage: String?

    private var hasMatchingPendingDownload: Bool {
        appState.pendingEnrolledCredentials?.skirosBaseURL == input.baseURL.absoluteString
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Confirm Server Host")
                        .font(.title2.bold())
                        .foregroundStyle(.white)
                    Text("Confirm that this is your Automation Server before sending the one-time enrollment code.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("SERVER HOST")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Text(input.baseURL.absoluteString)
                            .font(.system(.body, design: .monospaced).weight(.semibold))
                            .foregroundStyle(.white)
                            .textSelection(.enabled)
                    }

                    Divider().overlay(Color.white.opacity(0.12))

                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("ENROLLMENT CODE")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Text(revealFullCode ? input.code : MobileEnrollmentCode.masked(input.code))
                                .font(.system(.body, design: .monospaced).weight(.semibold))
                                .foregroundStyle(.white)
                        }
                        Spacer()
                        Button(revealFullCode ? "Hide" : "Show") {
                            revealFullCode.toggle()
                        }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.bordered)
                        .tint(.white)
                    }
                }
                .padding(16)
                .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.12), lineWidth: 0.75)
                )

                if let errorMessage {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                        Text(errorMessage)
                            .font(.caption)
                            .foregroundStyle(.red)
                        Spacer(minLength: 0)
                    }
                    .padding(12)
                    .background(Color.red.opacity(0.14), in: RoundedRectangle(cornerRadius: 10))
                }

                if hasMatchingPendingDownload {
                    Button {
                        Task { await retryConfigDownload() }
                    } label: {
                        HStack {
                            if appState.isEnrolling {
                                ProgressView().tint(.black)
                            }
                            Text(appState.isEnrolling ? "Downloading Config…" : "Retry Download Config")
                                .fontWeight(.semibold)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.white)
                    .foregroundStyle(.black)
                    .disabled(appState.isEnrolling)
                } else {
                    Button {
                        Task { await confirmAndEnroll() }
                    } label: {
                        HStack {
                            if appState.isEnrolling {
                                ProgressView().tint(.black)
                            }
                            Text(appState.isEnrolling ? "Enrolling…" : "Confirm & Enroll")
                                .fontWeight(.semibold)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.white)
                    .foregroundStyle(.black)
                    .disabled(appState.isEnrolling)
                }

                Button("Cancel", role: .cancel) {
                    appState.cancelPendingEnrollmentInput()
                    dismiss()
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                .buttonStyle(.bordered)
                .tint(.white)
                .disabled(appState.isEnrolling)

                Spacer(minLength: 0)
            }
            .padding(24)
            .background(Color.black.ignoresSafeArea())
            .navigationTitle("Server Enrollment")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        appState.cancelPendingEnrollmentInput()
                        dismiss()
                    }
                    .disabled(appState.isEnrolling)
                }
            }
            .interactiveDismissDisabled(appState.isEnrolling)
        }
        .preferredColorScheme(.dark)
    }

    private func confirmAndEnroll() async {
        errorMessage = nil
        do {
            let bundle = try await appState.enrollWithServer(
                host: input.baseURL.absoluteString,
                code: input.code
            )
            appState.cancelPendingEnrollmentInput()
            onEnrolled?(bundle)
            dismiss()
        } catch is CancellationError {
            return
        } catch {
            errorMessage = EnrollmentErrorFormatter.message(for: error)
        }
    }

    private func retryConfigDownload() async {
        errorMessage = nil
        do {
            let bundle = try await appState.retryPendingEnrollmentConfigDownload()
            appState.cancelPendingEnrollmentInput()
            onEnrolled?(bundle)
            dismiss()
        } catch is CancellationError {
            return
        } catch {
            errorMessage = EnrollmentErrorFormatter.message(for: error)
        }
    }
}
