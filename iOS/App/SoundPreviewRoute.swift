import AutomationMobileCore
import AVFAudio

enum ListeningCue: Sendable {
    case earcon(AudioEarcon), tick

    var buffer: AVAudioPCMBuffer {
        switch self {
        case .earcon(let cue): AudioCuePlayer.buffer(for: cue)
        case .tick: AudioCuePlayer.softTickBuffer
        }
    }
}

enum CuePreviewMode: Equatable {
    case idle, listening, unavailable

    init(active: Bool, listening: Bool, speaking: Bool) {
        if speaking { self = .unavailable }
        else if !active { self = .idle }
        else { self = listening ? .listening : .unavailable }
    }
}

/// Keep an accessory selected before activation, including a headset changing Bluetooth profiles.
/// Once playback starts, don't follow an accessory back onto the phone.
struct SoundPreviewRoute {
    static func stableForListening(observed: AudioRouteChoice?, actual: AudioRouteChoice) -> Bool {
        guard let observed, actual.mic != nil, actual.output.kind != .builtInReceiver else { return false }
        return observed.matches(actual)
    }

    private let output: AudioPortDescriptor

    init?(before: AudioPortDescriptor?, active: AudioPortDescriptor?) {
        guard let active, active.kind != .builtInReceiver else { return nil }
        if let before, ![.builtInSpeaker, .builtInReceiver].contains(before.kind),
           !before.matchesOutput(active) { return nil }
        output = active
    }

    func allows(_ current: AudioPortDescriptor?) -> Bool {
        guard let current, current.kind != .builtInReceiver else { return false }
        return output.matchesOutput(current)
    }
}
