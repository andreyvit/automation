import AutomationMobileCore
import AVFAudio
import SwiftUI
import UIKit

struct SoundPreviewView: View {
    let appState: AppState
    @Environment(\.scenePhase) private var scenePhase
    @State private var preview = PreviewPlayer()
    @State private var showCard = false
    @State private var confirmWake = false

    private let sample = UrgentAlert(
        id: "preview", botId: "preview", title: "Sample alert",
        body: "This is how an urgent message looks on your phone."
    )

    private var busy: Bool {
        appState.isVoiceSessionActive || appState.isSpeaking || appState.isReadingUrgentAlert
    }

    var body: some View {
        List {
            if busy {
                Text("End the voice session to preview sounds.")
            }
            Section("Voice session") {
                ForEach(AudioEarcon.allCases, id: \.self) { cue in
                    playButton(.cue(cue), cue.title)
                }
                playButton(.tick, "Waiting tick")
            }
            .disabled(busy)

            Section {
                if showCard {
                    UrgentAlertCard(
                        alert: sample, botName: "Preview", accentColor: .blue,
                        isReadingAloud: preview.current == .speech,
                        onReadAloud: { preview.toggle(.speech, text: sample.body) },
                        onDismiss: {
                            preview.stop()
                            showCard = false
                        }
                    )
                    .listRowInsets(EdgeInsets())
                } else {
                    Button("Show Urgent Alert") { showCard = true }
                }
                playButton(.wake, "Wake-up sound · Loud · 24 sec")
                    .confirmationDialog("This sound can be loud. Check your volume first.",
                                        isPresented: $confirmWake, titleVisibility: .visible) {
                        Button("Play Wake-up Sound") { if !busy { preview.toggle(.wake) } }
                    }
            } header: {
                Text("Notifications")
            } footer: {
                Text("The sample uses the on-device narrator. It sends no notification and sets no alarm. iOS doesn’t offer a preview of your default alert tone here.")
            }
            .disabled(busy)

            Section("Haptics") {
                Button("Selection · Change agent") { UISelectionFeedbackGenerator().selectionChanged() }
                Button("Medium impact · Tap microphone") { UIImpactFeedbackGenerator(style: .medium).impactOccurred() }
                Button("Success · Session stopped") { UINotificationFeedbackGenerator().notificationOccurred(.success) }
            }
        }
        .navigationTitle("Sounds & Haptics")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if preview.current != nil {
                Button("Stop", systemImage: "stop.fill") { preview.stop() }
            }
        }
        .alert("Couldn’t play preview", isPresented: $preview.failed) {
            Button("OK") {}
        }
        .onDisappear { preview.stop() }
        .onChange(of: busy) { if busy { preview.stop() } }
        .onChange(of: scenePhase) { if scenePhase != .active { preview.stop() } }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)) { note in
            if let reason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
               reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue {
                preview.stop()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) { _ in
            preview.stop()
        }
    }

    private func playButton(_ sound: PreviewPlayer.Sound, _ title: String) -> some View {
        let playing = preview.current == sound
        return Button {
            if sound == .wake && !playing {
                preview.stop()
                confirmWake = true
            } else {
                preview.toggle(sound)
            }
        } label: {
            Label(title, systemImage: playing ? "stop.circle.fill" : "play.circle.fill")
                .foregroundStyle(playing ? Color.red : Color.accentColor)
        }
        .accessibilityLabel("\(playing ? "Stop" : "Play") \(title)")
    }
}

private extension AudioEarcon {
    var title: String {
        switch self {
        case .ready: "Ready to listen"
        case .routeChanged: "Audio device changed"
        case .sent: "Message sent"
        case .replyWaiting: "Reply waiting"
        case .otherChatReply: "Reply in another chat"
        case .preSpeechBeep: "Before speaking"
        case .stopCountdown: "Stop countdown"
        case .sessionStopped: "Session stopped"
        case .error: "Error"
        }
    }
}

/// Output only. Never reconfigure the shared audio session or touch the live engine.
@MainActor @Observable
private final class PreviewPlayer {
    enum Sound: Equatable {
        case cue(AudioEarcon), tick, wake, speech
    }

    private(set) var current: Sound?
    var failed = false
    private var engine: AVAudioEngine?
    private var speech: Task<Void, Never>?
    private var generation = UUID()

    func stop() {
        generation = UUID()
        current = nil
        speech?.cancel()
        speech = nil
        engine?.stop()
        engine = nil
    }

    func toggle(_ sound: Sound, text: String = "") {
        let playing = current == sound
        stop()
        guard !playing else { return }
        current = sound
        let id = generation
        do {
            let buffer: AVAudioPCMBuffer
            switch sound {
            case .cue(let cue):
                buffer = AudioCuePlayer.buffer(for: cue)
            case .tick:
                buffer = AudioCuePlayer.softTickBuffer
            case .wake:
                guard let url = Bundle.main.url(forResource: "Wake", withExtension: "wav") else {
                    throw CocoaError(.fileNoSuchFile)
                }
                let file = try AVAudioFile(forReading: url)
                guard let audio = AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                                   frameCapacity: AVAudioFrameCount(file.length)) else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                try file.read(into: audio)
                buffer = audio
            case .speech:
                speech = Task { [weak self] in
                    await OnDeviceNarrator().speak(text)
                    if self?.generation == id { self?.stop() }
                }
                return
            }

            let engine = AVAudioEngine()
            self.engine = engine
            let node = AVAudioPlayerNode()
            engine.attach(node)
            engine.connect(node, to: engine.mainMixerNode, format: buffer.format)
            try engine.start()
            node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                Task { @MainActor in
                    if self?.generation == id { self?.stop() }
                }
            }
            node.play()
        } catch {
            stop()
            failed = true
        }
    }
}
