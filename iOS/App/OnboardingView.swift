import AutomationMobileCore
import AVFAudio
import HealthKit
import SwiftUI
import UIKit
import UserNotifications

/// Thread-safe peak amplitude accumulator for the real `AVAudioEngine` input tap.
private final class MicProbeAccumulator: @unchecked Sendable {
    private let lock = NSLock()
    private var maxPeak: Float = 0
    private var sampleCount: Int = 0

    func record(buffer: AVAudioPCMBuffer) {
        guard let channelData = buffer.floatChannelData else { return }
        let frames = Int(buffer.frameLength)
        guard frames > 0 else { return }
        let samples = channelData[0]
        var localPeak: Float = 0
        for index in 0..<frames {
            let value = abs(samples[index])
            if value > localPeak {
                localPeak = value
            }
        }
        lock.withLock {
            if localPeak > maxPeak {
                maxPeak = localPeak
            }
            sampleCount += frames
        }
    }

    func snapshot() -> (peak: Float, samples: Int) {
        lock.withLock { (maxPeak, sampleCount) }
    }
}

private final class MicCheckDraftBox: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = DraftBuffer()

    func applyPartial(_ text: String) {
        lock.withLock { _ = buffer.applyPartial(text) }
    }

    func applyCommitted(_ text: String) {
        lock.withLock { _ = buffer.applyCommitted(text) }
    }

    var fullText: String {
        lock.withLock { buffer.fullText }
    }
}

struct OnboardingView: View {
    @Bindable var appState: AppState

    @State private var step: Int
    @State private var enrollHostText: String
    @State private var enrollCodeText: String = ""
    @State private var enrollError: String?
    @State private var bundleJSONText: String = ""
    @State private var showAdvancedManualBundle = false
    @State private var bundleError: String?

    @State private var pairingHostText: String = ""
    @State private var pairingCodeText: String = ""
    @State private var isPairing = false
    @State private var pairingError: String?

    @State private var showEnrollQRScanner = false
    @State private var showBundleQRScanner = false
    @State private var showPairingQRScanner = false
    @State private var isEnrollScannerLive = false
    @State private var isBundleScannerLive = false
    @State private var isPairingScannerLive = false
    @State private var activeEnrollmentConfirmation: MobileEnrollInput?

    @State private var micGranted = false
    @State private var notificationsGranted = false
    @State private var healthStatusText = "Not requested"
    @State private var healthRequested = false

    @State private var isProbingMic = false
    @State private var micCheckPassed = false
    @State private var micCheckStatus: String?
    @State private var micProbeTask: Task<Void, Never>?
    @State private var activeAudioEngine: AVAudioEngine?

