import AutomationMobileCore
import SwiftUI
import UIKit
import UserNotifications

struct SettingsView: View {
    @Bindable var appState: AppState
    @Environment(\.dismiss) private var dismiss

    @State private var showRepairSheet = false
    @State private var statusMessage: String?
    @State private var errorMessage: String?
    @State private var isRefreshingPush = false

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

                Section("Audio & Voice") {
                    Picker(
                        "Default Audio Route",
                        selection: Binding(
                            get: { appState.defaultAudioRoutePreference },
                            set: { appState.setDefaultAudioRoute($0) }
                        )
                    ) {
                        ForEach(AudioRoutePreference.allCases) { route in
                            Text(route.displayName).tag(route)
                        }
                    }

                    LabeledContent("Active Route", value: appState.activeRouteDescription)

                    Toggle(
                        isOn: Binding(
                            get: { appState.voiceBargeInEnabled },
                            set: { appState.setVoiceBargeInEnabled($0) }
                        )
                    ) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Voice Barge-in")
                            Text("Interrupt bot by speaking · Turn off if road noise false-triggers")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Section("Speech & Display") {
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

                Section("Push Alerts") {
                    LabeledContent("APNs Environment", value: appState.pushRegistrationManager.apnsEnvironment.rawValue)

                    HStack(spacing: 8) {
                        Circle()
                            .fill(pushStatusColor)
                            .frame(width: 8, height: 8)
                        Text(appState.pushRegistrationManager.statusSummaryLine)
                            .font(.footnote)
                            .foregroundStyle(appState.pushRegistrationManager.lastRegistrationError == nil ? Color.secondary : Color.orange)
                    }

                    LabeledContent("Time Sensitive", value: timeSensitiveLabel)

                    Button(isRefreshingPush ? "Refreshing…" : "Refresh Push Registration") {
                        Task {
                            isRefreshingPush = true
                            defer { isRefreshingPush = false }
                            await appState.pushRegistrationManager.registerForRemoteNotificationsIfAuthorized()
                            await appState.pushRegistrationManager.uploadTokenIfNeeded(force: true)
                        }
                    }
                    .disabled(isRefreshingPush || appState.pushRegistrationManager.isRegistering)
                }

                Section("Apple Health") {
                    HStack(spacing: 8) {
                        Circle()
                            .fill(appState.healthSyncManager.isStale ? Color.orange : Color.green)
                            .frame(width: 8, height: 8)
                        Text(appState.healthSyncManager.statusSummaryLine)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }

                    if appState.healthSyncManager.pendingDayCount > 0 {
                        LabeledContent("Pending days", value: "\(appState.healthSyncManager.pendingDayCount)")
                    }

                    Button(appState.healthSyncManager.isSyncing ? "Syncing…" : "Sync Health Now") {
                        Task {
                            _ = await appState.healthSyncManager.syncNow(
                                reason: "manual_settings",
                                allowRetryAfterPermanentError: true
                            )
                        }
                    }
                    .disabled(!appState.healthSyncManager.isConfigured || appState.healthSyncManager.isSyncing)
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

                if let keychainError = appState.keychainError {
                    Section("Keychain Error") {
                        Text(keychainError)
                            .font(.caption)
                            .foregroundStyle(.red)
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

    private var pushStatusColor: Color {
        if !appState.pushRegistrationManager.isConfigured {
            return .gray
        }
        if appState.pushRegistrationManager.lastRegistrationError != nil {
            return .orange
        }
        if let token = appState.pushRegistrationManager.lastUploadedToken, !token.isEmpty {
            return .green
        }
        return .blue
    }

    private var timeSensitiveLabel: String {
        switch appState.pushRegistrationManager.timeSensitiveSetting {
        case .enabled:
            return "Enabled"
        case .disabled:
            return "Disabled"
        case .notSupported:
            return "Not configured"
        @unknown default:
            return "Unknown"
        }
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
