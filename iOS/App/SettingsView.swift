import AutomationMobileCore
import SwiftUI
import UIKit
import UserNotifications

struct SettingsView: View {
    @Bindable var appState: AppState
    @Environment(\.dismiss) private var dismiss

    @State private var showRepairSheet = false
    @State private var showReenrollSheet = false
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

                Section("Server Config") {
                    LabeledContent("Server", value: enrolledServerHostDisplay)
                    LabeledContent("Last Synced", value: lastConfigSyncDisplay)

                    if appState.configNeedsReenrollment {
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Token invalid — re-enroll with server")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(.orange)
                                Text("Your existing local config stays active until you re-enroll.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 4)
                    }

                    if let pending = appState.pendingEnrolledCredentials {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Pending config download")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.orange)
                            Text(pending.skirosBaseURL)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 2)

                        Button(appState.isEnrolling ? "Downloading…" : "Retry Download Config") {
                            Task {
                                statusMessage = nil
                                errorMessage = nil
                                do {
                                    let bundle = try await appState.retryPendingEnrollmentConfigDownload()
                                    statusMessage = "Downloaded server config (\(bundle.bots.count) bots)."
                                } catch is CancellationError {
                                    return
                                } catch {
                                    errorMessage = EnrollmentErrorFormatter.message(for: error)
                                }
                            }
                        }
                        .disabled(appState.isEnrolling)

                        Button("Discard Pending Enrollment", role: .destructive) {
                            appState.discardPendingEnrollment()
                        }
                        .disabled(appState.isEnrolling)
                    }

                    if let syncError = appState.configSyncError {
                        Text(syncError)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }

                    Button(appState.isSyncingConfig ? "Syncing Config…" : "Sync Config from Server") {
                        Task {
                            statusMessage = nil
                            errorMessage = nil
                            let ok = await appState.syncConfigFromServer()
                            if ok, let count = appState.setupBundle?.bots.count {
                                statusMessage = "Synced server config (\(count) bot\(count == 1 ? "" : "s"))."
                            }
                        }
                    }
                    .disabled(appState.isSyncingConfig || !canSyncServerConfig)

                    Button("Re-enroll with OTP Code") {
                        showReenrollSheet = true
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
            .sheet(isPresented: $showReenrollSheet) {
                ReenrollServerSheet(appState: appState) { bundle in
                    statusMessage = "Enrolled and synced config (\(bundle.bots.count) bot\(bundle.bots.count == 1 ? "" : "s"))."
                    errorMessage = nil
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    private var canSyncServerConfig: Bool {
        guard let bundle = appState.setupBundle else { return false }
        let hasHost = !bundle.skirosBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasToken = !bundle.skirosToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return hasHost && hasToken
    }

    private var enrolledServerHostDisplay: String {
        let host = appState.setupBundle?.skirosBaseURL.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return host.isEmpty ? "Not enrolled" : host
    }

    private var lastConfigSyncDisplay: String {
        guard let date = appState.lastConfigSyncDate else {
            return "Never synced"
        }
        return date.formatted(date: .abbreviated, time: .shortened)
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

private struct ReenrollServerSheet: View {
    @Bindable var appState: AppState
    let onEnrolled: (SetupBundle) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var hostText: String
    @State private var codeText: String = ""
    @State private var errorText: String?
    @State private var showScanner = false
    @State private var stagedLinkConfirmation: MobileEnrollInput?

    init(appState: AppState, onEnrolled: @escaping (SetupBundle) -> Void) {
        self.appState = appState
        self.onEnrolled = onEnrolled
        self._hostText = State(
            initialValue: appState.pendingEnrolledCredentials?.skirosBaseURL
                ?? appState.setupBundle?.skirosBaseURL
                ?? ""
        )
    }

    var body: some View {
        NavigationStack {
            Form {
                if let pending = appState.pendingEnrolledCredentials {
                    Section("Pending Config Download") {
                        Text("Device token issued for \(pending.skirosBaseURL). Retry downloading config without a new OTP code.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Button(appState.isEnrolling ? "Downloading…" : "Retry Download Config") {
                            Task { await retryPendingDownload() }
                        }
                        .disabled(appState.isEnrolling)
                        Button("Discard Pending Enrollment", role: .destructive) {
                            appState.discardPendingEnrollment()
                        }
                        .disabled(appState.isEnrolling)
                    }
                }

                Section("Enrollment Link / QR") {
                    Button("Scan Enrollment QR") {
                        showScanner = true
                    }
                    .disabled(appState.isEnrolling)

                    Button("Paste Enrollment Link") {
                        if let raw = UIPasteboard.general.string, !raw.isEmpty {
                            stageEnrollmentLink(raw)
                        } else {
                            errorText = "Clipboard is empty."
                        }
                    }
                    .disabled(appState.isEnrolling)
                }

                if let staged = stagedLinkConfirmation {
                    Section("Confirm Host Before Enrolling") {
                        LabeledContent("Host", value: staged.baseURL.absoluteString)
                        LabeledContent("Code", value: MobileEnrollmentCode.masked(staged.code))
                        Button(appState.isEnrolling ? "Enrolling…" : "Confirm & Enroll") {
                            Task { await enroll(host: staged.baseURL.absoluteString, code: staged.code) }
                        }
                        .disabled(appState.isEnrolling)
                        Button("Cancel Link", role: .cancel) {
                            stagedLinkConfirmation = nil
                        }
                        .disabled(appState.isEnrolling)
                    }
                }

                Section("Manual Entry") {
                    TextField("https://server.example.ts.net:8444", text: $hostText)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    TextField("XXXX-XXXX", text: $codeText)
                        .font(.system(.body, design: .monospaced))
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                        .onChange(of: codeText) { _, newValue in
                            let upper = MobileEnrollmentCode.uppercaseASCIIOnly(newValue)
                            if upper != newValue {
                                codeText = upper
                            }
                        }
                    Button(appState.isEnrolling ? "Enrolling…" : "Enroll & Download Config") {
                        Task { await enroll(host: hostText, code: codeText) }
                    }
                    .disabled(
                        appState.isEnrolling
                            || hostText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            || codeText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    )
                }

                if let errorText {
                    Section {
                        Text(errorText)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("Re-enroll with Server")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .disabled(appState.isEnrolling)
                }
            }
            .sheet(isPresented: $showScanner) {
                QRScannerSheet(
                    title: "Scan Enrollment QR",
                    subtitle: "Scan an enrollment QR from your Automation Server"
                ) { payload in
                    stageEnrollmentLink(payload)
                }
            }
            .onDisappear {
                stagedLinkConfirmation = nil
            }
        }
        .preferredColorScheme(.dark)
    }

    private func stageEnrollmentLink(_ raw: String) {
        errorText = nil
        do {
            let parsed = try MobileEnrollInput.parse(urlString: raw)
            // Keep staged link/QR input strictly separate from manual fields so canceling
            // link confirmation never leaves the OTP sitting in the manual form.
            stagedLinkConfirmation = parsed
        } catch {
            errorText = EnrollmentErrorFormatter.message(for: error)
        }
    }

    private func enroll(host: String, code: String) async {
        errorText = nil
        do {
            let bundle = try await appState.enrollWithServer(host: host, code: code)
            stagedLinkConfirmation = nil
            codeText = ""
            onEnrolled(bundle)
            dismiss()
        } catch is CancellationError {
            return
        } catch {
            errorText = EnrollmentErrorFormatter.message(for: error)
        }
    }

    private func retryPendingDownload() async {
        errorText = nil
        do {
            let bundle = try await appState.retryPendingEnrollmentConfigDownload()
            stagedLinkConfirmation = nil
            codeText = ""
            onEnrolled(bundle)
            dismiss()
        } catch is CancellationError {
            return
        } catch {
            errorText = EnrollmentErrorFormatter.message(for: error)
        }
    }
}
