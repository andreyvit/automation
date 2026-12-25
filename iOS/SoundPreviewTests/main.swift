import AutomationMobileCore
import AVFAudio
import Foundation

// Compile the app's actual synthesis code without opening any audio device.
final class LiveAudioSession: Sendable {
    func playEarconBuffer(_ buffer: AVAudioPCMBuffer) async { fatalError("Unexpected playback") }
}

var waveforms = Set<[Float]>()
for buffer in AudioEarcon.allCases.map(AudioCuePlayer.buffer(for:)) + [AudioCuePlayer.softTickBuffer] {
    precondition(buffer.format.channelCount == 1 && buffer.format.sampleRate == 24_000)
    precondition((960...6000).contains(buffer.frameLength))
    let samples = Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
    precondition(samples.first == 0 && samples.last == 0)
    precondition(samples.allSatisfy { $0.isFinite && abs($0) <= 0.25 })
    precondition(samples.contains { abs($0) > 0.08 })
    precondition(waveforms.insert(samples).inserted, "Duplicate sound")
}
let route = AudioCuePlayer.buffer(for: .routeChanged)
precondition(route.frameLength == 4440)
let wake = try AVAudioFile(forReading: URL(fileURLWithPath: "iOS/App/Wake.wav"))
precondition(Double(wake.length) / wake.processingFormat.sampleRate == 24)
print("Verified \(waveforms.count) distinct cues and the 24-second wake sound")

func port(_ kind: AudioPortKind, name: String = "Headset") -> AudioPortDescriptor {
    .init(uid: kind.rawValue, name: name, kind: kind)
}
let receiver = port(.builtInReceiver)
let speaker = port(.builtInSpeaker)
precondition(SoundPreviewRoute(before: receiver, active: speaker)?.allows(speaker) == true)
precondition(SoundPreviewRoute(before: nil, active: receiver) == nil)
precondition(SoundPreviewRoute(before: speaker, active: nil) == nil)
for kind: AudioPortKind in [.headphones, .bluetoothA2DP, .bluetoothHFP, .bluetoothLE, .usbAudio, .carAudio, .other] {
    let device = port(kind)
    precondition(SoundPreviewRoute(before: device, active: speaker) == nil)
    let preview = SoundPreviewRoute(before: device, active: device)!
    precondition(preview.allows(device) && !preview.allows(speaker) && !preview.allows(nil))
}
let airPods = SoundPreviewRoute(before: port(.bluetoothHFP), active: port(.bluetoothA2DP))
precondition(airPods?.allows(port(.bluetoothA2DP)) == true)
precondition(SoundPreviewRoute(before: port(.bluetoothHFP), active: port(.bluetoothA2DP, name: "Other")) == nil)
print("Verified preview speaker selection, accessory retention and disconnect safety")

precondition(CuePreviewMode(active: false, listening: false, speaking: false) == .idle)
precondition(CuePreviewMode(active: true, listening: true, speaking: false) == .listening)
precondition(CuePreviewMode(active: true, listening: false, speaking: false) == .unavailable)
for active in [false, true] {
    precondition(CuePreviewMode(active: active, listening: true, speaking: true) == .unavailable)
}
let usb = port(.usbAudio)
let live = AudioRouteChoice(mic: usb, output: speaker)
let privateRoute = AudioRouteChoice(mic: usb, output: port(.headphones))
precondition(SoundPreviewRoute.stableForListening(observed: live, actual: live))
precondition(SoundPreviewRoute.stableForListening(observed: privateRoute, actual: privateRoute))
precondition(!SoundPreviewRoute.stableForListening(observed: privateRoute, actual: live))
precondition(!SoundPreviewRoute.stableForListening(observed: nil, actual: live))
precondition(!SoundPreviewRoute.stableForListening(observed: live, actual: .init(mic: nil, output: speaker)))
precondition(!SoundPreviewRoute.stableForListening(observed: live, actual: .init(mic: port(.builtInMic), output: speaker)))
let quiet = AudioRouteChoice(mic: usb, output: receiver)
precondition(!SoundPreviewRoute.stableForListening(observed: quiet, actual: quiet))
for cue in AudioEarcon.allCases {
    precondition(ListeningCue.earcon(cue).buffer === AudioCuePlayer.buffer(for: cue))
}
precondition(ListeningCue.tick.buffer === AudioCuePlayer.softTickBuffer)
print("Verified live preview modes, stable USB and private routes, and identical short cues")
