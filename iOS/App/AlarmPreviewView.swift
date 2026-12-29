import AlarmKit
import SwiftUI

@MainActor
enum WakeAlarmPermission {
    private static let offeredKey = "mobile.wakeAlarmPermissionOffered"

    static func markOffered() {
        UserDefaults.standard.set(true, forKey: offeredKey)
    }

    // Existing installations have already passed the onboarding permissions screen.
    static func offerAtLaunch() async {
        guard !UserDefaults.standard.bool(forKey: offeredKey),
              AlarmManager.shared.authorizationState == .notDetermined else { return }
        markOffered()
        // Settings and the local test still offer a manual retry if the request fails.
        _ = try? await AlarmManager.shared.requestAuthorization()
    }
}

struct WakeAlarmPermissionRow: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var state = AlarmManager.shared.authorizationState
    @State private var requesting = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label("Wake-up Alarms", systemImage: "alarm.fill")
                Spacer()
                switch state {
                case .authorized:
                    Text("Allowed").foregroundStyle(.green)
                case .denied:
                    Link("Open Settings", destination: URL(string: UIApplication.openSettingsURLString)!)
                case .notDetermined:
                    Button("Enable") {
                        requesting = true
                        error = nil
                        Task {
                            defer { requesting = false }
                            do { state = try await AlarmManager.shared.requestAuthorization() }
                            catch { self.error = error.localizedDescription }
                        }
                    }
                    .disabled(requesting)
                @unknown default:
                    Text("Unavailable")
                }
            }
            Text(state == .denied
                 ? "Allow Alarms for Automation in iPhone Settings. Voice and chat work without alarms."
                 : "Optional. Emergency alarms can ring through Silent Mode and Focus.")
                .font(.caption).foregroundStyle(.secondary)
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
        }
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            state = AlarmManager.shared.authorizationState
            for await update in AlarmManager.shared.authorizationUpdates {
                guard !Task.isCancelled else { return }
                state = update
            }
        }
    }
}

struct AlarmPreviewView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.scenePhase) private var scenePhase
    @State private var test = WakeAlarmTest()

    var body: some View {
        Form {
            Section {
                Label("This alarm starts almost silent and gets loud over 15 seconds, even in Silent Mode or Focus. Don’t turn up the volume.", systemImage: "speaker.wave.3.fill")
                    .foregroundStyle(.orange)
                Text("This iPhone will ring once. The test uses AlarmKit locally. It won’t send or acknowledge a page.")
            }

            Section {
                if let alarm = test.alarm {
                    if alarm.state == .alerting {
                        Text("Test alarm ringing")
                    } else if case .fixed(let date) = alarm.schedule {
                        Text("Lock your iPhone now to see the test on the Lock Screen.")
                        LabeledContent("Alarm time", value: date.formatted(date: .omitted, time: .standard))
                    }
                    Button(alarm.state == .alerting ? "Stop Test Alarm" : "Cancel Test Alarm", role: .destructive) {
                        test.cancel()
                    }
                } else if test.denied {
                    Text("Allow Alarms for Automation in iPhone Settings to run the test.")
                    Link("Open Settings", destination: URL(string: UIApplication.openSettingsURLString)!)
                } else if test.loaded || test.needsPermission {
                    Button("Ring Test Alarm in 15 Seconds") {
                        Task { await test.start(appState: appState) }
                    }
                    .disabled(test.busy || appState.isVoiceSessionActive)
                    if appState.isVoiceSessionActive {
                        Text("End the voice session to test the alarm.")
                    }
                } else {
                    Button("Check Test Alarm") { test.refresh() }
                }
                if test.busy { ProgressView("Setting up test…") }
                if let error = test.error { Text(error).foregroundStyle(.red) }
            } footer: {
                Text("If iOS asks for permission, the 15 seconds start when you allow alarms. Return here to cancel.")
            }
        }
        .navigationTitle("Test Wake-up Alarm")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            test.refresh()
            for await _ in AlarmManager.shared.alarmUpdates {
                guard !Task.isCancelled else { return }
                test.refresh()
            }
        }
    }
}

private struct TestWakeMetadata: AlarmMetadata {}

@MainActor @Observable
private final class WakeAlarmTest {
    // AlarmKit keeps the one-shot alarm across launches. Only manage this ID.
    private let id = UUID(uuidString: "23352869-3F15-4E77-B51D-F54E0A4044D5")!
    var alarm: Alarm?
    var loaded = false
    var denied = false
    var needsPermission = false
    var busy = false
    var error: String?

    func refresh() {
        denied = AlarmManager.shared.authorizationState == .denied
        needsPermission = AlarmManager.shared.authorizationState == .notDetermined
        do {
            alarm = try AlarmManager.shared.alarms.first { $0.id == id }
            loaded = true
            error = nil
        } catch {
            loaded = false
            self.error = "Couldn’t check the test alarm. \(error.localizedDescription)"
        }
    }

    func start(appState: AppState) async {
        guard !busy, !appState.isVoiceSessionActive else { return }
        busy = true
        defer { busy = false }
        do {
            if AlarmManager.shared.authorizationState == .notDetermined {
                _ = try await AlarmManager.shared.requestAuthorization()
            }
            refresh()
            guard !appState.isVoiceSessionActive, AlarmManager.shared.authorizationState == .authorized,
                  loaded, alarm == nil else { return }
            let alert: AlarmPresentation.Alert
            if #available(iOS 26.1, *) {
                alert = .init(title: "Wake-up test")
            } else {
                alert = .init(title: "Wake-up test", stopButton:
                    .init(text: "I’m awake", textColor: .white, systemImageName: "checkmark"))
            }
            let attributes = AlarmAttributes(presentation: .init(alert: alert), metadata: TestWakeMetadata(), tintColor: .orange)
            alarm = try await AlarmManager.shared.schedule(id: id, configuration: .wakeAlarm(
                after: 15, attributes: attributes))
            refresh()
        } catch {
            refresh()
            self.error = "Couldn’t set the test alarm. \(error.localizedDescription)"
        }
    }

    func cancel() {
        do {
            if alarm?.state == .alerting {
                try AlarmManager.shared.stop(id: id)
            } else {
                try AlarmManager.shared.cancel(id: id)
            }
            refresh()
        } catch {
            refresh()
            if alarm != nil { self.error = "Couldn’t stop the test alarm. \(error.localizedDescription)" }
        }
    }
}