    init(appState: AppState) {
        self.appState = appState
        let initialStep: Int
        if appState.setupBundle == nil {
            initialStep = 1
        } else if appState.credentials == nil {
            initialStep = 2
        } else {
            initialStep = 3
        }
        self._step = State(initialValue: initialStep)
        self._enrollHostText = State(
            initialValue: appState.pendingEnrolledCredentials?.skirosBaseURL
                ?? appState.setupBundle?.skirosBaseURL
                ?? ""
        )
        self._pairingHostText = State(initialValue: appState.setupBundle?.t3BaseURL ?? "")
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            VStack(spacing: 0) {
                stepHeader
                    .padding(.horizontal, 24)
                    .padding(.top, 20)
                    .padding(.bottom, 16)

                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        if let keychainError = appState.keychainError {
                            errorBanner(keychainError)
                        }

                        switch step {
                        case 1:
                            setupBundleStep
                        case 2:
                            pairT3Step
                        default:
                            permissionsAndMicCheckStep
                        }
                    }
                    .padding(.horizontal, 24)
                    .padding(.bottom, 40)
                }
            }
        }
        .preferredColorScheme(.dark)
        .sheet(isPresented: $showEnrollQRScanner, onDismiss: {
            isEnrollScannerLive = false
            promotePendingEnrollmentIfReady()
        }) {
            QRScannerSheet(
                title: "Scan Enrollment QR",
                subtitle: "Point camera at the enrollment QR from your Automation Server"
            ) { payload in
                stageEnrollmentLink(payload)
            }
            .onAppear { isEnrollScannerLive = true }
        }
        .sheet(isPresented: $showBundleQRScanner, onDismiss: {
            isBundleScannerLive = false
            promotePendingEnrollmentIfReady()
        }) {
            QRScannerSheet(
                title: "Scan Setup Bundle",
                subtitle: "Point camera at your setup bundle QR code"
            ) { payload in
                importBundle(payload)
            }
            .onAppear { isBundleScannerLive = true }
        }
        .sheet(isPresented: $showPairingQRScanner, onDismiss: {
            isPairingScannerLive = false
            promotePendingEnrollmentIfReady()
        }) {
            QRScannerSheet(
                title: "Scan T3 Pairing QR",
                subtitle: "Point camera at the QR code from `t3 pair` or T3 desktop"
            ) { payload in
                Task { await runPairing(rawInput: payload) }
            }
            .onAppear { isPairingScannerLive = true }
        }
        .onAppear {
            promotePendingEnrollmentIfReady()
        }
        .onChange(of: appState.pendingEnrollmentInput) { _, incoming in
            if incoming != nil {
                if isAnyScannerPresented {
                    showEnrollQRScanner = false
                    showBundleQRScanner = false
                    showPairingQRScanner = false
                } else {
                    promotePendingEnrollmentIfReady()
                }
            } else {
                activeEnrollmentConfirmation = nil
            }
        }
        .sheet(item: $activeEnrollmentConfirmation, onDismiss: {
            if activeEnrollmentConfirmation == nil {
                appState.cancelPendingEnrollmentInput()
            }
        }) { pendingInput in
            EnrollmentConfirmationSheet(
                appState: appState,
                input: pendingInput
            ) { bundle in
                enrollError = nil
                enrollHostText = bundle.skirosBaseURL
                enrollCodeText = ""
                pairingHostText = bundle.t3BaseURL
                step = 2
            }
        }
        .onDisappear {
            stopMicProbe()
        }
        .task {
            await refreshPermissionStates()
        }
    }

    // MARK: - Step Header

    private var stepHeader: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                ForEach(1...3, id: \.self) { index in
                    Capsule()
                        .fill(index <= step ? Color.white : Color.white.opacity(0.18))
                        .frame(height: 4)
                }
            }
            HStack {
                Text("Step \(step) of 3")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if step > 1 {
                    Button("Back") {
                        stopMicProbe()
                        step = max(1, step - 1)
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.75))
                }
            }
        }
    }

    // MARK: - Step 1: Enroll with Automation Server

    private var setupBundleStep: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Enroll with Automation Server")
                    .font(.largeTitle.bold())
                    .foregroundStyle(.white)
                Text("Scan the enrollment QR, paste an enrollment link, or enter your server URL and 8-character one-time code to download your setup config.")
                    .font(.body)
                    .foregroundStyle(.secondary)
            }

            if let bundle = appState.setupBundle {
                verifiedCard(
                    title: "Config loaded",
                    detail: "\(bundle.t3BaseURL) · \(bundle.bots.count) bot\(bundle.bots.count == 1 ? "" : "s") configured"
                )
            }

            if let pending = appState.pendingEnrolledCredentials {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                            .foregroundStyle(.orange)
                        Text("Device enrolled — finish downloading config")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                    }
                    Text("Your token for \(pending.skirosBaseURL) was issued, so you don't need a new OTP code. Tap Retry to download your config.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    HStack(spacing: 10) {
                        Button {
                            Task { await retryPendingEnrollment() }
                        } label: {
                            HStack {
                                if appState.isEnrolling {
                                    ProgressView().tint(.black)
                                }
                                Text(appState.isEnrolling ? "Downloading…" : "Retry Download Config")
                                    .fontWeight(.semibold)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.white)
                        .foregroundStyle(.black)
                        .disabled(appState.isEnrolling)

                        Button("Start Over") {
                            appState.discardPendingEnrollment()
                            enrollError = nil
                        }
                        .buttonStyle(.bordered)
                        .tint(.white)
                        .disabled(appState.isEnrolling)
                    }
                }
                .padding(14)
                .background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 12))
            }

            VStack(spacing: 12) {
                Button {
                    showEnrollQRScanner = true
                } label: {
                    Label("Scan Enrollment QR", systemImage: "qrcode.viewfinder")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                }
                .buttonStyle(.borderedProminent)
                .tint(.white)
                .foregroundStyle(.black)
                .disabled(appState.isEnrolling)

                Button {
                    if let pasted = UIPasteboard.general.string, !pasted.isEmpty {
                        stageEnrollmentLink(pasted)
                    } else {
                        enrollError = "Clipboard is empty."
                    }
                } label: {
                    Label("Paste Enrollment Link", systemImage: "doc.on.clipboard")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                }
                .buttonStyle(.bordered)
                .tint(.white)
                .disabled(appState.isEnrolling)
            }

            VStack(alignment: .leading, spacing: 10) {
                Text("Manual enrollment")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                TextField("https://server.example.ts.net:8444", text: $enrollHostText)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .padding(12)
                    .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))

                TextField("XXXX-XXXX", text: $enrollCodeText)
                    .font(.system(.body, design: .monospaced))
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled()
                    .onChange(of: enrollCodeText) { _, newValue in
                        let upper = MobileEnrollmentCode.uppercaseASCIIOnly(newValue)
                        if upper != newValue {
                            enrollCodeText = upper
                        }
                    }
                    .padding(12)
                    .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))

                Button {
                    Task { await runManualEnrollment() }
                } label: {
                    HStack {
                        if appState.isEnrolling {
                            ProgressView().tint(.white)
                        }
                        Text(appState.isEnrolling ? "Enrolling…" : "Enroll & Download Config")
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                }
                .buttonStyle(.borderedProminent)
                .disabled(
                    appState.isEnrolling
                        || enrollHostText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        || enrollCodeText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                )
            }

            if let activeError = enrollError ?? appState.pendingEnrollmentLinkError {
                errorBanner(activeError)
            }

            DisclosureGroup("Advanced: Manual JSON / Setup QR", isExpanded: $showAdvancedManualBundle) {
                VStack(alignment: .leading, spacing: 12) {
                    Button {
                        if let pasted = UIPasteboard.general.string, !pasted.isEmpty {
                            importBundle(pasted)
                        } else {
                            bundleError = "Clipboard is empty."
                        }
                    } label: {
                        Label("Paste Setup Bundle JSON", systemImage: "doc.on.clipboard")
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                    }
                    .buttonStyle(.bordered)
                    .tint(.white)

                    Button {
                        showBundleQRScanner = true
                    } label: {
                        Label("Scan Setup QR Code", systemImage: "qrcode.viewfinder")
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                    }
                    .buttonStyle(.bordered)
                    .tint(.white)

                    VStack(alignment: .trailing, spacing: 10) {
                        TextEditor(text: $bundleJSONText)
                            .font(.system(.caption, design: .monospaced))
                            .frame(minHeight: 140)
                            .scrollContentBackground(.hidden)
                            .padding(10)
                            .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))

                        Button("Validate & Save") {
                            importBundle(bundleJSONText)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(bundleJSONText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }

                    if let bundleError {
                        errorBanner(bundleError)
                    }
                }
                .padding(.top, 10)
            }
            .foregroundStyle(.secondary)

            if appState.setupBundle != nil {
                Button {
                    pairingHostText = appState.setupBundle?.t3BaseURL ?? pairingHostText
                    step = 2
                } label: {
                    Text("Continue to Pair T3")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                }
                .buttonStyle(.borderedProminent)
                .tint(.blue)
            }
        }
    }

    // MARK: - Step 2: Pair T3

    private var pairT3Step: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Pair with T3")
                    .font(.largeTitle.bold())
                    .foregroundStyle(.white)
                Text("Scan the pairing QR from your T3 host or paste a pairing link or one-time code to bind a P-256 DPoP session.")
                    .font(.body)
                    .foregroundStyle(.secondary)
            }

            if let creds = appState.credentials {
                let botCount = appState.setupBundle?.bots.count ?? 0
                verifiedCard(
                    title: "Paired with \(creds.environmentLabel)",
                    detail: "\(creds.baseURL.absoluteString) · \(botCount) bot\(botCount == 1 ? "" : "s") configured (live socket connects after setup)"
                )
            }

            VStack(spacing: 12) {
                Button {
                    showPairingQRScanner = true
                } label: {
                    Label("Scan T3 Pairing QR", systemImage: "qrcode.viewfinder")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                }
                .buttonStyle(.borderedProminent)
                .tint(.white)
                .foregroundStyle(.black)
                .disabled(isPairing)

                Button {
                    if let pasted = UIPasteboard.general.string, !pasted.isEmpty {
                        Task { await runPairing(rawInput: pasted) }
                    } else {
                        pairingError = "Clipboard is empty."
                    }
                } label: {
                    Label("Paste Pairing Link or Code", systemImage: "doc.on.clipboard")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                }
                .buttonStyle(.bordered)
                .tint(.white)
                .disabled(isPairing)
            }

            VStack(alignment: .leading, spacing: 10) {
                Text("Manual entry")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                TextField("https://example-host.ts.net", text: $pairingHostText)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .padding(12)
                    .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))

                TextField("Pairing code or full pairing URL", text: $pairingCodeText)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .padding(12)
                    .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))

                Button {
                    Task { await runManualPairing() }
                } label: {
                    HStack {
                        if isPairing {
                            ProgressView().tint(.white)
                        }
                        Text(isPairing ? "Pairing…" : "Pair & Verify")
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                }
                .buttonStyle(.borderedProminent)
                .disabled(isPairing || pairingCodeText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            if let pairingError {
                errorBanner(pairingError)
            }

            if appState.credentials != nil {
                Button {
                    step = 3
                } label: {
                    Text("Continue to Permissions")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                }
                .buttonStyle(.borderedProminent)
                .tint(.blue)
            }
        }
    }

    // MARK: - Step 3: Permissions & Real Hardware Mic Input Check

    private var permissionsAndMicCheckStep: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Permissions & Mic Check")
                    .font(.largeTitle.bold())
                    .foregroundStyle(.white)
                Text("Grant permissions upfront so iOS never interrupts you mid-drive.")
                    .font(.body)
                    .foregroundStyle(.secondary)
            }

            VStack(spacing: 12) {
                permissionRow(
                    icon: "mic.fill",
                    title: "Microphone",
                    subtitle: "Hands-free voice capture for T3 bots",
                    status: micGranted ? "Granted" : "Required",
                    granted: micGranted
                ) {
                    Task {
                        let granted = await AVAudioApplication.requestRecordPermission()
                        micGranted = granted
                    }
                }

                permissionRow(
                    icon: "bell.badge.fill",
                    title: "Notifications",
                    subtitle: "Urgent alerts from your bots",
                    status: notificationsGranted ? "Allowed" : "Enable",
                    granted: notificationsGranted
                ) {
                    Task {
                        let center = UNUserNotificationCenter.current()
                        let granted = (try? await center.requestAuthorization(options: [.alert, .sound, .badge])) ?? false
                        notificationsGranted = granted
                    }
                }

                permissionRow(
                    icon: "heart.fill",
                    title: "Apple Health",
                    subtitle: "Daily health export to Automation Server",
                    status: healthStatusText,
                    granted: healthRequested
                ) {
                    Task { await requestHealthPermission() }
                }
            }

            VStack(alignment: .leading, spacing: 12) {
                Text("10-Second Voice & Mic Check")
                    .font(.headline)
                    .foregroundStyle(.white)
                Text("Captures a short phrase via ElevenLabs Scribe and plays it back in your bot's voice without sending anything to T3.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if isProbingMic {
                    HStack {
                        ProgressView()
                            .tint(.white)
                        Text(micCheckStatus ?? "Speak a short sentence — testing mic & voice…")
                            .font(.subheadline)
                            .foregroundStyle(.white)
                        Spacer()
                        Button("Stop") {
                            stopMicProbe()
                        }
                        .buttonStyle(.bordered)
                    }
                    .padding(14)
                    .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
                } else {
                    Button {
                        startHardwareMicProbe()
                    } label: {
                        Label(
                            micCheckPassed ? "Run Voice & Mic Check Again" : "Test Mic & Bot Voice",
                            systemImage: micCheckPassed ? "checkmark.circle.fill" : "waveform"
                        )
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                    }
                    .buttonStyle(.bordered)
                    .tint(micCheckPassed ? .green : .white)
                }

                if let micCheckStatus, !isProbingMic {
                    Text(micCheckStatus)
                        .font(.caption)
                        .foregroundStyle(micCheckPassed ? .green : .secondary)
                }
            }
            .padding(16)
            .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 16))

            Button {
                stopMicProbe()
                appState.completeOnboarding()
            } label: {
                Text("Finish Setup")
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
            }
            .buttonStyle(.borderedProminent)
            .tint(.white)
            .foregroundStyle(.black)
        }
    }

    // MARK: - Helpers

    private func verifiedCard(title: String, detail: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "checkmark.circle.fill")
                .font(.title3)
                .foregroundStyle(.green)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(14)
        .background(Color.green.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
            Text(message)
                .font(.caption)
                .foregroundStyle(.red)
            Spacer()
        }
        .padding(12)
        .background(Color.red.opacity(0.14), in: RoundedRectangle(cornerRadius: 10))
    }

    private func permissionRow(
        icon: String,
        title: String,
        subtitle: String,
        status: String,
        granted: Bool,
        action: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.title3)
                .foregroundStyle(granted ? .green : .white)
                .frame(width: 28)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button(status, action: action)
                .font(.caption.weight(.semibold))
                .buttonStyle(.bordered)
                .tint(granted ? .green : .white)
        }
        .padding(14)
        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 14))
    }

    private var isAnyScannerPresented: Bool {
        showEnrollQRScanner || showBundleQRScanner || showPairingQRScanner
            || isEnrollScannerLive || isBundleScannerLive || isPairingScannerLive
    }

    private func promotePendingEnrollmentIfReady() {
        guard !isAnyScannerPresented else { return }
        if let pending = appState.pendingEnrollmentInput, activeEnrollmentConfirmation != pending {
            activeEnrollmentConfirmation = pending
        }
    }

    private func stageEnrollmentLink(_ raw: String) {
        enrollError = nil
        appState.pendingEnrollmentLinkError = nil
        do {
            let parsed = try MobileEnrollInput.parse(urlString: raw)
            // Keep staged link input strictly separate from manual form fields so canceling
            // confirmation never leaves a link-supplied OTP sitting in the manual inputs.
            appState.pendingEnrollmentInput = parsed
            promotePendingEnrollmentIfReady()
        } catch {
            enrollError = EnrollmentErrorFormatter.message(for: error)
        }
    }

    private func runManualEnrollment() async {
        enrollError = nil
        appState.pendingEnrollmentLinkError = nil
        do {
            let bundle = try await appState.enrollWithServer(
                host: enrollHostText,
                code: enrollCodeText
            )
            enrollCodeText = ""
            enrollHostText = bundle.skirosBaseURL
            pairingHostText = bundle.t3BaseURL
            step = 2
        } catch is CancellationError {
            return
        } catch {
            enrollError = EnrollmentErrorFormatter.message(for: error)
        }
    }

    private func retryPendingEnrollment() async {
        enrollError = nil
        do {
            let bundle = try await appState.retryPendingEnrollmentConfigDownload()
            enrollCodeText = ""
            enrollHostText = bundle.skirosBaseURL
            pairingHostText = bundle.t3BaseURL
            step = 2
        } catch is CancellationError {
            return
        } catch {
            enrollError = EnrollmentErrorFormatter.message(for: error)
        }
    }

    private func importBundle(_ raw: String) {
        do {
            let bundle = try appState.importSetupBundle(jsonText: raw)
            bundleError = nil
            enrollError = nil
            pairingHostText = bundle.t3BaseURL
            step = 2
        } catch {
            bundleError = error.localizedDescription
        }
    }

    private func runPairing(rawInput: String) async {
        isPairing = true
        pairingError = nil
        defer { isPairing = false }
        do {
            _ = try await appState.pairT3(rawInput: rawInput)
        } catch {
            pairingError = error.localizedDescription
        }
    }

    private func runManualPairing() async {
        let code = pairingCodeText.trimmingCharacters(in: .whitespacesAndNewlines)
        let host = pairingHostText.trimmingCharacters(in: .whitespacesAndNewlines)
        isPairing = true
        pairingError = nil
        defer { isPairing = false }
        do {
            if code.contains("://") {
                _ = try await appState.pairT3(rawInput: code)
            } else {
                _ = try await appState.pairT3(host: host, code: code)
            }
        } catch {
            pairingError = error.localizedDescription
        }
    }

    private func refreshPermissionStates() async {
        micGranted = (AVAudioApplication.shared.recordPermission == .granted)
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        notificationsGranted = (settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional)
    }

    private func requestHealthPermission() async {
        guard HKHealthStore.isHealthDataAvailable() else {
            healthStatusText = "Unavailable"
            return
        }
        do {
            try await appState.healthSyncManager.requestAuthorization()
            healthRequested = true
            healthStatusText = "Requested (21)"
        } catch {
            healthStatusText = "Needs HealthKit cap"
        }
    }

    private func startHardwareMicProbe() {
        let previousTask = micProbeTask
        previousTask?.cancel()
        micProbeTask = Task {
            // Await previous probe's teardown completely before starting a fresh audio session.
            await previousTask?.value
            if let engine = activeAudioEngine {
                tearDownAudioEngine(engine)
            }
            await appState.liveAudioSession.deactivateSession()
            guard !Task.isCancelled else { return }

            if !micGranted {
                micGranted = await AVAudioApplication.requestRecordPermission()
            }
            guard !Task.isCancelled else { return }
            guard micGranted else {
                micCheckPassed = false
                micCheckStatus = "Microphone permission denied. Grant access first."
                return
            }

            let elevenLabsKey = appState.setupBundle?.elevenLabsKey
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

            if !elevenLabsKey.isEmpty {
                await runLiveSTTandTTSMicCheck(apiKey: elevenLabsKey)
                return
            }

            await runFallbackHardwareOnlyMicProbe()
        }
    }

    private func runLiveSTTandTTSMicCheck(apiKey: String) async {
        isProbingMic = true
        micCheckPassed = false
        micCheckStatus = "Speak a short sentence (4 seconds)…"

        let scribe = ScribeLiveSession(apiKey: apiKey)
        let events = await scribe.makeEventStream()
        let draftBox = MicCheckDraftBox()

        let eventTask = Task {
            for await event in events {
                if Task.isCancelled { break }
                switch event {
                case .partial(let text):
                    draftBox.applyPartial(text)
                case .committed(let text):
                    draftBox.applyCommitted(text)
                default:
                    break
                }
            }
        }

        defer {
            eventTask.cancel()
        }

        do {
            try await scribe.start()
            guard !Task.isCancelled else {
                await scribe.stop()
                await appState.liveAudioSession.deactivateSession()
                isProbingMic = false
                return
            }

            try await appState.liveAudioSession.startCapture { pcm in
                Task { await scribe.sendAudio(pcm) }
            }

            try await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else {
                await appState.liveAudioSession.stopCapture()
                await scribe.stop()
                await appState.liveAudioSession.deactivateSession()
                isProbingMic = false
                return
            }

            await appState.liveAudioSession.stopCapture()
            await scribe.commit()
            try await Task.sleep(for: .milliseconds(700))
            await scribe.stop()

            guard !Task.isCancelled else {
                await appState.liveAudioSession.deactivateSession()
                isProbingMic = false
                return
            }

            let heard = draftBox.fullText
            guard !heard.isEmpty else {
                await appState.liveAudioSession.deactivateSession()
                isProbingMic = false
                micCheckPassed = false
                micCheckStatus = "Mic opened cleanly, but Scribe did not hear speech. Speak clearly and try again."
                return
            }

            micCheckStatus = "Playing back in bot voice…"
            let playbackText = "Mic check complete. I heard: \(heard)"
            let voiceId = appState.selectedBot?.voiceId ?? ""

            if !voiceId.isEmpty {
                let tts = ElevenTTSClient(apiKey: apiKey)
                do {
                    let pcmStream = try await tts.synthesizeStream(text: playbackText, voiceId: voiceId)
                    try await appState.liveAudioSession.playPCM24kStream(pcmStream)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    guard !Task.isCancelled else { throw CancellationError() }
                    await appState.audioCuePlayer.speakNarrator(playbackText)
                }
            } else {
                await appState.audioCuePlayer.speakNarrator(playbackText)
            }

            guard !Task.isCancelled else {
                await appState.liveAudioSession.deactivateSession()
                isProbingMic = false
                micCheckPassed = false
                return
            }

            await appState.liveAudioSession.deactivateSession()
            guard !Task.isCancelled else {
                isProbingMic = false
                micCheckPassed = false
                micCheckStatus = "Voice check canceled."
                return
            }
            isProbingMic = false
            micCheckPassed = true
            micCheckStatus = "Voice check passed — heard: \"\(heard)\" (nothing sent to T3)."
        } catch is CancellationError {
            await appState.liveAudioSession.stopCapture()
            await appState.liveAudioSession.stopPlayback()
            await appState.audioCuePlayer.stopNarrator()
            await scribe.stop()
            await appState.liveAudioSession.deactivateSession()
            isProbingMic = false
            micCheckPassed = false
            micCheckStatus = "Voice check canceled."
        } catch {
            await appState.liveAudioSession.stopCapture()
            await scribe.stop()
            await appState.liveAudioSession.deactivateSession()
            isProbingMic = false
            micCheckPassed = false
            micCheckStatus = "Voice check failed: \(error.localizedDescription)"
        }
    }

    private func runFallbackHardwareOnlyMicProbe() async {
        let session = AVAudioSession.sharedInstance()
        let engine = AVAudioEngine()
        let accumulator = MicProbeAccumulator()

        do {
            try session.setCategory(.playAndRecord, mode: .measurement, options: [.defaultToSpeaker])
            try session.setActive(true)

            let inputNode = engine.inputNode
            let format = inputNode.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else {
                micCheckPassed = false
                micCheckStatus = "No active audio input format detected."
                try? session.setActive(false, options: .notifyOthersOnDeactivation)
                return
            }

            // Explicitly `@Sendable` so Swift 6 never binds the Core Audio realtime tap to `@MainActor`.
            let tapBlock: AVAudioNodeTapBlock = { @Sendable buffer, _ in
                accumulator.record(buffer: buffer)
            }
            inputNode.installTap(onBus: 0, bufferSize: 1024, format: format, block: tapBlock)
            engine.prepare()
            try engine.start()
            activeAudioEngine = engine
            isProbingMic = true
            micCheckPassed = false
            micCheckStatus = "Speak normally — checking mic input…"

            try await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else {
                tearDownAudioEngine(engine)
                isProbingMic = false
                micCheckPassed = false
                micCheckStatus = "Microphone check canceled."
                return
            }

            tearDownAudioEngine(engine)
            let result = accumulator.snapshot()
            isProbingMic = false

            if result.samples == 0 {
                micCheckPassed = false
                micCheckStatus = "Audio engine started, but no microphone samples arrived."
            } else if result.peak > 0.002 {
                let db = Int((20 * log10(max(result.peak, 0.00001))).rounded())
                micCheckPassed = true
                micCheckStatus = "Microphone audio verified (peak \(db) dBFS). Add an ElevenLabs API key in your setup bundle to test live STT and bot voice playback."
            } else {
                micCheckPassed = false
                micCheckStatus = "Microphone opened (\(result.samples) samples) but only silence was captured. Speak closer to the mic and retry."
            }
        } catch is CancellationError {
            tearDownAudioEngine(engine)
            isProbingMic = false
            micCheckPassed = false
            micCheckStatus = "Microphone check canceled."
        } catch {
            tearDownAudioEngine(engine)
            isProbingMic = false
            micCheckPassed = false
            micCheckStatus = "Microphone probe failed: \(error.localizedDescription)"
        }
    }

    private func stopMicProbe() {
        // Keep `micProbeTask` reference intact so an immediate retry can `await previousTask?.value`
        // before opening a fresh audio session.
        micProbeTask?.cancel()
        if let engine = activeAudioEngine {
            tearDownAudioEngine(engine)
        }
        isProbingMic = false
    }

    private func tearDownAudioEngine(_ engine: AVAudioEngine) {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        if activeAudioEngine === engine {
            activeAudioEngine = nil
        }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}
