import Foundation
import XCTest
@testable import AutomationMobileCore

final class BargeInControllerTests: XCTestCase {

    func testEchoProtectionUsesActiveOutputs() {
        func port(_ kind: AudioPortKind, _ name: String = "") -> AudioPortDescriptor {
            .init(uid: "test", name: name, kind: kind)
        }
        for output in [port(.headphones), port(.bluetoothHFP, "AirPods"), port(.bluetoothA2DP),
                       port(.usbAudio), port(.bluetoothLE)] {
            XCTAssertFalse(AudioRouteClassifier.needsEchoProtection(outputs: [output]))
            XCTAssertTrue(AudioRouteClassifier.needsEchoProtection(outputs: [output, port(.builtInSpeaker)]))
        }
        for output in [port(.builtInSpeaker), port(.carAudio), port(.bluetoothHFP, "BMW")] {
            XCTAssertTrue(AudioRouteClassifier.needsEchoProtection(outputs: [output]))
        }
        XCTAssertTrue(AudioRouteClassifier.needsEchoProtection(outputs: []))
    }

    func testHeadphonesConfirmSpeechWithoutDuckingOrEchoGate() {
        var machine = BargeInStateMachine(echoProtection: false)
        let start = Date()
        machine.handle(.startMonitoring)
        machine.handle(.playbackStarted(at: start, coldStart: true))
        XCTAssertEqual(machine.handle(.acousticOnset(at: start)), [.freezePreRoll])
        XCTAssertEqual(machine.handle(.speechClassification(confidence: 0.9, start: start,
            end: start.addingTimeInterval(0.25))), [.confirmBargeIn(bufferedPCM: [])])
    }

    // MARK: - Helpers

    /// Generates a synthetic 16 kHz mono Int16 PCM frame with a constant little-endian amplitude.
    private static func makeConstantPCM(sampleCount: Int, amplitude: Int16) -> Data {
        var data = Data(count: sampleCount * 2)
        let le = amplitude.littleEndian
        let lo = UInt8(truncatingIfNeeded: le)
        let hi = UInt8(truncatingIfNeeded: le >> 8)
        data.withUnsafeMutableBytes { raw in
            let ptr = raw.bindMemory(to: UInt8.self)
            for i in 0..<sampleCount {
                ptr[i * 2] = lo
                ptr[i * 2 + 1] = hi
            }
        }
        return data
    }

    /// Generates distinct tagged Int16 PCM samples `[start, start+1, ...]` so byte ordering can be verified exactly.
    private static func makeSequentialPCM(sampleCount: Int, startValue: UInt16) -> Data {
        var data = Data(count: sampleCount * 2)
        data.withUnsafeMutableBytes { raw in
            let ptr = raw.bindMemory(to: UInt8.self)
            for i in 0..<sampleCount {
                let value = startValue &+ UInt16(truncatingIfNeeded: i)
                ptr[i * 2] = UInt8(truncatingIfNeeded: value)
                ptr[i * 2 + 1] = UInt8(truncatingIfNeeded: value >> 8)
            }
        }
        return data
    }

    private static func decodeUInt16Samples(_ data: Data) -> [UInt16] {
        let count = data.count / 2
        var out: [UInt16] = []
        out.reserveCapacity(count)
        data.withUnsafeBytes { raw in
            let ptr = raw.bindMemory(to: UInt8.self)
            for i in 0..<count {
                let lo = UInt16(ptr[i * 2])
                let hi = UInt16(ptr[i * 2 + 1])
                out.append(lo | (hi << 8))
            }
        }
        return out
    }

    private static let syntheticBots: [BotProfile] = [
        BotProfile(
            id: "planner",
            name: "Planner",
            threadId: "thread-planner",
            environmentId: "env-test",
            voiceId: "voice-planner",
            accentHex: "#3B82F6",
            turnPolicy: .brisk,
            pinned: true
        ),
        BotProfile(
            id: "journal",
            name: "Journal",
            threadId: "thread-journal",
            environmentId: "env-test",
            voiceId: "voice-journal",
            accentHex: "#10B981",
            turnPolicy: .patient,
            pinned: true
        ),
        BotProfile(
            id: "support",
            name: "Support",
            threadId: "thread-support",
            environmentId: "env-test",
            voiceId: "voice-support",
            accentHex: "#F59E0B",
            turnPolicy: .brisk,
            pinned: true
        ),
    ]

    // MARK: - AudioRoutePreference & AudioInput Seam Tests

    func testUSBReceiverWinsOverAirPodsMicUnlessSpeakerOrCarExplicitlySelected() {
        let pods = AudioPortDescriptor(uid: "bt", name: "AirPods Pro", kind: .bluetoothHFP)
        let receiver = AudioPortDescriptor(uid: "usb", name: "Wireless Receiver", kind: .usbAudio)
        let inputs = [pods, receiver]
        XCTAssertEqual(AudioRouteClassifier.automaticExternalMic(inputs: inputs, override: nil), receiver)
        XCTAssertEqual(AudioRouteClassifier.automaticExternalMic(inputs: inputs, override: .airpods), receiver)
        XCTAssertNil(AudioRouteClassifier.automaticExternalMic(inputs: inputs, override: .phone))
        XCTAssertNil(AudioRouteClassifier.automaticExternalMic(inputs: inputs, override: .car))
        XCTAssertNil(AudioRouteClassifier.automaticExternalMic(inputs: [pods], override: nil))
    }

    func testAudioRoutePreferenceCodableAndCaseIterable() throws {
        XCTAssertEqual(AudioRoutePreference.allCases, [.phone, .car, .airpods])

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        for pref in AudioRoutePreference.allCases {
            let encoded = try encoder.encode(pref)
            let decoded = try decoder.decode(AudioRoutePreference.self, from: encoded)
            XCTAssertEqual(decoded, pref)
        }
    }

    func testAudioInputSeamSupportsSyntheticBLEAdapter() async throws {
        actor MockBLEAudioInput: AudioInput {
            private(set) var started = false
            private(set) var stopped = false
            private var handler: (@Sendable (Data) -> Void)?

            func start(onPCM16k: @escaping @Sendable (Data) -> Void) async throws {
                started = true
                handler = onPCM16k
                onPCM16k(Data([1, 2, 3, 4]))
            }

            func stop() async {
                stopped = true
                handler = nil
            }
        }

        final class Collector: @unchecked Sendable {
            private let lock = NSLock()
            private var chunks: [Data] = []
            func append(_ data: Data) { lock.withLock { chunks.append(data) } }
            func all() -> [Data] { lock.withLock { chunks } }
        }

        let adapter: any AudioInput = MockBLEAudioInput()
        let collector = Collector()
        try await adapter.start { pcm in collector.append(pcm) }
        await adapter.stop()

        XCTAssertEqual(collector.all(), [Data([1, 2, 3, 4])])
    }

    // MARK: - PCMPreRollRingBuffer Tests

    func testRingBufferExact700msCapAndWraparoundOrdering() {
        XCTAssertEqual(PCMPreRollRingBuffer.defaultPreRollBytes, 22_400) // 11,200 Int16 samples = 700 ms @ 16 kHz

        var ring = PCMPreRollRingBuffer()
        XCTAssertEqual(ring.capacityBytes, 22_400)

        // Write 15,000 samples (30,000 bytes) in 3 chunks -> must wrap around and keep exact last 11,200 samples!
        ring.append(Self.makeSequentialPCM(sampleCount: 5_000, startValue: 0))
        ring.append(Self.makeSequentialPCM(sampleCount: 5_000, startValue: 5_000))
        ring.append(Self.makeSequentialPCM(sampleCount: 5_000, startValue: 10_000))

        XCTAssertEqual(ring.currentPreRollByteCount, 22_400)
        let snapshot = ring.snapshotPreRoll()
        XCTAssertEqual(snapshot.count, 22_400)

        let samples = Self.decodeUInt16Samples(snapshot)
        XCTAssertEqual(samples.count, 11_200)
        XCTAssertEqual(samples.first, 3_800) // 15,000 - 11,200
        XCTAssertEqual(samples.last, 14_999)
        for i in 0..<samples.count {
            XCTAssertEqual(samples[i], UInt16(3_800 + i))
        }
    }

    func testRingBufferSingleOversizedAppendKeepsExactTrailing700ms() {
        var ring = PCMPreRollRingBuffer()
        let big = Self.makeSequentialPCM(sampleCount: 20_000, startValue: 100) // 40,000 bytes
        ring.append(big)

        let snapshot = ring.snapshotPreRoll()
        XCTAssertEqual(snapshot.count, 22_400)
        let samples = Self.decodeUInt16Samples(snapshot)
        XCTAssertEqual(samples.first, 8_900) // 100 + 20,000 - 11,200
        XCTAssertEqual(samples.last, 20_099)
    }

    func testRingBufferFreezeAtOnsetAndBoundedPostOnsetDrainOrder() {
        // Small post-onset cap (8 bytes = 4 samples) to prove bounded eviction + Int16 alignment.
        var ring = PCMPreRollRingBuffer(capacityBytes: 8, maxPostOnsetBytes: 8)

        // Pre-roll samples: [1, 2, 3, 4]
        ring.append(Self.makeSequentialPCM(sampleCount: 4, startValue: 1))
        let frozen = ring.freezeSnapshot()
        XCTAssertTrue(ring.isFrozen)
        XCTAssertEqual(Self.decodeUInt16Samples(frozen), [1, 2, 3, 4])

        // Even if rolling ring continues receiving data, frozen snapshot stays intact.
        ring.append(Self.makeSequentialPCM(sampleCount: 4, startValue: 90))

        // Post-onset chunks exceed 8-byte cap: [10, 11], [12, 13], [14, 15] -> oldest [10, 11] evicted!
        ring.appendPostOnset(Self.makeSequentialPCM(sampleCount: 2, startValue: 10))
        ring.appendPostOnset(Self.makeSequentialPCM(sampleCount: 2, startValue: 12))
        ring.appendPostOnset(Self.makeSequentialPCM(sampleCount: 2, startValue: 14))
        XCTAssertEqual(ring.postOnsetBytes, 8)

        // Drain ordering: frozen pre-roll STRICTLY before post-onset chunks.
        let drained = ring.drainAllForScribe()
        let allSamples = drained.flatMap(Self.decodeUInt16Samples)
        XCTAssertEqual(allSamples, [1, 2, 3, 4, 12, 13, 14, 15])

        // Buffer is completely cleared after drain.
        XCTAssertEqual(ring.currentPreRollByteCount, 0)
        XCTAssertFalse(ring.isFrozen)
        XCTAssertEqual(ring.postOnsetBytes, 0)
        XCTAssertTrue(ring.drainAllForScribe().isEmpty)
    }

