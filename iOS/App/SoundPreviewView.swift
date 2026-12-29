import AutomationMobileCore
import AVFAudio
import SwiftUI
import UIKit

struct SoundPreviewView: View {
    let appState: AppState
    @Environment(\.scenePhase) private var scenePhase
    @State private var preview: PreviewPlayer
    @State private var showCard = false
    @State private var confirmWake = false

    init(appState: AppState) {
        self.appState = appState
        _preview = State(initialValue: PreviewPlayer(session: appState.liveAudioSession))
    }

    private let sample = UrgentAlert(
        id: "preview", botId: "preview", pageId: "0123456789abcdef0123456789abcdef",
        title: "Sample alert",
        body: "This is how an urgent message looks on your phone."
    )

    private var mode: CuePreviewMode {
        CuePreviewMode(active: appState.isVoiceSessionActive,
                       listening: appState.voiceState.phase.isListeningLike && appState.voiceState.isCapturing,
                       speaking: appState.isSpeaking || appState.isReadingUrgentAlert)
    }

    var body: some View {
        List {
            if mode == .listening {
                Text("Short sounds use your current output. The mic stays on. End the session to try narration or the wake-up sound.")
            } else if mode == .unavailable {
                Text("Try short sounds while listening or after the session ends. Wait for speech to finish first.")
            }
            Section("Voice session") {
                ForEach(AudioEarcon.allCases, id: \.self) { cue in
                    playButton(.cue(cue), cue.title)
                }
                playButton(.tick, "Waiting tick")
            }
            .disabled(mode == .unavailable)

            Section {
                if showCard {
                    UrgentAlertCard(
                        alert: sample, botName: "Preview", accentColor: .blue,
                        onRespond: { _ in closeSample() }, onDismiss: closeSample
                    )
                    .listRowInsets(EdgeInsets())
                } else {
                    Button("Show Urgent Alert") { showCard = true }
                }
                playButton(.speech, "Sample alert narration")
                playButton(.wake, "Wake-up sound · Loud · 28 sec")
                    .confirmationDialog("Starts almost silent and gets loud over 15 seconds. Don’t turn up the volume.",
                                        isPresented: $confirmWake, titleVisibility: .visible) {
                        Button("Play Wake-up Sound") { if mode == .idle { preview.toggle(.wake, mode: mode) } }
                    }
            } header: {
                Text("Notifications")
            } footer: {
                Text("The sample uses the on-device narrator. It sends no notification and sets no alarm. iOS doesn’t offer a preview of your default alert tone here.")
            }
            .disabled(mode != .idle)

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
        .onChange(of: mode) { preview.stop() }
        .alert("Sound temporarily unavailable", isPresented: $preview.liveUnavailable) {
            Button("OK") {}
        } message: {
            Text("Wait for the current sound or device change to finish, then try again while listening.")
        }
        .onChange(of: scenePhase) { if scenePhase != .active { preview.stop() } }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)
            .receive(on: DispatchQueue.main)) { note in
            preview.checkRoute()
            if let reason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
               reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue {
                preview.stop()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification).receive(on: DispatchQueue.main)) { _ in
            preview.stop()
        }
    }

    private func closeSample() {
        if preview.current == .speech { preview.stop() }
        showCard = false
    }

    private func playButton(_ sound: PreviewPlayer.Sound, _ title: String) -> some View {
        let playing = preview.current == sound
        return Button {
            if sound == .wake && !playing {
                preview.stop()
                confirmWake = true
            } else {
                preview.toggle(sound, text: sample.body, mode: mode)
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
        case .micOff: "Microphone off"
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

/// Only idle previews own an output engine.
@MainActor @Observable
private final class PreviewPlayer {
    enum Sound: Equatable {
        case cue(AudioEarcon), tick, wake, speech
    }

    private(set) var current: Sound?
    var failed = false
    var liveUnavailable = false
    private var engine: AVAudioEngine?
    private var speech: Task<Void, Never>?
    private var generation = UUID()
    private let session: LiveAudioSession
    private var route: SoundPreviewRoute?

    init(session: LiveAudioSession) {
        self.session = session
    }

    func checkRoute() {
        guard let route else { return }
        if AVAudioSession.sharedInstance().category != .playback || !route.allows(LiveAudioSession.previewOutput) {
            stop()
        }
    }

    func stop() {
        guard current != nil else { return }
        let id = generation
        generation = UUID()
        current = nil
        route = nil
        speech?.cancel()
        speech = nil
        engine?.stop()
        engine = nil
        session.endPreview(id)
    }

    func toggle(_ sound: Sound, text: String = "", mode: CuePreviewMode) {
        let playing = current == sound
        stop()
        guard !playing, mode != .unavailable else { return }
        current = sound
        let id = generation
        if mode == .listening {
            let cue: ListeningCue
            switch sound {
            case .cue(let value): cue = .earcon(value)
            case .tick: cue = .tick
            case .wake, .speech: stop(); return
            }
            session.previewWhileListening(cue, id: id) { [weak self] accepted in
                guard let self, self.generation == id else { return }
                self.stop()
                self.liveUnavailable = !accepted
            }
            return
        }
        session.beginPreview(id) { [weak self, session] route in
            guard let self, self.generation == id else {
                session.endPreview(id)
                return
            }
            guard AVAudioSession.sharedInstance().category == .playback,
                  let route, route.allows(LiveAudioSession.previewOutput) else {
                self.stop()
                self.failed = true
                return
            }
            self.route = route
            self.play(sound, text: text, id: id)
        }
    }

    private func play(_ sound: Sound, text: String, id: UUID) {
        do {
            let buffer: AVAudioPCMBuffer
            switch sound {
            case .cue(let cue):
                buffer = AudioCuePlayer.buffer(for: cue)
            case .tick:
                buffer = AudioCuePlayer.softTickBuffer
            case .wake:
                guard let url = Bundle.main.url(forResource: "WakeRamp50", withExtension: "wav") else {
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
                    self?.checkRoute()
                    guard self?.generation == id else { return }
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
            checkRoute()
            guard generation == id else { return }
            node.play()
        } catch {
            stop()
            failed = true
        }
    }
}
