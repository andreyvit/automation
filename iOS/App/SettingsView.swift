import AutomationMobileCore
import SwiftUI
import UIKit

struct SettingsView: View {
    @Bindable var appState: AppState
    @Environment(\.dismiss) private var dismiss

    @State private var showBundleImportAlert = false
    @State private var showRepairSheet = false
    @State private var statusMessage: String?
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            List {
                Section("T3 Server") {
                    if let creds = appState.credentials {
                        LabeledContent("Server", value: creds.environmentLabel)
                        LabeledContent("Host", value: creds.baseURL.absoluteString)
                        LabeledContent("Status", value: appState.connectionStatus.labelText)
                    } else {
                        Text("Not paired")
                            .foregroundStyle(.secondary)
                    }

                    Button("Re-pair T3") {
                        showRepairSheet = true
                    }
                }

                Section("Setup Bundle") {
                    if let bundle = appState.setupBundle {
                        LabeledContent("Configured Bots", value: "\(bundle.bots.count)")
                        LabeledContent("T3 URL", value: bundle.t3BaseURL)
                    }

                    Button("Re-import Setup Bundle from Clipboard") {
                        reimportFromClipboard()
                    }
                }

                Section("Voice & Display") {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("Spoken reply length")
                            Spacer()
                            Text("~\(appState.maxWords) words")
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                        Slider(
                            value: Binding(
                                get: { Double(appState.maxWords) },
                                set: { appState.maxWords = Int($0.rounded()) }
                            ),
                            in: 40...200,
                            step: 10
                        )
                    }

                    Toggle("Keep screen on while charging", isOn: $appState.keepScreenOnWhileCharging)
                }

                if let bots = appState.setupBundle?.bots, !bots.isEmpty {
                    Section("Configured Bots") {
                        ForEach(bots) { bot in
                            HStack(spacing: 10) {
                                Circle()
                                    .fill(Color(hex: bot.accentHex))
                                    .frame(width: 10, height: 10)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(bot.name)
                                    Text("\(bot.turnPolicy.rawValue)\(bot.pinned ? " · pinned" : "")")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }

                if let statusMessage {
                    Section {
                        Text(statusMessage)
                            .font(.caption)
                            .foregroundStyle(.green)
                    }
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }

                Section {
                    Button("Run Onboarding Again", role: .destructive) {
                        Task {
                            await appState.resetOnboarding()
                            dismiss()
                        }
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(Color.black)
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .sheet(isPresented: $showRepairSheet) {
                RepairT3Sheet(appState: appState)
            }
        }
        .preferredColorScheme(.dark)
    }

    private func reimportFromClipboard() {
        statusMessage = nil
        errorMessage = nil
        guard let text = UIPasteboard.general.string, !text.isEmpty else {
            errorMessage = "Clipboard is empty."
            return
        }
        do {
            let bundle = try appState.importSetupBundle(jsonText: text)
            statusMessage = "Imported setup bundle (\(bundle.bots.count) bots)."
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

private struct RepairT3Sheet: View {
    @Bindable var appState: AppState
    @Environment(\.dismiss) private var dismiss

    @State private var hostText: String
    @State private var codeText: String = ""
    @State private var isPairing = false
    @State private var errorText: String?
    @State private var showScanner = false

    init(appState: AppState) {
        self.appState = appState
        self._hostText = State(initialValue: appState.setupBundle?.t3BaseURL ?? appState.credentials?.baseURL.absoluteString ?? "")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Quick Pair") {
                    Button("Scan T3 Pairing QR") {
                        showScanner = true
                    }
                    Button("Paste Pairing Link or Code") {
                        if let raw = UIPasteboard.general.string, !raw.isEmpty {
                            Task { await pair(raw: raw) }
                        } else {
                            errorText = "Clipboard is empty."
                        }
                    }
                }

                Section("Manual") {
                    TextField("https://example-host.ts.net", text: $hostText)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("Pairing code or URL", text: $codeText)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button(isPairing ? "Pairing…" : "Connect & Pair") {
                        Task { await pairManual() }
                    }
                    .disabled(isPairing || codeText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                if let errorText {
                    Section {
                        Text(errorText)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("Re-pair T3")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .sheet(isPresented: $showScanner) {
                QRScannerSheet(
                    title: "Scan T3 Pairing QR",
                    subtitle: "Scan a pairing QR code from T3"
                ) { payload in
                    Task { await pair(raw: payload) }
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    private func pair(raw: String) async {
        isPairing = true
        errorText = nil
        defer { isPairing = false }
        do {
            _ = try await appState.pairT3(rawInput: raw)
            await appState.connectIfPaired()
            dismiss()
        } catch {
            errorText = error.localizedDescription
        }
    }

    private func pairManual() async {
        let code = codeText.trimmingCharacters(in: .whitespacesAndNewlines)
        isPairing = true
        errorText = nil
        defer { isPairing = false }
        do {
            if code.contains("://") {
                _ = try await appState.pairT3(rawInput: code)
            } else {
                _ = try await appState.pairT3(host: hostText, code: code)
            }
            await appState.connectIfPaired()
            dismiss()
        } catch {
            errorText = error.localizedDescription
        }
    }
}