    func testRingBufferDiscardFrozenPreservesRollingPreRoll() {
        var ring = PCMPreRollRingBuffer(capacityBytes: 8, maxPostOnsetBytes: 16)
        ring.append(Self.makeSequentialPCM(sampleCount: 4, startValue: 1))
        ring.freezeSnapshot()
        ring.appendPostOnset(Self.makeSequentialPCM(sampleCount: 2, startValue: 50))
        ring.append(Self.makeSequentialPCM(sampleCount: 2, startValue: 50))

        ring.discardFrozen()
        XCTAssertFalse(ring.isFrozen)
        XCTAssertEqual(ring.postOnsetBytes, 0)
        // Rolling ring still contains [3, 4, 50, 51]!
        XCTAssertEqual(Self.decodeUInt16Samples(ring.snapshotPreRoll()), [3, 4, 50, 51])
    }

    // MARK: - AdaptiveRMSOnsetDetector Tests

    func testAdaptiveDetectorSteadyRoadNoiseDoesNotTriggerOnset() {
        var detector = AdaptiveRMSOnsetDetector()
        // Steady road noise ~ 0.018 RMS (Int16 amplitude ~ 590)
        let roadFrame = Self.makeConstantPCM(sampleCount: 1_024, amplitude: 590)

        for _ in 0..<40 {
            let result = detector.process(pcm16kMono: roadFrame, isSpeechActive: false)
            XCTAssertFalse(result.triggeredOnset, "Steady road noise should never trigger onset")
        }
        XCTAssertGreaterThan(detector.noiseFloor, 0.012)
        XCTAssertLessThan(detector.noiseFloor, 0.025)
    }

    func testAdaptiveDetectorSpeechBurstTriggersAfterConsecutiveFramesAndRejectsSingleClick() {
        var detector = AdaptiveRMSOnsetDetector()
        let roadFrame = Self.makeConstantPCM(sampleCount: 1_024, amplitude: 500) // ~0.015 RMS
        let clickFrame = Self.makeConstantPCM(sampleCount: 1_024, amplitude: 14_000) // ~0.427 RMS impulse
        let speechFrame = Self.makeConstantPCM(sampleCount: 1_024, amplitude: 4_500) // ~0.137 RMS speech

        // Settle ambient floor on steady road noise
        for _ in 0..<25 {
            XCTAssertFalse(detector.process(pcm16kMono: roadFrame, isSpeechActive: false).triggeredOnset)
        }
        let settledFloor = detector.noiseFloor

        // Single impulse click must be rejected AND must not corrupt noise floor!
        let clickResult = detector.process(pcm16kMono: clickFrame, isSpeechActive: false)
        XCTAssertFalse(clickResult.triggeredOnset)
        XCTAssertEqual(detector.noiseFloor, settledFloor, accuracy: 0.0001)

        // Next frame back to ambient resets consecutive counter
        XCTAssertFalse(detector.process(pcm16kMono: roadFrame, isSpeechActive: false).triggeredOnset)
        XCTAssertEqual(detector.consecutiveAboveCount, 0)

        // Two consecutive speech frames above floor + SNR threshold trigger onset!
        let firstSpeech = detector.process(pcm16kMono: speechFrame, isSpeechActive: false)
        XCTAssertFalse(firstSpeech.triggeredOnset)
        let secondSpeech = detector.process(pcm16kMono: speechFrame, isSpeechActive: false)
        XCTAssertTrue(secondSpeech.triggeredOnset)
    }

    func testAdaptiveDetectorFreezesNoiseFloorWhileSpeechActive() {
        var detector = AdaptiveRMSOnsetDetector()
        let initialFloor = detector.noiseFloor
        let loudSpeech = Self.makeConstantPCM(sampleCount: 1_024, amplitude: 8_000)

        for _ in 0..<10 {
            _ = detector.process(pcm16kMono: loudSpeech, isSpeechActive: true)
        }
        XCTAssertEqual(detector.noiseFloor, initialFloor, accuracy: 0.0001)
    }

    // MARK: - BargeInStateMachine Tests

    func testColdPlaybackCollectsPreRollBeforePCMAndDuringGuard() {
        var sm = BargeInStateMachine()
        let start = Date(timeIntervalSinceReferenceDate: 400)
        let loud = Self.makeConstantPCM(sampleCount: 1024, amplitude: 3200)
        sm.handle(.startMonitoring)
        for i in -3..<0 {
            XCTAssertEqual(sm.handle(.pcmFrame(loud, at: start.addingTimeInterval(Double(i) * 0.064))), [])
        }
        sm.handle(.playbackStarted(at: start, coldStart: true))
        for i in 0..<6 {
            XCTAssertEqual(sm.handle(.pcmFrame(loud, at: start.addingTimeInterval(Double(i) * 0.064))), [])
        }
        XCTAssertEqual(sm.handle(.pcmFrame(loud, at: start.addingTimeInterval(0.384))),
                       [.duckPlayback(volume: 0.3), .freezePreRoll])
        XCTAssertEqual(sm.ringBuffer.currentPreRollByteCount, 10 * loud.count)
    }

    func testSpeechNeedsPostDuckAudioAndMatchingClassifierWindow() {
        var sm = BargeInStateMachine()
        let onset = Date(timeIntervalSinceReferenceDate: 500)
        let loud = Self.makeConstantPCM(sampleCount: 1024, amplitude: 3200)
        let echo = Self.makeConstantPCM(sampleCount: 1024, amplitude: 960)
        func classification(endingAt offset: Double) -> BargeInEvent {
            .speechClassification(confidence: 0.99, start: onset.addingTimeInterval(offset - 0.5),
                                  end: onset.addingTimeInterval(offset))
        }
        sm.handle(.startMonitoring)
        sm.handle(.playbackStarted(at: onset.addingTimeInterval(-0.1), coldStart: false))
        sm.handle(.pcmFrame(loud, at: onset.addingTimeInterval(-0.064)))
        sm.handle(.pcmFrame(loud, at: onset))
        XCTAssertEqual(sm.state, .provisionalDuck(onsetAt: onset))

        // The ramp and output pipeline are still delivering full-level speaker audio.
        sm.handle(.pcmFrame(loud, at: onset.addingTimeInterval(0.064)))
        sm.handle(.pcmFrame(loud, at: onset.addingTimeInterval(0.128)))
        XCTAssertEqual(sm.handle(classification(endingAt: 0.19)), [])
        sm.handle(.duckEffective(at: onset.addingTimeInterval(0.19)))
        for i in 3...7 {
            sm.handle(.pcmFrame(echo, at: onset.addingTimeInterval(Double(i) * 0.064)))
        }
        XCTAssertEqual(sm.handle(classification(endingAt: 0.51)), [], "Echo collapsed with speaker gain")
        sm.handle(.pcmFrame(loud, at: onset.addingTimeInterval(0.512)))
        XCTAssertEqual(sm.handle(classification(endingAt: 0.58)), [], "One transient")
        sm.handle(.pcmFrame(loud, at: onset.addingTimeInterval(0.576)))
        XCTAssertEqual(sm.handle(classification(endingAt: 0.51)), [], "Delayed result from before the user spoke")
        guard case .confirmBargeIn = sm.handle(classification(endingAt: 0.67)).first else {
            return XCTFail("Expected continuing post-duck speech to interrupt")
        }
    }

    func testLoudSpeakerEchoStaysAboveFloorButTracksDuckGain() {
        var sm = BargeInStateMachine()
        let start = Date(timeIntervalSinceReferenceDate: 200)
        let loud = Self.makeConstantPCM(sampleCount: 1024, amplitude: 16_000)
        let ducked = Self.makeConstantPCM(sampleCount: 1024, amplitude: 4_800)
        sm.handle(.startMonitoring)
        sm.handle(.playbackStarted(at: start, coldStart: false))
        sm.handle(.pcmFrame(loud, at: start))
        sm.handle(.pcmFrame(loud, at: start.addingTimeInterval(0.064)))
        sm.handle(.duckEffective(at: start.addingTimeInterval(0.2)))
        for i in 4...10 {
            sm.handle(.pcmFrame(ducked, at: start.addingTimeInterval(Double(i) * 0.064)))
        }
        XCTAssertEqual(sm.handle(.speechClassification(confidence: 1,
            start: start.addingTimeInterval(0.2), end: start.addingTimeInterval(0.7))).count, 0)
        XCTAssertEqual(sm.handle(.confirmTimeout), [.restorePlaybackVolume, .discardFrozenBuffer])
    }

    func testRestartDiscardsDuckAndOldAnalysis() {
        var sm = BargeInStateMachine()
        let start = Date(timeIntervalSinceReferenceDate: 300)
        let loud = Self.makeConstantPCM(sampleCount: 1024, amplitude: 5000)
        sm.handle(.startMonitoring)
        sm.handle(.playbackStarted(at: start, coldStart: false))
        sm.handle(.acousticOnset(at: start))
        sm.handle(.duckEffective(at: start))
        sm.handle(.pcmFrame(loud, at: start))
        sm.handle(.pcmFrame(loud, at: start.addingTimeInterval(0.064)))
        sm.handle(.startMonitoring)
        XCTAssertEqual(sm.ringBuffer.currentPreRollByteCount, 0)
        XCTAssertEqual(sm.handle(.speechClassification(confidence: 1, start: start, end: start.addingTimeInterval(0.5))), [])
        XCTAssertEqual(sm.state, .monitoring)
    }

