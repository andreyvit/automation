import AutomationMobileCore
import AVFAudio
import Foundation

/// Plays short PCM cues and wraps on-device `AVSpeechSynthesizer` for narrator lines.
final class AudioCuePlayer: AudioCueSink, @unchecked Sendable {
    private static let sampleRate: Double = 24_000
    private static let format = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: sampleRate,
        channels: 1,
        interleaved: false
    )!

    private let audioSession: LiveAudioSession
    private let narrator: OnDeviceNarrator

    @MainActor
    init(audioSession: LiveAudioSession) {
        self.audioSession = audioSession
        self.narrator = OnDeviceNarrator()
    }

    func playEarcon(_ earcon: AudioEarcon) async {
        await audioSession.playEarconBuffer(Self.buffer(for: earcon))
    }

    func playSoftTick() async {
        await audioSession.playEarconBuffer(Self.softTickBuffer)
    }

    // Fully synthesize each buffer before publishing it. Playback only reads its samples.
    private final class Sounds: @unchecked Sendable {
        let cues = Dictionary(uniqueKeysWithValues: AudioEarcon.allCases.map { ($0, synthesize($0)) })
        let tick = synthesizeSingleTone(frequency: 440, duration: 0.045, amplitude: 0.10)
    }

    private static let sounds = Sounds()
    static var softTickBuffer: AVAudioPCMBuffer { sounds.tick }

    static func buffer(for earcon: AudioEarcon) -> AVAudioPCMBuffer {
        sounds.cues[earcon]!
    }

    private static func synthesize(_ earcon: AudioEarcon) -> AVAudioPCMBuffer {
        switch earcon {
        case .routeChanged:
            synthesizeRouteChange()
        case .stopCountdown:
            synthesizeSingleTone(frequency: 830, duration: 0.070, amplitude: 0.18)
        case .sessionStopped:
            synthesizeTwoTone(freq1: 660, duration1: 0.08, freq2: 330, duration2: 0.13, amplitude: 0.21)
        case .replyWaiting:
            synthesizeTwoTone(freq1: 988, duration1: 0.045, freq2: 740, duration2: 0.065, amplitude: 0.14)
        case .otherChatReply:
            synthesizeOtherChatReply()
        case .micOff:
            synthesizeTwoTone(freq1: 659.25, duration1: 0.075, freq2: 523.25, duration2: 0.095, amplitude: 0.22)
        case .ready:
            synthesizeTwoTone(freq1: 523.25, duration1: 0.075, freq2: 659.25, duration2: 0.095, amplitude: 0.22)
        case .sent:
            synthesizeTwoTone(freq1: 659.25, duration1: 0.055, freq2: 880, duration2: 0.065, amplitude: 0.20)
        case .preSpeechBeep:
            synthesizeSingleTone(frequency: 587.33, duration: 0.090, amplitude: 0.22)
        case .error:
            synthesizeTwoTone(freq1: 329.63, duration1: 0.105, freq2: 246.94, duration2: 0.125, amplitude: 0.24)
        }
    }

    func speakNarrator(_ text: String) async {
        await narrator.speak(text)
    }

    func speakNarrator(_ text: String, onStart: @escaping @Sendable () async -> Void) async {
        await narrator.speak(text, onStart: onStart)
    }

    func stopNarrator() async {
        await narrator.stop()
    }

    // MARK: - Pure PCM Earcon Synthesis

    /// A mic switch clicks open, followed by a short, rising hint of feedback.
    private static func synthesizeRouteChange() -> AVAudioPCMBuffer {
        let frames = Int(0.185 * sampleRate)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))!
        buffer.frameLength = AVAudioFrameCount(frames)
        let samples = buffer.floatChannelData![0]
        for i in 0..<frames {
            let t = Double(i) / sampleRate
            let click = 0.09 * sin(2 * .pi * 2180 * t) * exp(-t / 0.005)
            let thump = 0.17 * sin(2 * .pi * 275 * t) * exp(-t / 0.019)
            let u = max(0, t - 0.026)
            let phase = 2 * Double.pi * (1130 * u - 23 * (1 - exp(-u / 0.036)))
            let ring = 0.15 * sin(phase) * (1 - exp(-u / 0.012)) * exp(-u / 0.059)
            samples[i] = Float(click + thump + ring) * envelope(index: i, total: frames, ramp: 48)
        }
        return buffer
    }

    /// A soft, hollow knock. The pitch settles quickly and the upper resonance fades first.
    private static func synthesizeOtherChatReply() -> AVAudioPCMBuffer {
        let frames = Int(0.130 * sampleRate)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))!
        buffer.frameLength = AVAudioFrameCount(frames)
        let samples = buffer.floatChannelData![0]
        let ramp = Int(0.004 * sampleRate)
        for i in 0..<frames {
            let t = Double(i) / sampleRate
            let phase = 2 * Double.pi * (720 * t + 4 * (1 - exp(-t / 0.010)))
            let body = 0.135 * sin(phase) * exp(-t / 0.038)
            let tap = 0.040 * sin(2.37 * phase) * exp(-t / 0.014)
            samples[i] = Float(body + tap) * envelope(index: i, total: frames, ramp: ramp)
        }
        return buffer
    }

    private static func synthesizeSingleTone(
        frequency: Double,
        duration: Double,
        amplitude: Float
    ) -> AVAudioPCMBuffer {
        let totalFrames = max(1, Int((duration * sampleRate).rounded()))
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(totalFrames))!
        buffer.frameLength = AVAudioFrameCount(totalFrames)
        let samples = buffer.floatChannelData![0]

        let rampFrames = min(totalFrames / 4, Int(0.012 * sampleRate))
        for i in 0..<totalFrames {
            let t = Double(i) / sampleRate
            let env = envelope(index: i, total: totalFrames, ramp: rampFrames)
            samples[i] = Float(sin(2.0 * .pi * frequency * t)) * amplitude * env
        }
        return buffer
    }

    private static func synthesizeTwoTone(
        freq1: Double,
        duration1: Double,
        freq2: Double,
        duration2: Double,
        amplitude: Float
    ) -> AVAudioPCMBuffer {
        let frames1 = max(1, Int((duration1 * sampleRate).rounded()))
        let frames2 = max(1, Int((duration2 * sampleRate).rounded()))
        let totalFrames = frames1 + frames2
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(totalFrames))!
        buffer.frameLength = AVAudioFrameCount(totalFrames)
        let samples = buffer.floatChannelData![0]

        let ramp1 = min(frames1 / 4, Int(0.010 * sampleRate))
        for i in 0..<frames1 {
            let t = Double(i) / sampleRate
            let env = envelope(index: i, total: frames1, ramp: ramp1)
            samples[i] = Float(sin(2.0 * .pi * freq1 * t)) * amplitude * env
        }

        let ramp2 = min(frames2 / 4, Int(0.010 * sampleRate))
        for i in 0..<frames2 {
            let t = Double(i) / sampleRate
            let env = envelope(index: i, total: frames2, ramp: ramp2)
            samples[frames1 + i] = Float(sin(2.0 * .pi * freq2 * t)) * amplitude * env
        }
        return buffer
    }

    private static func envelope(index: Int, total: Int, ramp: Int) -> Float {
        guard ramp > 0 else { return 1.0 }
        if index < ramp {
            let phase = Double(index) / Double(ramp)
            return Float(0.5 - 0.5 * cos(.pi * phase))
        }
        let tail = total - 1 - index
        if tail < ramp {
            let phase = Double(tail) / Double(ramp)
            return Float(0.5 - 0.5 * cos(.pi * phase))
        }
        return 1.0
    }
}

