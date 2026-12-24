import CFvad
import Foundation

/// CPU fallback when SoundAnalysis cannot run. One instance per monitor,
/// confined to the audio analysis queue. Input is mono 16 kHz Int16 PCM.
public final class BackgroundSpeechDetector {
    private let detector: OpaquePointer
    private var samples: [Int16] = []
    private var decisions: [Bool] = []

    public init?() {
        guard let detector = fvad_new() else { return nil }
        self.detector = detector
        guard fvad_set_sample_rate(detector, 16000) == 0,
              fvad_set_mode(detector, 2) == 0 else { return nil }
    }

    deinit { fvad_free(detector) }

    /// Fraction of voiced 20 ms frames over 300 ms, ending at the last complete frame.
    public func process(_ pcm: Data, endingAt end: Date) -> BargeInEvent? {
        guard pcm.count.isMultiple(of: 2) else { return nil }
        pcm.withUnsafeBytes { bytes in
            for offset in stride(from: 0, to: bytes.count, by: 2) {
                samples.append(bytes.loadUnaligned(fromByteOffset: offset, as: Int16.self))
            }
        }
        while samples.count >= 320 {
            let voice = samples.withUnsafeBufferPointer { fvad_process(detector, $0.baseAddress, 320) }
            samples.removeFirst(320)
            decisions.append(voice == 1)
            if decisions.count > 15 { decisions.removeFirst() }
        }
        guard decisions.count == 15 else { return nil }
        let frameEnd = end.addingTimeInterval(-Double(samples.count) / 16000)
        return .speechClassification(confidence: Double(decisions.filter { $0 }.count) / 15,
                                     start: frameEnd.addingTimeInterval(-0.30), end: frameEnd)
    }
}