    func testPlaybackCursorExcludesStallsAndConvertsOnlyLatencyAtSpeechRate() {
        var clock = SpeechPlaybackClock()
        func position(_ seconds: Double?) -> Double {
            clock.position(playerTime: seconds, presentationLatency: 0.1, rate: 1.5)
        }
        XCTAssertEqual(position(12), 0)
        clock.schedule(duration: 0.4, playerTime: nil)
        XCTAssertEqual(position(0.1), 0)
        XCTAssertEqual(position(0.35), 0.2, accuracy: 0.0001)
        XCTAssertEqual(position(1.2), 0.4)
        clock.schedule(duration: 0.5, playerTime: 1.2)
        XCTAssertEqual(position(1.3), 0.4)
        XCTAssertEqual(position(1.45), 0.5, accuracy: 0.0001)
        clock.didPlay(through: 0.4)
        XCTAssertEqual(position(nil), 0.4)
        clock.schedule(duration: 0.2, playerTime: 1.5)
        XCTAssertEqual(position(1.9), 0.95, accuracy: 0.0001)
        clock.didPlay(through: clock.scheduled)
        XCTAssertEqual(position(nil), 1.1, accuracy: 0.0001)
    }

    func testUSBMicrophoneIsDistinctFromHeadsetAndBuiltInMic() {
        let usb = AudioPortDescriptor(uid: "usb", name: "USB Audio", kind: .usbAudio)
        XCTAssertEqual(AudioRouteClassifier.classifyPort(usb), .unknown)
        XCTAssertNil(AudioRouteClassifier.resolveInput(for: .airpods, from: [usb]).selectedInput)
    }

    func testStateMachineTwoStageConfirmEmitsFrozenPreRollBeforePostOnset() {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        var sm = BargeInStateMachine(
            bargeInEnabled: true,
            config: BargeInConfig(
                duckVolume: 0.3,
                speechConfidenceThreshold: 0.55,
                confirmTimeout: 0.65,
                preRollBytes: 16,
                maxPostOnsetBytes: 64
            )
        )

        XCTAssertEqual(sm.state, .inactive)
        XCTAssertEqual(sm.handle(.startMonitoring), [])
        XCTAssertEqual(sm.state, .monitoring)

        // Speech classification before acoustic onset is ignored (strictly two-stage).
        XCTAssertEqual(sm.handle(.speechConfirmed(confidence: 0.95)), [])
        XCTAssertEqual(sm.state, .monitoring)

        // Feed quiet pre-roll frames, then trigger acoustic onset.
        let preRoll = Self.makeSequentialPCM(sampleCount: 8, startValue: 1) // 16 bytes
        _ = sm.handle(.pcmFrame(preRoll, at: t0))
        let onsetActions = sm.handle(.acousticOnset(at: t0.addingTimeInterval(0.1)))
        XCTAssertEqual(onsetActions, [.duckPlayback(volume: 0.3), .freezePreRoll])
        XCTAssertEqual(sm.state, .provisionalDuck(onsetAt: t0.addingTimeInterval(0.1)))

        // Buffer post-onset PCM while provisional duck is active.
        let post1 = Self.makeSequentialPCM(sampleCount: 4, startValue: 100)
        let post2 = Self.makeSequentialPCM(sampleCount: 4, startValue: 200)
        XCTAssertEqual(sm.handle(.postOnsetPCM(post1)), [])
        XCTAssertEqual(sm.handle(.postOnsetPCM(post2)), [])

        // Low-confidence speech does NOT confirm yet.
        XCTAssertEqual(sm.handle(.speechConfirmed(confidence: 0.40)), [])
        XCTAssertEqual(sm.state, .provisionalDuck(onsetAt: t0.addingTimeInterval(0.1)))

        // High-confidence speech confirms into `.handoffBuffering` and emits pre-roll strictly before post-onset!
        let confirmActions = sm.handle(.speechConfirmed(confidence: 0.82))
        XCTAssertEqual(sm.state, .handoffBuffering)
        XCTAssertEqual(confirmActions.count, 1)
        guard case .confirmBargeIn(let bufferedPCM) = confirmActions.first else {
            return XCTFail("Expected .confirmBargeIn action")
        }
        let allSamples = bufferedPCM.flatMap(Self.decodeUInt16Samples)
        XCTAssertEqual(allSamples, [1, 2, 3, 4, 5, 6, 7, 8, 100, 101, 102, 103, 200, 201, 202, 203])

        // Additional PCM arriving while Scribe connects is buffered continuously during `.handoffBuffering`!
        let handoff1 = Self.makeSequentialPCM(sampleCount: 4, startValue: 300)
        XCTAssertEqual(sm.handle(.pcmFrame(handoff1, at: t0.addingTimeInterval(0.35))), [])
        XCTAssertEqual(sm.state, .handoffBuffering)

        // Completing handoff drains post-confirm audio and transitions to `.confirmed`!
        let handoffActions = sm.handle(.completeHandoff)
        XCTAssertEqual(sm.state, .confirmed)
        XCTAssertEqual(handoffActions.count, 1)
        guard case .flushHandoffPCM(let handoffPCM) = handoffActions.first else {
            return XCTFail("Expected .flushHandoffPCM action")
        }
        XCTAssertEqual(handoffPCM.flatMap(Self.decodeUInt16Samples), [300, 301, 302, 303])
    }

    func testStateMachineProvisionalDuckTimeoutAndRejectionRestoreVolume() {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        var sm = BargeInStateMachine(config: BargeInConfig(confirmTimeout: 0.65))
        _ = sm.handle(.startMonitoring)

        // 1. Timeout via explicit event
        XCTAssertEqual(sm.handle(.acousticOnset(at: t0)), [.duckPlayback(volume: 0.3), .freezePreRoll])
        XCTAssertEqual(sm.handle(.confirmTimeout), [.restorePlaybackVolume, .discardFrozenBuffer])
        XCTAssertEqual(sm.state, .monitoring)

        // 2. Timeout via PCM timestamp exceeding 650 ms
        XCTAssertEqual(sm.handle(.acousticOnset(at: t0)), [.duckPlayback(volume: 0.3), .freezePreRoll])
        let quietFrame = Self.makeConstantPCM(sampleCount: 160, amplitude: 100)
        XCTAssertEqual(sm.handle(.pcmFrame(quietFrame, at: t0.addingTimeInterval(0.30))), [])
        XCTAssertEqual(sm.state, .provisionalDuck(onsetAt: t0))
        XCTAssertEqual(
            sm.handle(.pcmFrame(quietFrame, at: t0.addingTimeInterval(0.66))),
            [.restorePlaybackVolume, .discardFrozenBuffer]
        )
        XCTAssertEqual(sm.state, .monitoring)

        // 3. Explicit speech rejection
        XCTAssertEqual(sm.handle(.acousticOnset(at: t0)), [.duckPlayback(volume: 0.3), .freezePreRoll])
        XCTAssertEqual(sm.handle(.speechRejected), [.restorePlaybackVolume, .discardFrozenBuffer])
        XCTAssertEqual(sm.state, .monitoring)
    }

    func testStateMachineDisabledIgnoresAcousticOnsetAndRestoresIfDisabledMidDuck() {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        var disabledSM = BargeInStateMachine(bargeInEnabled: false)
        XCTAssertEqual(disabledSM.handle(.startMonitoring), [])
        XCTAssertEqual(disabledSM.state, .inactive)
        XCTAssertEqual(disabledSM.handle(.acousticOnset(at: t0)), [])
        XCTAssertEqual(disabledSM.state, .inactive)

        // Disabling mid-provisional-duck restores playback volume & discards buffer cleanly.
        var activeSM = BargeInStateMachine(bargeInEnabled: true)
        _ = activeSM.handle(.startMonitoring)
        _ = activeSM.handle(.acousticOnset(at: t0))
        XCTAssertEqual(activeSM.handle(.setEnabled(false)), [.restorePlaybackVolume, .discardFrozenBuffer])
        XCTAssertEqual(activeSM.state, .inactive)
    }

    // MARK: - VoiceSessionEngine Integration Tests

    func testConfirmedBargeInCancelsTTSWithoutKillingT3RunFlushesPreRollBeforeLiveAndStopsOnFinalCommand() async {
        let harness = BargeInEngineHarness(gatekeeper: JevTurnEndGatekeeper(apiKey: ""))
        await harness.engine.startObservingTransport()

        // 1. Start session, send a turn, receive a completed reply while a second queued run is STILL active.
        await harness.engine.tapOrb()
        let firstScribe = harness.scribeFactory.latestSession()
        await firstScribe.emit(.partial("Check my agenda"))
        await harness.clock.waitUntil { await harness.engine.currentState().phase == .listening(hasDraft: true) }
        await harness.engine.tapOrb() // dispatch

        await harness.clock.waitUntil { await harness.transport.dispatchedMessages.count == 1 }
        let msgId1 = await harness.transport.dispatchedMessages[0].messageId

        // Keep TTS playback open indefinitely so we stay in `.speaking` until barge-in fires.
        await harness.ttsClient.setHoldStreamsOpen(true)

        // Emit an active second run (queued) alongside the completed first reply so we prove T3 runs are NEVER cancelled!
        await harness.transport.emit(.queued(
            threadId: "thread-planner",
            runId: "run-queued-2",
            userMessageId: "msg-queued-2",
            position: 1,
            held: false
        ))
        await harness.transport.emit(.completed(
            threadId: "thread-planner",
            runId: "run-1",
            userMessageId: msgId1,
            answerText: "Here is your agenda for today with three meetings."
        ))

        await harness.clock.waitUntil {
            await harness.engine.currentState().phase == .speaking(replyId: "reply-run-1")
                && harness.clock.hasPendingSleepers
        }
        await harness.clock.advance(by: 0.15) // clear 120 ms pre-speech beep lead time
        await harness.clock.waitUntil {
            await harness.audioIO.bargeInStartCount == 1
        }
        let speakingState = await harness.engine.currentState()
        XCTAssertEqual(speakingState.phase, .speaking(replyId: "reply-run-1"))
        XCTAssertTrue(speakingState.isBusy, "Background T3 run must be active")

        // 2. Fire confirmed voice barge-in with pre-roll + post-onset PCM chunks!
        let preRollChunk = Data([0x01, 0x02, 0x03, 0x04])
        let postOnsetChunk = Data([0x05, 0x06, 0x07, 0x08])
        let liveMicChunk = Data([0xAA, 0xBB, 0xCC, 0xDD])
        await harness.audioIO.setImmediateLiveChunkOnCapture(liveMicChunk)

        await harness.engine.handleBargeInSpeechConfirmed(bufferedPCM: [preRollChunk, postOnsetChunk])

        // Verify TTS + HTTP stream were cancelled, T3 disconnect was NOT called, and queued T3 run is STILL alive!
        let ttsCancelCount = await harness.ttsClient.cancelCount
        let stopPlaybackCount = await harness.audioIO.stopPlaybackCount
        let transportDisconnectCount = await harness.transport.disconnectCount
        XCTAssertGreaterThanOrEqual(ttsCancelCount, 1)
        XCTAssertGreaterThanOrEqual(stopPlaybackCount, 1)
        XCTAssertEqual(transportDisconnectCount, 0, "Barge-in must NEVER cancel or disconnect T3 runs")

        let listeningState = await harness.engine.currentState()
        XCTAssertEqual(listeningState.phase, .listening(hasDraft: false))
        XCTAssertTrue(listeningState.isBusy, "Active T3 run must remain tracked after barge-in")

        // Verify pre-roll + post-onset PCM were flushed into the NEW Scribe session STRICTLY BEFORE live audio!
        let bargeInScribe = harness.scribeFactory.latestSession()
        await harness.clock.waitUntil {
            await bargeInScribe.sentAudioChunks.count >= 3
        }
        let sentChunks = await bargeInScribe.sentAudioChunks
        XCTAssertEqual(Array(sentChunks.prefix(3)), [preRollChunk, postOnsetChunk, liveMicChunk])

        // 3. Follow up with finalized stop-listening command -> afterBargeIn=true -> cleanly ends session!
        await bargeInScribe.emit(.committed("stop listening"))
        await harness.clock.waitUntil { await harness.engine.currentState().liveDraftText == "stop listening" }
        await harness.clock.advance(by: 1.3) // Beyond the 1.2 s brisk silence threshold.

        // The engine blocks new callbacks by switching to idle before async audio teardown.
        await harness.clock.waitUntil {
            let phase = await harness.engine.currentState().phase
            let deactivated = await harness.audioIO.deactivateCount
            return phase == .idle && deactivated > 0
        }
        let finalState = await harness.engine.currentState()
        XCTAssertEqual(finalState.phase, .idle)
        XCTAssertEqual(finalState.liveDraftText, "")
        let deactivateCount = await harness.audioIO.deactivateCount
        XCTAssertGreaterThanOrEqual(deactivateCount, 1)
    }

