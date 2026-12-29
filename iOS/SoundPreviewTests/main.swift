import AutomationMobileCore
import AVFAudio
import CryptoKit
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
let wakeURL = URL(fileURLWithPath: "iOS/App/WakeRamp50.wav")
let selected = SHA256.hash(data: try Data(contentsOf: wakeURL)).map { String(format: "%02x", $0) }.joined()
precondition(selected == "9ab5158d4fc93da2963dbad1707c27924c696d996599c63172a79c8fcdff45ea")
let wake = try AVAudioFile(forReading: wakeURL,
                           commonFormat: .pcmFormatInt16, interleaved: true)
let rate = 22_050
precondition(wake.processingFormat.sampleRate == Double(rate) && wake.processingFormat.channelCount == 1)
precondition(wake.length == 28 * rate)
let pcm = AVAudioPCMBuffer(pcmFormat: wake.processingFormat, frameCapacity: 8192)!
var samples = [Int16]()
while samples.count < wake.length {
    try wake.read(into: pcm)
    precondition(pcm.frameLength > 0, "Unexpected end of wake sound")
    samples.append(contentsOf: UnsafeBufferPointer(start: pcm.int16ChannelData![0], count: Int(pcm.frameLength)))
}
let ramp = 15 * rate
// The 13-second full-level tail includes two extra repeats of the original two-second chime.
let tail = samples[ramp...].withUnsafeBytes { Data($0) }
let digest = SHA256.hash(data: tail).map { String(format: "%02x", $0) }.joined()
precondition(digest == "1d579cb5f00573f3f3cf0f0289a2093ce796b11ae3cd44496c427261d4fdea25")
for frame in 0..<ramp {
    let reference = samples[16 * rate + frame % (2 * rate)]
    let gainDB = -50 + 50 * Double(frame) / Double(ramp)
    let expected = Double(reference) * pow(10, gainDB / 20)
    precondition(abs(Double(samples[frame]) - expected) <= 0.500001, "Wrong gain at frame \(frame)")
}
print("Verified \(waveforms.count) distinct cues, 15-second wake ramp from -50 dB and 13-second full-level tail")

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
