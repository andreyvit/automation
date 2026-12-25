import AlarmKit
import AutomationMobileCore
import SwiftUI
import UIKit
import UserNotifications

struct SettingsView: View {
    @Bindable var appState: AppState
    @AppStorage(LiveAudioSession.speedKey) private var speedTenths = LiveAudioSession.defaultSpeedTenths
    @Environment(\.dismiss) private var dismiss

    @State private var protectedAction: VoiceCommand?
    @State private var showCommands = false
    @State private var showReenrollSheet = false
    @State private var statusMessage: String?
    @State private var errorMessage: String?
    @State private var isRefreshingPush = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    NavigationLink {
                        VoiceCommandGuide(bots: appState.setupBundle?.bots ?? [])
                    } label: {
                        Label("Voice Commands · Голосовые команды", systemImage: "waveform")
                    }
                }

                Section("Previews") {
                    NavigationLink {
                        SoundPreviewView(appState: appState)
                    } label: {
                        Label("Sounds & Haptics", systemImage: "speaker.wave.2")
                    }
                    NavigationLink {
                        AlarmPreviewView().environment(appState)
                    } label: {
                        Label("Wake-up Alarm", systemImage: "alarm")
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

                AudioDeviceControls(appState: appState)
                Section("Audio & Voice") {
                    VStack(alignment: .leading, spacing: 4) {
                        LabeledContent("Active Route", value: appState.activeRouteDescription)
                        Text("USB and wired mics come first. With AirPods, Automation prefers the iPhone mic. After 10 minutes idle, it picks devices again.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }

                    Toggle(
                        isOn: Binding(
                            get: { appState.voiceBargeInEnabled },
                            set: { appState.setVoiceBargeInEnabled($0) }
                        )
                    ) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Interrupt by Voice")
                            Text("Turn off if the bot hears itself or road noise. You can still tap to interrupt.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Section("Speech & Display") {
                    Stepper(value: $speedTenths, in: 5...20) {
                        LabeledContent("Speaking speed") {
                            Text("\(Double(speedTenths) / 10, specifier: "%.1f")×")
                                .monospacedDigit()
                        }
                    }
                    .onChange(of: speedTenths) { _, value in
                        appState.setVoiceSpeed(value)
                    }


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

                    Button(pushPermissionActionTitle) {
                        isRefreshingPush = true
                        Task {
                            defer { isRefreshingPush = false }
                            await appState.pushRegistrationManager.requestAuthorizationAndRegister()
                        }
                    }
                    .disabled(isRefreshingPush)

                    Button(isRefreshingPush ? "Refreshing…" : "Refresh Push Registration") {
                        Task {
                            isRefreshingPush = true
                            defer { isRefreshingPush = false }
                            await appState.pushRegistrationManager.registerForRemoteNotificationsIfAuthorized()
                            await appState.pushRegistrationManager.uploadTokenIfNeeded(force: true)
                        }
                    }
                    .disabled(!appState.pushRegistrationManager.canRegister || isRefreshingPush || appState.pushRegistrationManager.isRegistering)
                }

                Section("Emergency wake-ups") {
                    Button("Enable Wake-up Alarms") {
                        Task {
                            do {
                                let state = try await AlarmManager.shared.requestAuthorization()
                                statusMessage = state == .authorized ? "Wake-up alarms allowed." : "Allow Alarms for Automation in iPhone Settings."
                            } catch { errorMessage = error.localizedDescription }
                        }
                    }
                    Text("Only emergency wake-ups repeat. Alarms can ring through Silent Mode and Focus if iOS runs the app in time. Tap I’m awake or stop the alarm to end retries.")
                        .font(.footnote).foregroundStyle(.secondary)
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
            .navigationDestination(isPresented: $showCommands) {
                VoiceCommandGuide(bots: appState.setupBundle?.bots ?? [])
            }
            .onChange(of: appState.voicePresentation, initial: true) { _, command in
                if let command, [.discardEnrollment, .importBundle, .onboarding].contains(command) {
                    protectedAction = command
                    appState.voicePresentation = nil
                } else if command == .help {
                    showCommands = true
                    appState.voicePresentation = nil
                } else if command == .setup {
                    showReenrollSheet = true
                    appState.voicePresentation = nil
                }
            }
            .confirmationDialog("Confirm voice request", isPresented: Binding(
                get: { protectedAction != nil }, set: { if !$0 { protectedAction = nil } }
            ), titleVisibility: .visible, presenting: protectedAction) { action in
                if action == .importBundle {
                    Button("Import setup from clipboard") { reimportFromClipboard() }
                } else if action == .onboarding {
                    Button("Run onboarding again", role: .destructive) {
                        Task { await appState.resetOnboarding(); dismiss() }
                    }
                } else if action == .discardEnrollment {
                    Button("Discard pending enrollment", role: .destructive) { appState.discardPendingEnrollment() }
                        .disabled(appState.isEnrolling || appState.pendingEnrolledCredentials == nil)
                }
                Button("Cancel", role: .cancel) {}
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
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

    private var pushPermissionActionTitle: String {
        switch appState.pushRegistrationManager.authorizationStatus {
        case .denied, .authorized: "Open Notification Settings"
        default: "Enable Notifications"
        }
    }

    private var pushStatusColor: Color {
        guard appState.pushRegistrationManager.canRegister else { return .orange }
        if !appState.pushRegistrationManager.isConfigured {
            return .gray
        }
        if appState.pushRegistrationManager.lastRegistrationError != nil {
            return .orange
        }
        if appState.pushRegistrationManager.hasRegisteredCurrentToken {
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

private struct VoiceCommandGuide: View {
    let bots: [BotProfile]
    @State private var query = ""

    private struct Row: Identifiable {
        let effect: String
        let phrases: [String]
        var id: String { effect }

        func matches(_ query: String) -> Bool {
            query.isEmpty || effect.localizedStandardContains(query)
                || phrases.contains { $0.localizedStandardContains(query) }
        }
    }

    var body: some View {
        List {
            if query.isEmpty {
                Section {
                    Text("Say one command at a time, then pause. Each line lists alternatives.")
                    Text("Произнесите одну команду и сделайте паузу. В каждой строке — варианты одной команды.")
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
            }
            ForEach(VoiceCommand.guide.indices, id: \.self) { index in
                let group = VoiceCommand.guide[index]
                rows(group.title, group.entries.map { Row(effect: $0.effect, phrases: $0.phrases) })
                if index == 0 {
                    rows("Examples · Примеры", VoiceCommand.examples(bots: bots).map {
                        Row(effect: $0.effect, phrases: $0.phrases)
                    })
                    if bots.isEmpty {
                        rows("Bots · Собеседники", [
                            Row(effect: "Switch by name or ID after setup · После настройки укажите имя или ID",
                                phrases: ["switch to …", "switch me to …", "переключись на …", "переключи меня на …"]),
                        ])
                    }
                    rows("Turn ending · Конец реплики", TurnEndRules.guide.map {
                        Row(effect: $0.effect, phrases: $0.phrases)
                    })
                }
            }
            rows("During playback · Во время ответа", [
                Row(effect: "Ask to hear it again · Попросить повторить ответ",
                    phrases: ["repeat", "repeat please", "please repeat", "repeat that", "say that again",
                              "repeat the last message", "repeat your last message", "повтори", "повтори пожалуйста"]),
                Row(effect: "Acknowledge and keep playing · Слушать дальше",
                    phrases: ["uh huh", "uhuh", "mm hmm", "mhm", "got it", "i got it", "ага", "угу"]),
            ])
        }
        .navigationTitle("Voice Commands")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, prompt: "Phrase or effect · Фраза или действие")
    }

    @ViewBuilder
    private func rows(_ title: String, _ entries: [Row]) -> some View {
        let results = entries.filter { $0.matches(query) }
        if !results.isEmpty {
            Section(title) {
                ForEach(results) { row in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(row.effect).font(.subheadline.weight(.semibold))
                        ForEach([true, false], id: \.self) { english in
                            let alternatives = row.phrases.filter { $0.first?.isASCII == english }
                            if !alternatives.isEmpty {
                                Text(alternatives.joined(separator: "  ·  "))
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
        }
    }
}