    func testBargeInDisabledIgnoresVoiceConfirmationWhilePhysicalInterruptStillWorks() async {
        let harness = BargeInEngineHarness(bargeInEnabled: false)
        await harness.engine.startObservingTransport()

        await harness.engine.tapOrb()
        let firstScribe = harness.scribeFactory.latestSession()
        await firstScribe.emit(.partial("Read status"))
        await harness.clock.waitUntil { await harness.engine.currentState().phase == .listening(hasDraft: true) }
        await harness.engine.tapOrb()
        await harness.clock.waitUntil { await harness.transport.dispatchedMessages.count == 1 }
        let msgId = await harness.transport.dispatchedMessages[0].messageId

        await harness.ttsClient.setHoldStreamsOpen(true)
        await harness.transport.emit(.completed(
            threadId: "thread-planner",
            runId: "run-1",
            userMessageId: msgId,
            answerText: "Everything is green across all services."
        ))
        await harness.clock.waitUntil {
            await harness.engine.currentState().phase == .speaking(replyId: "reply-run-1")
                && harness.clock.hasPendingSleepers
        }
        await harness.clock.advance(by: 0.15)
        await harness.clock.waitUntil {
            await harness.audioIO.playStreamStartCount == 1
        }
        let bargeInStarts = await harness.audioIO.bargeInStartCount
        XCTAssertEqual(bargeInStarts, 0, "Monitoring must stay off when disabled")

        // Voice barge-in confirmation must be ignored while bargeInEnabled == false.
        await harness.engine.handleBargeInSpeechConfirmed(bufferedPCM: [Data([1, 2])])
        let stillSpeaking = await harness.engine.currentState()
        XCTAssertEqual(stillSpeaking.phase, .speaking(replyId: "reply-run-1"))

        // Physical/remote play-pause interrupt MUST still interrupt playback and open mic!
        await harness.engine.handleRemotePlayPauseInterrupt()
        let interruptedState = await harness.engine.currentState()
        XCTAssertEqual(interruptedState.phase, .listening(hasDraft: false))
    }

    func testRemotePlayPauseInterruptMatchesCanonicalControlsAcrossPhases() async {
        let harness = BargeInEngineHarness()
        await harness.engine.startObservingTransport()

        // 1. From `.idle` -> starts listening
        let initialPhase = await harness.engine.currentState().phase
        XCTAssertEqual(initialPhase, .idle)
        await harness.engine.handleRemotePlayPauseInterrupt()
        let listeningPhase = await harness.engine.currentState().phase
        XCTAssertEqual(listeningPhase, .listening(hasDraft: false))

        // 2. From `.listening(hasDraft: true)` -> sends draft
        let scribe = harness.scribeFactory.latestSession()
        await scribe.emit(.partial("Summarize my notes"))
        await harness.clock.waitUntil { await harness.engine.currentState().phase == .listening(hasDraft: true) }
        let draftingPhase = await harness.engine.currentState().phase
        XCTAssertEqual(draftingPhase, .listening(hasDraft: true))

        await harness.engine.handleRemotePlayPauseInterrupt()
        await harness.clock.waitUntil { await harness.transport.dispatchedMessages.count == 1 }
        let dispatched = await harness.transport.dispatchedMessages[0]
        XCTAssertTrue(dispatched.text.contains("Summarize my notes"))

        // 3. From `.speaking` -> interrupts playback and opens mic
        await harness.ttsClient.setHoldStreamsOpen(true)
        await harness.transport.emit(.completed(
            threadId: "thread-planner",
            runId: "run-2",
            userMessageId: dispatched.messageId,
            answerText: "Your notes cover two priorities."
        ))
        await harness.clock.waitUntil {
            await harness.engine.currentState().phase == .speaking(replyId: "reply-run-2")
                && harness.clock.hasPendingSleepers
        }
        await harness.clock.advance(by: 0.15)
        await harness.clock.waitUntil { await harness.audioIO.playStreamStartCount == 1 }

        await harness.engine.handleRemotePlayPauseInterrupt()
        let afterInterruptPhase = await harness.engine.currentState().phase
        XCTAssertEqual(afterInterruptPhase, .listening(hasDraft: false))
    }

    func testAudioRouteDisconnectedPausesListeningPreservingDraftAndStopsSpeakingCleanly() async {
        let harness = BargeInEngineHarness()
        await harness.engine.startObservingTransport()

        // 1. Disconnect while listening with a draft -> pauses to `.paused(hasDraft: true)` preserving draft!
        await harness.engine.tapOrb()
        let scribe = harness.scribeFactory.latestSession()
        await scribe.emit(.partial("Draft that must survive AirPods disconnect"))
        await harness.clock.waitUntil { await harness.engine.currentState().phase == .listening(hasDraft: true) }
        let beforeDisconnectPhase = await harness.engine.currentState().phase
        XCTAssertEqual(beforeDisconnectPhase, .listening(hasDraft: true))

        await harness.engine.handleAudioRouteDisconnected()

        let pausedState = await harness.engine.currentState()
        XCTAssertEqual(pausedState.phase, .paused(hasDraft: true, undoDiscardDeadline: nil))
        XCTAssertEqual(pausedState.liveDraftText, "Draft that must survive AirPods disconnect")
        let capturingAfterDisconnect = await harness.audioIO.isCapturing
        let deactivateCount1 = await harness.audioIO.deactivateCount
        XCTAssertFalse(capturingAfterDisconnect)
        XCTAssertEqual(deactivateCount1, 1)

        // 2. Resume, dispatch, start speaking, then disconnect while speaking -> stops playback cleanly without crashing!
        await harness.engine.tapOrb() // resume listening
        await harness.engine.tapOrb() // send draft
        await harness.clock.waitUntil { await harness.transport.dispatchedMessages.count == 1 }
        let msgId = await harness.transport.dispatchedMessages[0].messageId

        await harness.ttsClient.setHoldStreamsOpen(true)
        await harness.transport.emit(.completed(
            threadId: "thread-planner",
            runId: "run-disconnect",
            userMessageId: msgId,
            answerText: "Reading a response when earbuds disconnect."
        ))
        await harness.clock.waitUntil {
            await harness.engine.currentState().phase == .speaking(replyId: "reply-run-disconnect")
                && harness.clock.hasPendingSleepers
        }
        await harness.clock.advance(by: 0.15)
        await harness.clock.waitUntil { await harness.audioIO.playStreamStartCount == 1 }

        await harness.engine.handleAudioRouteDisconnected()

        let afterSpeakDisconnect = await harness.engine.currentState()
        XCTAssertEqual(afterSpeakDisconnect.phase, .paused(hasDraft: false, undoDiscardDeadline: nil))
        let stopPlaybackCount = await harness.audioIO.stopPlaybackCount
        let deactivateCount2 = await harness.audioIO.deactivateCount
        XCTAssertGreaterThanOrEqual(stopPlaybackCount, 1)
        XCTAssertGreaterThanOrEqual(deactivateCount2, 2)
    }

    func testSetBargeInEnabledTogglesLiveMonitoringDuringSpeaking() async {
        let harness = BargeInEngineHarness(bargeInEnabled: true)
        await harness.engine.startObservingTransport()

        await harness.engine.tapOrb()
        let scribe = harness.scribeFactory.latestSession()
        await scribe.emit(.partial("Give me a brief update"))
        await harness.clock.waitUntil { await harness.engine.currentState().phase == .listening(hasDraft: true) }
        await harness.engine.tapOrb()
        await harness.clock.waitUntil { await harness.transport.dispatchedMessages.count == 1 }
        let msgId = await harness.transport.dispatchedMessages[0].messageId

        await harness.ttsClient.setHoldStreamsOpen(true)
        await harness.transport.emit(.completed(
            threadId: "thread-planner",
            runId: "run-toggle",
            userMessageId: msgId,
            answerText: "Update in progress."
        ))
        await harness.clock.waitUntil {
            await harness.engine.currentState().phase == .speaking(replyId: "reply-run-toggle")
                && harness.clock.hasPendingSleepers
        }
        await harness.clock.advance(by: 0.15)
        await harness.clock.waitUntil { await harness.audioIO.bargeInStartCount == 1 }

        await harness.engine.setBargeInEnabled(false)
        let enabledAfterDisable = await harness.engine.isBargeInEnabled()
        let stopCountAfterDisable = await harness.audioIO.bargeInStopCount
        XCTAssertFalse(enabledAfterDisable)
        XCTAssertGreaterThanOrEqual(stopCountAfterDisable, 1)

        await harness.engine.setBargeInEnabled(true)
        let enabledAfterEnable = await harness.engine.isBargeInEnabled()
        let startCountAfterEnable = await harness.audioIO.bargeInStartCount
        XCTAssertTrue(enabledAfterEnable)
        XCTAssertGreaterThanOrEqual(startCountAfterEnable, 2)
    }

