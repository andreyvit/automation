import AutomationMobileCore

/// Keep an accessory selected before activation, including a headset changing Bluetooth profiles.
/// Once playback starts, don't follow an accessory back onto the phone.
struct SoundPreviewRoute {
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
