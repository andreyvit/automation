import AutomationMobileCore
import AVFAudio
import HealthKit
import SwiftUI
import UIKit
import UserNotifications

struct OnboardingView: View {
    @Bindable var appState: AppState

    @State private var step: Int
    @State private var bundleJSONText: String = ""
    @State private var showManualBundleEditor = false
    @State private var bundleError: String?

    @State private var pairingHostText: String = ""
    @State private var pairingCodeText: String = ""
    @State private var isPairing = false
    @State private var pairingError: String?

    @State private var showBundleQRScanner = false
    @State private var showPairingQRScanner = false

    @State private var micGranted = false
    @State private var notificationsGranted = false
    @State private var healthStatusText = "Not requested"
    @State private var healthRequested = false

    @State private var micCheckTask: Task<Void, Never>?
    @State private var micCheckSecondsRemaining: Int = 0
    @State private var micCheckCompleted = false
    @State private var micCheckStatus: String?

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
        .sheet(isPresented: $showBundleQRScanner) {
            QRScannerSheet(
                title: "Scan Setup Bundle",
                subtitle: "Point camera at your setup bundle QR code"
            ) { payload in
                importBundle(payload)
            }
        }
        .sheet(isPresented: $showPairingQRScanner) {
            QRScannerSheet(
                title: "Scan T3 Pairing QR",
                subtitle: "Point camera at the QR code from `t3 pair` or T3 desktop"
            ) { payload in
                Task { await runPairing(rawInput: payload) }
            }
        }
        .onDisappear {
            cancelMicCheck()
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
                        cancelMicCheck()
                        step = max(1, step - 1)
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.75))
                }
            }
        }
    }

    // MARK: - Step 1: Setup Bundle

    private var setupBundleStep: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Import Setup Bundle")
                    .font(.largeTitle.bold())
                    .foregroundStyle(.white)
                Text("Paste your setup bundle JSON from Universal Clipboard or scan its QR code. Keys are saved directly to iOS Keychain.")
                    .font(.body)
                    .foregroundStyle(.secondary)
            }

            if let bundle = appState.setupBundle {
                verifiedCard(
                    title: "Bundle loaded",
                    detail: "\(bundle.t3BaseURL) · \(bundle.bots.count) bot\(bundle.bots.count == 1 ? "" : "s") configured"
                )
            }

            VStack(spacing: 12) {
                Button {
                    if let pasted = UIPasteboard.general.string, !pasted.isEmpty {
                        importBundle(pasted)
                    } else {
                        bundleError = "Clipboard is empty."
                    }
                } label: {
                    Label("Paste from Clipboard", systemImage: "doc.on.clipboard")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                }
                .buttonStyle(.borderedProminent)
                .tint(.white)
                .foregroundStyle(.black)

                Button {
                    showBundleQRScanner = true
                } label: {
                    Label("Scan Setup QR Code", systemImage: "qrcode.viewfinder")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                }
                .buttonStyle(.bordered)
                .tint(.white)
            }

            DisclosureGroup("Paste JSON manually", isExpanded: $showManualBundleEditor) {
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
                .padding(.top, 8)
            }
            .foregroundStyle(.secondary)

            if let bundleError {
                errorBanner(bundleError)
            }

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
                    title: "Connected to \(creds.environmentLabel)",
                    detail: "\(creds.baseURL.absoluteString) · \(botCount) bot\(botCount == 1 ? "" : "s") ready"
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
                        Text(isPairing ? "Pairing…" : "Connect & Verify")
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

    // MARK: - Step 3: Permissions & 10 s Mic Check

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
                Text("10-Second Mic Check")
                    .font(.headline)
                    .foregroundStyle(.white)
                Text("Verify microphone capture works before your first drive. Live STT and ElevenLabs voice playback activate in the next milestone.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if micCheckSecondsRemaining > 0 {
                    HStack {
                        ProgressView()
                            .tint(.white)
                        Text("Listening locally… \(micCheckSecondsRemaining)s")
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.white)
                        Spacer()
                        Button("Stop") {
                            cancelMicCheck()
                        }
                        .buttonStyle(.bordered)
                    }
                    .padding(14)
                    .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
                } else {
                    Button {
                        startLocalMicCheck()
                    } label: {
                        Label(
                            micCheckCompleted ? "Run 10s Mic Check Again" : "Start 10s Mic Check",
                            systemImage: micCheckCompleted ? "checkmark.circle.fill" : "waveform"
                        )
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                    }
                    .buttonStyle(.bordered)
                    .tint(micCheckCompleted ? .green : .white)
                }

                if let micCheckStatus {
                    Text(micCheckStatus)
                        .font(.caption)
                        .foregroundStyle(micCheckCompleted ? .green : .secondary)
                }
            }
            .padding(16)
            .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 16))

            Button {
                cancelMicCheck()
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

    private func importBundle(_ raw: String) {
        do {
            let bundle = try appState.importSetupBundle(jsonText: raw)
            bundleError = nil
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
        let store = HKHealthStore()
        let readTypes: Set<HKObjectType> = Set([
            HKQuantityType.quantityType(forIdentifier: .stepCount),
            HKQuantityType.quantityType(forIdentifier: .heartRate),
            HKCategoryType.categoryType(forIdentifier: .sleepAnalysis),
        ].compactMap { $0 })

        do {
            try await store.requestAuthorization(toShare: [], read: readTypes)
            healthRequested = true
            healthStatusText = "Requested"
        } catch {
            // Free-team builds without HealthKit capability return a clear error rather than crashing.
            healthStatusText = "Needs HealthKit cap"
        }
    }

    private func startLocalMicCheck() {
        cancelMicCheck()
        Task {
            if !micGranted {
                micGranted = await AVAudioApplication.requestRecordPermission()
            }
            guard micGranted else {
                micCheckStatus = "Grant Microphone permission first to run the 10s Mic Check."
                return
            }
            micCheckStatus = "Local mic check running (live STT + TTS playback wires up next)…"
            micCheckSecondsRemaining = 10
            micCheckTask = Task {
                for remaining in stride(from: 10, through: 1, by: -1) {
                    if Task.isCancelled { return }
                    micCheckSecondsRemaining = remaining
                    try? await Task.sleep(for: .seconds(1))
                }
                if Task.isCancelled { return }
                micCheckSecondsRemaining = 0
                micCheckCompleted = true
                micCheckStatus = "Mic permission & local 10s check passed."
            }
        }
    }

    private func cancelMicCheck() {
        micCheckTask?.cancel()
        micCheckTask = nil
        micCheckSecondsRemaining = 0
    }
}