    // MARK: - Review Finding Regression Tests (#1, #2, #3, #4, #5, #7, #8, #10, #11)

    /// Finding #1: Delayed Scribe startup with sequential numbered PCM samples proves ZERO dropped
    /// or reordered samples across pre-roll -> onset -> confirm -> Scribe startup -> live capture!
    func testBargeInZeroDropHandoffAcrossDelayedScribeStartupPreservesSequentialSamples() async {
        let harness = BargeInEngineHarness()
        await harness.engine.startObservingTransport()

        // Start a turn and enter speaking
        await harness.engine.tapOrb()
        let scribe1 = harness.scribeFactory.latestSession()
        await scribe1.emit(.partial("Tell me a story"))
        await harness.clock.waitUntil { await harness.engine.currentState().phase == .listening(hasDraft: true) }
        await harness.engine.tapOrb()
        await harness.clock.waitUntil { await harness.transport.dispatchedMessages.count == 1 }
        let msgId = await harness.transport.dispatchedMessages[0].messageId

        await harness.ttsClient.setHoldStreamsOpen(true)
        await harness.transport.emit(.completed(
            threadId: "thread-planner",
            runId: "run-handoff",
            userMessageId: msgId,
            answerText: "Once upon a time in a quiet workshop."
        ))
        await harness.clock.waitUntil {
            await harness.engine.currentState().phase == .speaking(replyId: "reply-run-handoff")
                && harness.clock.hasPendingSleepers
        }
        await harness.clock.advance(by: 0.15)
        await harness.clock.waitUntil { await harness.audioIO.bargeInStartCount == 1 }

        // Configure next Scribe session to suspend inside `start()` to simulate WebSocket connect latency!
        harness.scribeFactory.suspendNextStart = true

        // Drive BargeInStateMachine with sequential samples [0..7] pre-roll + [8..11] provisional post-onset.
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        var sm = BargeInStateMachine(
            bargeInEnabled: true,
            config: BargeInConfig(preRollBytes: 16, maxPostOnsetBytes: 128)
        )
        _ = sm.handle(.startMonitoring)
        _ = sm.handle(.pcmFrame(Self.makeSequentialPCM(sampleCount: 8, startValue: 0), at: t0))
        _ = sm.handle(.acousticOnset(at: t0.addingTimeInterval(0.1)))
        _ = sm.handle(.postOnsetPCM(Self.makeSequentialPCM(sampleCount: 4, startValue: 8)))
        let confirmActions = sm.handle(.speechConfirmed(confidence: 0.90))
        guard case .confirmBargeIn(let initialBuffered) = confirmActions.first else {
            return XCTFail("Expected .confirmBargeIn")
        }

        // Fire the tokenized monitoring callback captured by FakeAudioIO.
        guard let onConfirmed = await harness.audioIO.latestBargeInCallback else {
            return XCTFail("Expected active barge-in callback")
        }
        onConfirmed(initialBuffered)

        // Wait until the new Scribe session is created and suspended in `start()`.
        await harness.clock.waitUntil { harness.scribeFactory.sessionCount == 3 }
        let bargeInScribe = harness.scribeFactory.latestSession()
        await harness.clock.waitUntil { await bargeInScribe.isWaitingOnStart }

        // While Scribe is STILL connecting, audio frames [12..17] arrive into `.handoffBuffering`!
        _ = sm.handle(.pcmFrame(Self.makeSequentialPCM(sampleCount: 3, startValue: 12), at: t0.addingTimeInterval(0.2)))
        _ = sm.handle(.pcmFrame(Self.makeSequentialPCM(sampleCount: 3, startValue: 15), at: t0.addingTimeInterval(0.3)))
        let handoffActions = sm.handle(.completeHandoff)
        guard case .flushHandoffPCM(let handoffBuffered) = handoffActions.first else {
            return XCTFail("Expected handoff PCM chunks")
        }
        // The engine now adopts the tap before starting Scribe, so samples
        // arriving during startup go straight into the new FIFO.
        for chunk in handoffBuffered { await harness.audioIO.emitLiveCapturePCM(chunk) }

        // Resume Scribe startup -> engine adopts live capture and drains handoff chunks before live frames!
        await bargeInScribe.resumeStart()
        await harness.clock.waitUntil { await harness.audioIO.isCapturing }

        // Now deliver live capture samples [18..23] after handoff!
        await harness.audioIO.emitLiveCapturePCM(Self.makeSequentialPCM(sampleCount: 3, startValue: 18))
        await harness.audioIO.emitLiveCapturePCM(Self.makeSequentialPCM(sampleCount: 3, startValue: 21))

        await harness.clock.waitUntil {
            let received = await bargeInScribe.sentAudioChunks.flatMap(Self.decodeUInt16Samples)
            return received.count == 24
        }

        let receivedSamples = await bargeInScribe.sentAudioChunks.flatMap(Self.decodeUInt16Samples)
        XCTAssertEqual(receivedSamples, Array(UInt16(0)..<UInt16(24)), "Zero samples may be lost or reordered across handoff")
    }

    /// Finding #2: A stale barge-in confirmation from Bot A MUST NOT interrupt Bot B or feed old audio to Bot B.
    func testStaleBargeInConfirmationCannotInterruptNewBotOrSendOldAudio() async {
        let harness = BargeInEngineHarness()
        await harness.engine.startObservingTransport()

        // Bot A (Planner) sends a turn and starts speaking.
        await harness.engine.tapOrb()
        let scribe1 = harness.scribeFactory.latestSession()
        await scribe1.emit(.partial("Plan my week"))
        await harness.clock.waitUntil { await harness.engine.currentState().phase == .listening(hasDraft: true) }
        await harness.engine.tapOrb()
        await harness.clock.waitUntil { await harness.transport.dispatchedMessages.count == 1 }
        let msgIdA = await harness.transport.dispatchedMessages[0].messageId

        await harness.ttsClient.setHoldStreamsOpen(true)
        await harness.transport.emit(.completed(
            threadId: "thread-planner",
            runId: "run-botA",
            userMessageId: msgIdA,
            answerText: "Planner speaking first."
        ))
        await harness.clock.waitUntil {
            await harness.engine.currentState().phase == .speaking(replyId: "reply-run-botA")
                && harness.clock.hasPendingSleepers
        }
        await harness.clock.advance(by: 0.15)
        await harness.clock.waitUntil { await harness.audioIO.bargeInStartCount == 1 }

        // Capture Bot A's tokenized barge-in callback.
        guard let staleBotACallback = await harness.audioIO.latestBargeInCallback else {
            return XCTFail("Expected Bot A barge-in callback")
        }

        // Queue a background reply on Bot B (Journal), then switch to Bot B so Bot B starts speaking!
        await harness.transport.emit(.completed(
            threadId: "thread-journal",
            runId: "run-botB",
            userMessageId: nil,
            answerText: "Journal speaking now."
        ))
        await harness.clock.settleTasks()

        await harness.ttsClient.setHoldStreamsOpen(false) // let bot-name announcement finish
        await harness.engine.selectBot(id: "journal")
        await harness.ttsClient.setHoldStreamsOpen(true) // hold Bot B's reply open

        await harness.clock.waitUntil {
            await harness.engine.currentState().phase == .speaking(replyId: "reply-run-botB")
                && harness.clock.hasPendingSleepers
        }
        await harness.clock.advance(by: 0.15)
        await harness.clock.waitUntil { await harness.audioIO.bargeInStartCount == 2 }

        let scribeCountBeforeStale = harness.scribeFactory.sessionCount

        // Fire Bot A's STALE barge-in callback!
        staleBotACallback([Data([0xDE, 0xAD, 0xBE, 0xEF])])
        await harness.clock.settleTasks()

        // Bot B must STILL be speaking uninterrupted, with ZERO new Scribe session created!
        let state = await harness.engine.currentState()
        XCTAssertEqual(state.activeBot?.id, "journal")
        XCTAssertEqual(state.phase, .speaking(replyId: "reply-run-botB"))
        XCTAssertEqual(harness.scribeFactory.sessionCount, scribeCountBeforeStale)
    }

    /// Finding #3: Audio route disconnect during an in-flight barge-in handoff MUST NEVER reopen the mic.
    func testDisconnectDuringBargeInHandoffNeverReopensMic() async {
        let harness = BargeInEngineHarness()
        await harness.engine.startObservingTransport()

        await harness.engine.tapOrb()
        let scribe1 = harness.scribeFactory.latestSession()
        await scribe1.emit(.partial("Check reminders"))
        await harness.clock.waitUntil { await harness.engine.currentState().phase == .listening(hasDraft: true) }
        await harness.engine.tapOrb()
        await harness.clock.waitUntil { await harness.transport.dispatchedMessages.count == 1 }
        let msgId = await harness.transport.dispatchedMessages[0].messageId

        await harness.ttsClient.setHoldStreamsOpen(true)
        await harness.transport.emit(.completed(
            threadId: "thread-planner",
            runId: "run-dc-barge",
            userMessageId: msgId,
            answerText: "You have two reminders."
        ))
        await harness.clock.waitUntil {
            await harness.engine.currentState().phase == .speaking(replyId: "reply-run-dc-barge")
                && harness.clock.hasPendingSleepers
        }
        await harness.clock.advance(by: 0.15)
        await harness.clock.waitUntil { await harness.audioIO.bargeInStartCount == 1 }

        // Suspend Scribe start during barge-in handoff
        harness.scribeFactory.suspendNextStart = true
        let bargeTask = Task {
            await harness.engine.handleBargeInSpeechConfirmed(bufferedPCM: [Data([1, 2, 3, 4])])
        }

        await harness.clock.waitUntil { harness.scribeFactory.sessionCount == 3 }
        let bargeScribe = harness.scribeFactory.latestSession()
        await harness.clock.waitUntil { await bargeScribe.isWaitingOnStart }

        // Disconnect earbuds while barge-in handoff is suspended in `scribe.start()`!
        await harness.engine.handleAudioRouteDisconnected()

        // Resume the stale Scribe start and wait for `bargeTask` to finish.
        await bargeScribe.resumeStart()
        await bargeTask.value
        await harness.clock.settleTasks()

        let finalState = await harness.engine.currentState()
        let isCapturing = await harness.audioIO.isCapturing
        XCTAssertEqual(finalState.phase, .paused(hasDraft: false, undoDiscardDeadline: nil))
        XCTAssertFalse(isCapturing, "Mic MUST stay closed after route disconnect during barge-in handoff")
    }