/// Neutral on-device `AVSpeechSynthesizer` narrator for status lines and ElevenLabs TTS fallback.
/// Continuations are keyed by `ObjectIdentifier(utterance)` so a delayed delegate callback from
/// an earlier cancelled utterance can never prematurely resume a newer utterance.
@MainActor
final class OnDeviceNarrator: NSObject, AVSpeechSynthesizerDelegate {
    private let synthesizer = AVSpeechSynthesizer()
    private var starts: [ObjectIdentifier: @Sendable () async -> Void] = [:]
    private var continuationsByUtterance: [ObjectIdentifier: CheckedContinuation<Void, Never>] = [:]

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    func speak(_ text: String, onStart: (@Sendable () async -> Void)? = nil) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !Task.isCancelled else { return }

        stopImmediate()

        let utterance = AVSpeechUtterance(string: trimmed)
        utterance.voice = AVSpeechSynthesisVoice(language: "en-US")
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate * 1.05
        let utteranceID = ObjectIdentifier(utterance)

        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if Task.isCancelled {
                    continuation.resume()
                    return
                }
                continuationsByUtterance[utteranceID] = continuation
                starts[utteranceID] = onStart
                synthesizer.speak(utterance)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelUtterance(id: utteranceID)
            }
        }
    }

    func stop() async {
        stopImmediate()
    }

    private func cancelUtterance(id: ObjectIdentifier) {
        starts[id] = nil
        if let cont = continuationsByUtterance.removeValue(forKey: id) {
            if synthesizer.isSpeaking {
                synthesizer.stopSpeaking(at: .immediate)
            }
            cont.resume()
        }
    }

    private func stopImmediate() {
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
        starts.removeAll()
        let pending = continuationsByUtterance
        continuationsByUtterance.removeAll()
        for cont in pending.values {
            cont.resume()
        }
    }

    private func finishUtterance(id: ObjectIdentifier) {
        starts[id] = nil
        if let cont = continuationsByUtterance.removeValue(forKey: id) {
            cont.resume()
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor [weak self] in
            let callback = self?.starts.removeValue(forKey: id)
            await callback?()
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor [weak self] in
            self?.finishUtterance(id: id)
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor [weak self] in
            self?.finishUtterance(id: id)
        }
    }
}
