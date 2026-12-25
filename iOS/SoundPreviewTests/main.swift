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