    /// Finding #4: Disconnect during suspended Scribe final commit MUST abort dispatch and keep draft intact!
    func testDisconnectDuringSuspendedFinalCommitNeverDispatchesDraft() async {
        let harness = BargeInEngineHarness()
        await harness.engine.startObservingTransport()

        harness.scribeFactory.suspendNextCommit = true
        await harness.engine.tapOrb()
        let scribe = harness.scribeFactory.latestSession()
        await scribe.emit(.partial("Do not send after disconnect"))
        await harness.clock.waitUntil { await harness.engine.currentState().phase == .listening(hasDraft: true) }

        // Start explicit tap-to-send; it suspends waiting for Scribe final commit.
        let sendTask = Task {
            await harness.engine.tapOrb()
        }
        await harness.clock.waitUntil { await scribe.isWaitingOnCommit }

        // Disconnect audio route while commit is still suspended!
        await harness.engine.handleAudioRouteDisconnected()

        // Now resume commit and finish sendTask.
        await scribe.resumeCommit()
        await sendTask.value
        await harness.clock.settleTasks()

        let dispatched = await harness.transport.dispatchedMessages
        let state = await harness.engine.currentState()
        XCTAssertTrue(dispatched.isEmpty, "Draft MUST NOT dispatch after audio route disconnect")
        XCTAssertEqual(state.phase, .paused(hasDraft: true, undoDiscardDeadline: nil))
        XCTAssertEqual(state.liveDraftText, "Do not send after disconnect")
    }

    /// Finding #5: Disconnect while `.working` silences incoming `.completed` reply until explicit user resume.
    func testDisconnectDuringWorkingSilencesPendingReplyUntilExplicitResume() async {
        let harness = BargeInEngineHarness()
        await harness.engine.startObservingTransport()

        await harness.engine.tapOrb()
        let scribe = harness.scribeFactory.latestSession()
        await scribe.emit(.partial("Run deep analysis"))
        await harness.clock.waitUntil { await harness.engine.currentState().phase == .listening(hasDraft: true) }
        await harness.engine.tapOrb()
        await harness.clock.waitUntil { await harness.transport.dispatchedMessages.count == 1 }
        let msgId = await harness.transport.dispatchedMessages[0].messageId

        await harness.transport.emit(.working(threadId: "thread-planner", runId: "run-work", userMessageId: msgId))
        await harness.clock.waitUntil {
            if case .working = await harness.engine.currentState().phase { return true }
            return false
        }

        // Disconnect earbuds while T3 is `.working`!
        await harness.engine.handleAudioRouteDisconnected()
        let pausedState = await harness.engine.currentState()
        XCTAssertEqual(pausedState.phase, .paused(hasDraft: false, undoDiscardDeadline: nil))

        let earconsBefore = await harness.audioCues.earcons.count
        let narratorBefore = await harness.audioCues.narratorLines.count
        let playCountBefore = await harness.audioIO.playStreamStartCount

        // Delayed remote play/pause callback while suspended MUST also be ignored!
        await harness.engine.handleRemotePlayPauseInterrupt()
        let phaseAfterRemote = await harness.engine.currentState().phase
        XCTAssertEqual(phaseAfterRemote, .paused(hasDraft: false, undoDiscardDeadline: nil))

        // Reply completes while disconnected -> MUST NOT auto-play TTS, earcons, or narrator!
        await harness.transport.emit(.completed(
            threadId: "thread-planner",
            runId: "run-work",
            userMessageId: msgId,
            answerText: "Analysis finished silently while disconnected."
        ))
        // Advancing virtual time alone does not drain the transport's event stream.
        await harness.clock.waitUntil {
            await harness.engine.currentState().bots.first(where: { $0.id == "planner" })?.hasUnreadReply == true
        }
        await harness.clock.advance(by: 0.5)

        let earconsAfter = await harness.audioCues.earcons.count
        let narratorAfter = await harness.audioCues.narratorLines.count
        let playCountAfter = await harness.audioIO.playStreamStartCount
        let silentState = await harness.engine.currentState()
        XCTAssertEqual(earconsAfter, earconsBefore)
        XCTAssertEqual(narratorAfter, narratorBefore)
        XCTAssertEqual(playCountAfter, playCountBefore)
        XCTAssertEqual(silentState.phase, .paused(hasDraft: false, undoDiscardDeadline: nil))
        XCTAssertTrue(silentState.bots.first(where: { $0.id == "planner" })?.hasUnreadReply == true)

        // Explicit user tap resumes and plays the held reply!
        await harness.ttsClient.setHoldStreamsOpen(true)
        await harness.engine.tapOrb()
        await harness.clock.waitUntil {
            await harness.engine.currentState().phase == .speaking(replyId: "reply-run-work")
                && harness.clock.hasPendingSleepers
        }
        await harness.clock.advance(by: 0.15)
        await harness.clock.waitUntil { await harness.audioIO.playStreamStartCount == playCountBefore + 1 }
    }

    /// Finding #7: `AudioRouteClassifier` uses word-boundary matching (never matching `"audi"` inside `"audio"`)
    /// and never routes `.airpods` to a car Bluetooth device (falls back explicitly to `.phone`).
    func testAudioRouteClassifierWordBoundaryCarMatchingAndPrivacySafeFallback() {
        let builtIn = AudioPortDescriptor(uid: "mic-1", name: "iPhone Microphone", kind: .builtInMic)
        let carAudio = AudioPortDescriptor(uid: "car-1", name: "Car Audio", kind: .carAudio)
        let btGenericAudio = AudioPortDescriptor(uid: "bt-1", name: "Bluetooth Audio", kind: .bluetoothHFP)
        let audiCar = AudioPortDescriptor(uid: "car-2", name: "Audi MMI", kind: .bluetoothHFP)
        let porscheCar = AudioPortDescriptor(uid: "car-3", name: "Porsche HandsFree", kind: .bluetoothHFP)
        let carPlayPort = AudioPortDescriptor(uid: "car-4", name: "CarPlay", kind: .bluetoothHFP)
        let airpodsPro = AudioPortDescriptor(uid: "ap-1", name: "AirPods Pro", kind: .bluetoothHFP)
        let wiredHeadset = AudioPortDescriptor(uid: "hs-1", name: "Headset Microphone", kind: .headsetMic)

        XCTAssertEqual(AudioRouteClassifier.classifyPort(builtIn), .phone)
        XCTAssertEqual(AudioRouteClassifier.classifyPort(carAudio), .car)
        XCTAssertEqual(AudioRouteClassifier.classifyPort(btGenericAudio), .unknown, "'Bluetooth Audio' must NEVER match 'audi'")
        XCTAssertEqual(AudioRouteClassifier.classifyPort(audiCar), .car)
        XCTAssertEqual(AudioRouteClassifier.classifyPort(porscheCar), .car)
        XCTAssertEqual(AudioRouteClassifier.classifyPort(carPlayPort), .car)
        XCTAssertEqual(AudioRouteClassifier.classifyPort(airpodsPro), .airpods)
        XCTAssertEqual(AudioRouteClassifier.classifyPort(wiredHeadset), .airpods)

        // When only Car + iPhone are connected, selecting `.airpods` MUST fall back to `.phone` (NEVER Car)!
        let carOnlyResolution = AudioRouteClassifier.resolveInput(
            for: .airpods,
            from: [builtIn, carAudio, porscheCar, btGenericAudio]
        )
        XCTAssertEqual(carOnlyResolution.effectiveRoute, .phone)
        XCTAssertEqual(carOnlyResolution.selectedInput, builtIn)

        // When only AirPods + iPhone are connected, selecting `.car` MUST fall back to `.phone` (NEVER AirPods)!
        let airpodsOnlyResolution = AudioRouteClassifier.resolveInput(
            for: .car,
            from: [builtIn, airpodsPro, wiredHeadset]
        )
        XCTAssertEqual(airpodsOnlyResolution.effectiveRoute, .phone)
        XCTAssertEqual(airpodsOnlyResolution.selectedInput, builtIn)

        // When both are connected, each preference selects strictly its own port!
        let bothInputs = [builtIn, porscheCar, airpodsPro]
        XCTAssertEqual(AudioRouteClassifier.resolveInput(for: .airpods, from: bothInputs).selectedInput, airpodsPro)
        XCTAssertEqual(AudioRouteClassifier.resolveInput(for: .car, from: bothInputs).selectedInput, porscheCar)
        XCTAssertEqual(AudioRouteClassifier.resolveInput(for: .phone, from: bothInputs).selectedInput, builtIn)
    }

    /// Finding #8: `afterBargeIn` MUST NOT leak across stop into a fresh session.
    func testAfterBargeInDoesNotLeakIntoFreshSession() async {
        let harness = BargeInEngineHarness(gatekeeper: JevTurnEndGatekeeper(apiKey: ""))
        await harness.engine.startObservingTransport()

        // 1. Trigger a real barge-in during speaking (sets afterBargeIn = true)
        await harness.engine.tapOrb()
        let scribe1 = harness.scribeFactory.latestSession()
        await scribe1.emit(.partial("Read summary"))
        await harness.clock.waitUntil { await harness.engine.currentState().phase == .listening(hasDraft: true) }
        await harness.engine.tapOrb()
        await harness.clock.waitUntil { await harness.transport.dispatchedMessages.count == 1 }
        let msgId = await harness.transport.dispatchedMessages[0].messageId

        await harness.ttsClient.setHoldStreamsOpen(true)
        await harness.transport.emit(.completed(
            threadId: "thread-planner",
            runId: "run-leak",
            userMessageId: msgId,
            answerText: "Summary paragraph."
        ))
        await harness.clock.waitUntil {
            await harness.engine.currentState().phase == .speaking(replyId: "reply-run-leak")
                && harness.clock.hasPendingSleepers
        }
        await harness.clock.advance(by: 0.15)
        await harness.clock.waitUntil { await harness.audioIO.bargeInStartCount == 1 }

        await harness.engine.handleBargeInSpeechConfirmed(bufferedPCM: [Data([1, 2])])
        let afterBargePhase = await harness.engine.currentState().phase
        XCTAssertEqual(afterBargePhase, .listening(hasDraft: false))

        // 2. Stop session cleanly -> must clear `afterBargeIn`!
        await harness.engine.stopSession(preserveDraft: false)
        let idlePhase = await harness.engine.currentState().phase
        XCTAssertEqual(idlePhase, .idle)

        // 3. Start a FRESH session and say "stop" -> must NOT trigger stopOnly (draft retained)!
        await harness.engine.tapOrb()
        let freshScribe = harness.scribeFactory.latestSession()
        await freshScribe.emit(.partial("stop"))
        await harness.clock.waitUntil { await harness.engine.currentState().liveDraftText == "stop" }

        await harness.clock.advance(by: 1.5) // > 1.2 s brisk silence threshold

        let freshState = await harness.engine.currentState()
        XCTAssertEqual(freshState.phase, .listening(hasDraft: true), "Fresh session must NOT stopOnly on 'stop'")
        XCTAssertEqual(freshState.liveDraftText, "stop")
    }

    /// Finding #10: Switching mid-session to a bot with a parked draft (when not listening) enters `.paused`
    /// and deactivates the audio session (tearing down remote command targets cleanly).
    func testSwitchingToBotWithParkedDraftAfterAnnouncementDeactivatesAudio() async {
        let harness = BargeInEngineHarness()
        await harness.engine.startObservingTransport()

        // Create a parked draft on Journal
        await harness.engine.selectBot(id: "journal")
        await harness.engine.tapOrb()
        let journalScribe = harness.scribeFactory.latestSession()
        await journalScribe.emit(.partial("Parked journal thought"))
        await harness.clock.waitUntil { await harness.engine.currentState().phase == .listening(hasDraft: true) }

        // Switch to Planner (parks Journal draft), send turn, wait for Planner speaking
        await harness.engine.selectBot(id: "planner")
        let plannerScribe = harness.scribeFactory.latestSession()
        await plannerScribe.emit(.partial("Quick question"))
        await harness.clock.waitUntil { await harness.engine.currentState().phase == .listening(hasDraft: true) }
        await harness.engine.tapOrb()
        await harness.clock.waitUntil { await harness.transport.dispatchedMessages.count == 1 }
        let msgId = await harness.transport.dispatchedMessages[0].messageId

        let playsBefore = await harness.audioIO.playStreamStartCount
        await harness.ttsClient.setHoldStreamsOpen(true)
        await harness.transport.emit(.completed(
            threadId: "thread-planner",
            runId: "run-parked",
            userMessageId: msgId,
            answerText: "Planner answer."
        ))
        await harness.clock.waitUntil {
            await harness.engine.currentState().phase == .speaking(replyId: "reply-run-parked")
                && harness.clock.hasPendingSleepers
        }
        await harness.clock.advance(by: 0.15)
        await harness.clock.waitUntil { await harness.audioIO.playStreamStartCount == playsBefore + 1 }

        // Switch back to Journal while Planner is `.speaking` (not listening) -> announces Journal, enters `.paused(hasDraft: true)`, AND deactivates audio!
        let deactivatesBefore = await harness.audioIO.deactivateCount
        await harness.ttsClient.setHoldStreamsOpen(false)
        await harness.engine.selectBot(id: "journal")

        let pausedJournal = await harness.engine.currentState()
        let deactivatesAfter = await harness.audioIO.deactivateCount
        XCTAssertEqual(pausedJournal.activeBot?.id, "journal")
        XCTAssertEqual(pausedJournal.phase, .paused(hasDraft: true, undoDiscardDeadline: nil))
        XCTAssertEqual(pausedJournal.liveDraftText, "Parked journal thought")
        XCTAssertEqual(deactivatesAfter, deactivatesBefore + 1, "Entering .paused after announcement MUST deactivate audio & remote commands")
    }

    /// Finding #11: `AudioRouteOverrideTracker` separates persisted default from temporary override
    /// and clears the override ONLY when the actual connected hardware port set changes.
    func testAudioRouteOverrideTrackerLifetimeAcrossCategoryVsHardwareChanges() {
        let builtIn = AudioPortDescriptor(uid: "mic-1", name: "iPhone Microphone", kind: .builtInMic)
        let speaker = AudioPortDescriptor(uid: "spk-1", name: "Speaker", kind: .builtInSpeaker)
        let airpods = AudioPortDescriptor(uid: "ap-1", name: "AirPods Pro", kind: .bluetoothHFP)
        let car = AudioPortDescriptor(uid: "car-1", name: "Car Audio", kind: .carAudio)

        var tracker = AudioRouteOverrideTracker(
            defaultPreference: .phone,
            initialHardwarePorts: [builtIn, speaker, airpods]
        )
        XCTAssertEqual(tracker.effectivePreference, .phone)

        // User picks AirPods from route menu -> temporary override sticks!
        tracker.applyTemporaryOverride(.airpods)
        XCTAssertEqual(tracker.effectivePreference, .airpods)
        XCTAssertEqual(tracker.defaultPreference, .phone)

        // Category reconfiguration with identical hardware ports -> temporary override MUST stick!
        let changedOnCategoryReconfig = tracker.updateConnectedPorts([builtIn, speaker, airpods])
        XCTAssertFalse(changedOnCategoryReconfig)
        XCTAssertEqual(tracker.effectivePreference, .airpods)

        // Actual hardware change (AirPods unplugged or Car plugged in) -> temporary override clears back to `.phone`!
        let changedOnHardwareChange = tracker.updateConnectedPorts([builtIn, speaker, car])
        XCTAssertTrue(changedOnHardwareChange)
        XCTAssertNil(tracker.temporaryOverride)
        XCTAssertEqual(tracker.effectivePreference, .phone)
    }
}

// MARK: - Local Test Doubles for Barge-In Engine Integration Tests

private final class BargeInFakeClock: VoiceClock, @unchecked Sendable {
    private struct Sleeper {
        let id: UUID
        let deadline: Date
        let continuation: CheckedContinuation<Void, Error>
    }

    private let lock = NSLock()
    private var currentTime = Date(timeIntervalSince1970: 1_700_000_000)
    private var sleepers: [Sleeper] = []

    var now: Date { lock.withLock { currentTime } }
    var hasPendingSleepers: Bool { lock.withLock { !sleepers.isEmpty } }

    func sleep(for duration: TimeInterval) async throws {
        guard duration > 0 else { return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.lock()
                if Task.isCancelled {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                let deadline = currentTime.addingTimeInterval(duration)
                sleepers.append(Sleeper(id: id, deadline: deadline, continuation: continuation))
                sleepers.sort { $0.deadline < $1.deadline }
                lock.unlock()
            }
        } onCancel: {
            self.cancelSleeper(id: id)
        }
    }

    private func cancelSleeper(id: UUID) {
        let removed: Sleeper? = lock.withLock {
            guard let idx = sleepers.firstIndex(where: { $0.id == id }) else { return nil }
            return sleepers.remove(at: idx)
        }
        removed?.continuation.resume(throwing: CancellationError())
    }

    func advance(by seconds: TimeInterval) async {
        let target = lock.withLock { currentTime.addingTimeInterval(seconds) }
        while true {
            await settleTasks()
            let nextDue: Sleeper? = lock.withLock {
                guard let first = sleepers.first, first.deadline <= target else {
                    currentTime = target
                    return nil
                }
                currentTime = first.deadline
                return sleepers.removeFirst()
            }
            guard let nextDue else { break }
            nextDue.continuation.resume()
            await settleTasks()
        }
        await settleTasks()
    }

    func settleTasks(iterations: Int = 20) async {
        for _ in 0..<iterations {
            await Task.yield()
        }
    }

    func waitUntil(
        timeoutSeconds: TimeInterval = 1.0,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ predicate: () async -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if await predicate() { return }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        let finalResult = await predicate()
        XCTAssertTrue(finalResult, "Timed out waiting for condition", file: file, line: line)
    }
}

private actor BargeInFakeAudioIO: VoiceAudioIO {
    private(set) var isCapturing = false
    private(set) var playStreamStartCount = 0
    private(set) var stopPlaybackCount = 0
    private(set) var deactivateCount = 0
    private(set) var bargeInStartCount = 0
    private(set) var bargeInStopCount = 0
    private(set) var duckedStates: [Bool] = []
    private(set) var latestBargeInCallback: (@Sendable ([Data]) -> Void)?
    private var immediateLiveChunk: Data?
    private var pendingHandoffChunks: [Data] = []
    private var liveCaptureSink: (@Sendable (Data) -> Void)?

    func setImmediateLiveChunkOnCapture(_ chunk: Data?) {
        immediateLiveChunk = chunk
    }

    func setPendingHandoffChunks(_ chunks: [Data]) {
        pendingHandoffChunks = chunks
    }

    func emitLiveCapturePCM(_ chunk: Data) {
        liveCaptureSink?(chunk)
    }

    func startCapture(onPCM16k: @escaping @Sendable (Data) -> Void) async throws {
        isCapturing = true
        liveCaptureSink = onPCM16k
        let handoff = pendingHandoffChunks
        pendingHandoffChunks = []
        for chunk in handoff {
            onPCM16k(chunk)
        }
        if let chunk = immediateLiveChunk {
            onPCM16k(chunk)
        }
    }

    func stopCapture() async {
        isCapturing = false
        liveCaptureSink = nil
    }

    func playPCM24kStream(_ stream: AsyncThrowingStream<Data, Error>) async throws {
        playStreamStartCount += 1
        for try await _ in stream {
            if Task.isCancelled { throw CancellationError() }
        }
    }

    func stopPlayback() async {
        stopPlaybackCount += 1
    }

    func deactivateSession() async {
        isCapturing = false
        liveCaptureSink = nil
        deactivateCount += 1
    }

    func setPlaybackDucking(_ ducked: Bool) async {
        duckedStates.append(ducked)
    }

    func startBargeInMonitoring(
        enabled: Bool,
        onConfirmed: @escaping @Sendable ([Data]) -> Void
    ) async {
        if enabled {
            bargeInStartCount += 1
            latestBargeInCallback = onConfirmed
        }
    }

    func stopBargeInMonitoring() async {
        bargeInStopCount += 1
    }
}

private actor BargeInFakeAudioCueSink: AudioCueSink {
    private(set) var earcons: [AudioEarcon] = []
    private(set) var narratorLines: [String] = []

    func playEarcon(_ earcon: AudioEarcon) async { earcons.append(earcon) }
    func playSoftTick() async {}
    func speakNarrator(_ text: String) async { narratorLines.append(text) }
    func stopNarrator() async {}
}

private actor BargeInFakeScribeSession: ScribeSessionProtocol {
    private var continuation: AsyncStream<ScribeEvent>.Continuation?
    private(set) var sentAudioChunks: [Data] = []
    private(set) var stopped = false
    private let suspendStart: Bool
    private let suspendCommit: Bool
    private var startWaiter: CheckedContinuation<Void, Never>?
    private var commitWaiter: CheckedContinuation<Void, Never>?
    private(set) var isWaitingOnStart = false
    private(set) var isWaitingOnCommit = false

    init(suspendStart: Bool = false, suspendCommit: Bool = false) {
        self.suspendStart = suspendStart
        self.suspendCommit = suspendCommit
    }

    func makeEventStream() -> AsyncStream<ScribeEvent> {
        AsyncStream { continuation in
            self.continuation = continuation
        }
    }

    func start() async throws {
        if suspendStart {
            isWaitingOnStart = true
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                startWaiter = cont
            }
            isWaitingOnStart = false
        }
        continuation?.yield(.connected)
    }

    func resumeStart() {
        startWaiter?.resume()
        startWaiter = nil
    }

    func sendAudio(_ pcm16kMono: Data) async {
        sentAudioChunks.append(pcm16kMono)
    }

    func commit() async {
        if suspendCommit {
            isWaitingOnCommit = true
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                commitWaiter = cont
            }
            isWaitingOnCommit = false
            return
        }
        continuation?.yield(.committed(""))
    }

    func resumeCommit() {
        continuation?.yield(.committed(""))
        commitWaiter?.resume()
        commitWaiter = nil
    }

    func stop() async {
        stopped = true
        resumeStart()
        resumeCommit()
        continuation?.finish()
    }

    func emit(_ event: ScribeEvent) {
        continuation?.yield(event)
    }
}

private final class BargeInFakeScribeFactory: ScribeSessionFactory, @unchecked Sendable {
    private let lock = NSLock()
    private var sessions: [BargeInFakeScribeSession] = []
    private var _suspendNextStart = false
    private var _suspendNextCommit = false

    var suspendNextStart: Bool {
        get { lock.withLock { _suspendNextStart } }
        set { lock.withLock { _suspendNextStart = newValue } }
    }

    var suspendNextCommit: Bool {
        get { lock.withLock { _suspendNextCommit } }
        set { lock.withLock { _suspendNextCommit = newValue } }
    }

    var sessionCount: Int {
        lock.withLock { sessions.count }
    }

    func makeSession() -> any ScribeSessionProtocol {
        let (holdStart, holdCommit): (Bool, Bool) = lock.withLock {
            let s = _suspendNextStart
            let c = _suspendNextCommit
            _suspendNextStart = false
            _suspendNextCommit = false
            return (s, c)
        }
        let session = BargeInFakeScribeSession(suspendStart: holdStart, suspendCommit: holdCommit)
        lock.withLock { sessions.append(session) }
        return session
    }

    func latestSession() -> BargeInFakeScribeSession {
        lock.withLock {
            guard let last = sessions.last else {
                fatalError("Expected at least one Scribe session")
            }
            return last
        }
    }
}

private actor BargeInFakeTTSClient: TTSStreamClient {
    private(set) var cancelCount = 0
    private var holdStreamsOpen = false
    private var continuations: [AsyncThrowingStream<Data, Error>.Continuation] = []

    func setHoldStreamsOpen(_ hold: Bool) {
        holdStreamsOpen = hold
    }

    func synthesizeStream(text: String, voiceId: String) async throws -> AsyncThrowingStream<Data, Error> {
        let hold = holdStreamsOpen
        let (stream, continuation) = AsyncThrowingStream<Data, Error>.makeStream()
        continuation.yield(Data([0, 0, 1, 0]))
        if hold {
            continuations.append(continuation)
        } else {
            continuation.finish()
        }
        return stream
    }

    func cancelAll() async {
        cancelCount += 1
        let active = continuations
        continuations.removeAll()
        for cont in active {
            cont.finish(throwing: CancellationError())
        }
    }
}

private actor BargeInFakeT3Transport: T3VoiceTransport {
    struct Dispatched: Sendable, Equatable {
        let threadId: String
        let text: String
        let commandId: String
        let messageId: String
    }

    private(set) var isConnected = true
    private(set) var disconnectCount = 0
    private(set) var dispatchedMessages: [Dispatched] = []
    private var continuation: AsyncStream<T3RunEvent>.Continuation?

    func connect() async throws { isConnected = true }
    func disconnect() async {
        disconnectCount += 1
        isConnected = false
    }
    func reconnectAndResubscribe() async throws { isConnected = true }
    func subscribeThread(threadId: String, afterSequence: Int?) async throws -> String { "sub-\(threadId)" }
    func waitUntilSynchronized(threadId: String) async throws {}

    func dispatchUserMessage(
        threadId: String,
        text: String,
        commandId: String,
        messageId: String
    ) async throws -> T3DispatchResult {
        dispatchedMessages.append(Dispatched(threadId: threadId, text: text, commandId: commandId, messageId: messageId))
        return T3DispatchResult(commandId: commandId, messageId: messageId, sequence: dispatchedMessages.count)
    }

    func makeEventStream() -> AsyncStream<T3RunEvent> {
        AsyncStream { continuation in
            self.continuation = continuation
        }
    }

    func emit(_ event: T3RunEvent) {
        continuation?.yield(event)
    }
}

private struct BargeInOnlineProbe: ReachabilityProbe {
    func check() async -> ReachabilityStatus { .online }
}

private struct BargeInEngineHarness {
    let clock = BargeInFakeClock()
    let audioIO = BargeInFakeAudioIO()
    let audioCues = BargeInFakeAudioCueSink()
    let scribeFactory = BargeInFakeScribeFactory()
    let ttsClient = BargeInFakeTTSClient()
    let transport = BargeInFakeT3Transport()
    let engine: VoiceSessionEngine

    init(
        gatekeeper: any TurnEndGatekeeper = ExplicitOnlyGatekeeper(),
        bargeInEnabled: Bool = true
    ) {
        self.engine = VoiceSessionEngine(
            bots: [
                BotProfile(
                    id: "planner",
                    name: "Planner",
                    threadId: "thread-planner",
                    environmentId: "env-test",
                    voiceId: "voice-planner",
                    accentHex: "#3B82F6",
                    turnPolicy: .brisk,
                    pinned: true
                ),
                BotProfile(
                    id: "journal",
                    name: "Journal",
                    threadId: "thread-journal",
                    environmentId: "env-test",
                    voiceId: "voice-journal",
                    accentHex: "#10B981",
                    turnPolicy: .patient,
                    pinned: true
                ),
                BotProfile(
                    id: "support",
                    name: "Support",
                    threadId: "thread-support",
                    environmentId: "env-test",
                    voiceId: "voice-support",
                    accentHex: "#F59E0B",
                    turnPolicy: .brisk,
                    pinned: true
                ),
            ],
            initialBotId: "planner",
            actionButtonDefaultBotId: "planner",
            clock: clock,
            scribeFactory: scribeFactory,
            transport: transport,
            ttsClient: ttsClient,
            audioCues: audioCues,
            audioIO: audioIO,
            reachabilityProbe: BargeInOnlineProbe(),
            gatekeeper: gatekeeper,
            bargeInEnabled: bargeInEnabled
        )
    }
}

final class QuickAudioRouteTests: XCTestCase {
    func testCompactRoutes() {
        func port(_ kind: AudioPortKind, _ name: String) -> AudioPortDescriptor {
            .init(uid: kind.rawValue + name, name: name, kind: kind)
        }
        let phone = port(.builtInMic, "iPhone Microphone")
        let usb = port(.usbAudio, "USB Audio Device")
        let speaker = port(.builtInSpeaker, "Phone Speaker")
        for (device, title) in [("Dre’s AirPods Pro 3", "AirPods"), ("Generic", "Bluetooth")] {
            let output = port(.bluetoothA2DP, device)
            let headset = port(.bluetoothHFP, device)
            func route(_ out: AudioPortDescriptor, _ input: AudioPortDescriptor?) -> AudioRouteSnapshot {
                .init(preference: .phone, availableRoutes: [.phone], activeDescription: out.name,
                      activeOutput: out, inputs: [phone, headset, usb, port(.usbAudio, "USB 2")], activeInput: input)
            }
            XCTAssertEqual(route(output, headset).compactLabel, title)
            XCTAssertEqual(route(output, phone).compactLabel, title + " + iPhone")
            XCTAssertEqual(route(output, usb).compactLabel, title + " + USB Mic")
            XCTAssertEqual(route(output, usb).quickChoices.map(\.title), ["Speaker", title, title + " + iPhone", title + " + USB Mic", "Speaker + USB Mic"])
            XCTAssertEqual(route(speaker, phone).compactLabel, "Speaker")
            XCTAssertEqual(route(speaker, usb).compactLabel, "Speaker + USB Mic")
            XCTAssertEqual(route(speaker, nil).compactLabel, "Speaker · Mic off")
            let fromSpeaker = route(speaker, phone).quickChoices
            XCTAssertEqual(fromSpeaker.map(\.title), route(output, usb).quickChoices.map(\.title))
            let mixed = fromSpeaker.first { $0.title == title + " + USB Mic" }
            XCTAssertEqual(mixed?.headset, headset.uid)
            XCTAssertEqual(mixed?.mic, usb.uid)
        }
    }
}
