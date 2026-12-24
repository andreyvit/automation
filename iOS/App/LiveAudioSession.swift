import AutomationMobileCore
import AVFAudio
import CoreMedia
import Foundation
import MediaPlayer
import os
import SoundAnalysis

enum LiveAudioError: Error, LocalizedError {
    case invalidInputFormat
    case converterCreationFailed
    case invalidPCMBuffer

    var errorDescription: String? {
        switch self {
        case .invalidInputFormat:
            return "No active microphone input format detected."
        case .converterCreationFailed:
            return "Could not initialize 16 kHz PCM audio converter."
        case .invalidPCMBuffer:
            return "Failed to allocate PCM playback buffer."
        }
    }
}

/// Thread-safe accumulator that resamples hardware mic buffers into 16 kHz mono signed Int16 PCM
/// and emits fixed-size chunks for `ScribeLiveSession` or `BargeInStateMachine`.
///
/// Supports atomic sink switching (`switchSink`) without dropping `AVAudioConverter` state or
/// buffered remainder bytes so barge-in -> live capture handoff loses ZERO samples.
/// Explicitly non-MainActor so Core Audio realtime / analysis threads never hit `_checkExpectedExecutor`.
private final class PCM16kConverterTap: @unchecked Sendable {
    static let defaultChunkBytes = 3_200 // 100 ms @ 16 kHz mono Int16
    static let bargeInChunkBytes = 2_048 // 64 ms @ 16 kHz mono Int16 (~128 ms 2-frame onset)

    private let lock = NSLock()
    private let converter: AVAudioConverter
    private let targetFormat: AVAudioFormat
    private var targetChunkBytes: Int
    private var onChunk: @Sendable (Data) -> Void
    private var pending = Data()

    init(
        sourceFormat: AVAudioFormat,
        chunkBytes: Int = defaultChunkBytes,
        onChunk: @escaping @Sendable (Data) -> Void
    ) throws {
        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: 16_000,
            channels: 1,
            interleaved: true
        ) else {
            throw LiveAudioError.converterCreationFailed
        }
        guard let converter = AVAudioConverter(from: sourceFormat, to: targetFormat) else {
            throw LiveAudioError.converterCreationFailed
        }
        self.converter = converter
        self.targetFormat = targetFormat
        self.targetChunkBytes = max(2, chunkBytes - (chunkBytes % 2))
        self.onChunk = onChunk
    }

    /// Atomically replaces the output sink and chunk size while keeping the exact `AVAudioConverter`
    /// and any partial remainder bytes in `pending` completely intact.
    func switchSink(chunkBytes: Int, onChunk newSink: @escaping @Sendable (Data) -> Void) {
        let ready: [Data] = lock.withLock {
            targetChunkBytes = max(2, chunkBytes - (chunkBytes % 2))
            onChunk = newSink
            var flushed: [Data] = []
            while pending.count >= targetChunkBytes {
                flushed.append(Data(pending.prefix(targetChunkBytes)))
                pending.removeFirst(targetChunkBytes)
            }
            return flushed
        }
        for chunk in ready {
            newSink(chunk)
        }
    }

    var pendingDuration: TimeInterval {
        lock.withLock { Double(pending.count) / Double(PCMPreRollRingBuffer.bytesPerSecond) }
    }

    func process(inputBuffer: AVAudioPCMBuffer) {
        let ratio = targetFormat.sampleRate / max(1, inputBuffer.format.sampleRate)
        let outputCapacity = AVAudioFrameCount(max(64, ceil(Double(inputBuffer.frameLength) * ratio) + 32))
        guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outputCapacity) else {
            return
        }

        final class InputState: @unchecked Sendable {
            var consumed = false
            let buffer: AVAudioPCMBuffer
            init(buffer: AVAudioPCMBuffer) {
                self.buffer = buffer
            }
        }
        let state = InputState(buffer: inputBuffer)
        var error: NSError?
        let status = converter.convert(to: outputBuffer, error: &error) { _, outStatus in
            if state.consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            state.consumed = true
            outStatus.pointee = .haveData
            return state.buffer
        }

        guard error == nil,
              status == .haveData || status == .inputRanDry,
              outputBuffer.frameLength > 0,
              let int16Data = outputBuffer.int16ChannelData else {
            return
        }

        let byteCount = Int(outputBuffer.frameLength) * MemoryLayout<Int16>.size
        let fresh = Data(bytes: int16Data[0], count: byteCount)

        let (readyChunks, sink): ([Data], @Sendable (Data) -> Void) = lock.withLock {
            pending.append(fresh)
            var chunks: [Data] = []
            while pending.count >= targetChunkBytes {
                chunks.append(Data(pending.prefix(targetChunkBytes)))
                pending.removeFirst(targetChunkBytes)
            }
            return (chunks, onChunk)
        }

        for chunk in readyChunks {
            sink(chunk)
        }
    }
}

/// Non-MainActor, lock-safe wrapper around `AdaptiveRMSOnsetDetector` for live microphone capture.
/// Fires `onSpeechOnset` on rising speech onset edges so `VoiceSessionEngine` immediately cancels
/// `.grace`, `.holding`, or in-flight gatekeeper evaluations when the user resumes speaking.
private final class CaptureOnsetDetectorBox: @unchecked Sendable {
    private let lock = NSLock()
    // Compare level spikes against local speech activity before tuning send policy.
    // Only the fraction of voiced frames is logged. Neither detector retains recordings.
    private let voiceActivity = BackgroundSpeechDetector()
    private var detector = AdaptiveRMSOnsetDetector()
    private var wasTriggered = false
    private let onSpeechOnset: @Sendable () -> Void

    init(onSpeechOnset: @escaping @Sendable () -> Void) {
        self.onSpeechOnset = onSpeechOnset
    }

    func process(pcm16kMono: Data) {
        var voicedFraction: Double?
        let shouldNotify: Bool = lock.withLock {
            let activity = voiceActivity?.process(pcm16kMono, endingAt: Date())
            if case let .speechClassification(confidence, _, _)? = activity {
                voicedFraction = confidence
            }
            let result = detector.process(pcm16kMono: pcm16kMono, isSpeechActive: wasTriggered)
            if result.triggeredOnset {
                let risingEdge = !wasTriggered
                wasTriggered = true
                return risingEdge
            } else {
                wasTriggered = false
                return false
            }
        }
        if shouldNotify {
            onSpeechOnset()
            if let voicedFraction {
                VoiceDiagnostics.record("onset.voicedPercent", String(Int((100 * voicedFraction).rounded())))
            }
        }
    }
}

/// Non-MainActor `SoundAnalysis` observer bridge.
/// Delivers `"speech"` confidence scores and runtime errors off the main actor without risking Swift 6 executor traps.
private final class SpeechAnalysisObserver: NSObject, SNResultsObserving, @unchecked Sendable {
    private let onSpeechConfidence: @Sendable (Double, Double, Double) -> Void
    private let onFailure: @Sendable (Error) -> Void

    init(
        onSpeechConfidence: @escaping @Sendable (Double, Double, Double) -> Void,
        onFailure: @escaping @Sendable (Error) -> Void
    ) {
        self.onSpeechConfidence = onSpeechConfidence
        self.onFailure = onFailure
        super.init()
    }

    func request(_ request: any SNRequest, didProduce result: any SNResult) {
        guard let classificationResult = result as? SNClassificationResult else { return }
        if let speech = classificationResult.classification(forIdentifier: "speech") {
            let window = classificationResult.timeRange
            onSpeechConfidence(speech.confidence, window.start.seconds, window.end.seconds)
        }
    }

    func request(_ request: any SNRequest, didFailWithError error: any Error) {
        onFailure(error)
    }

    func requestDidComplete(_ request: any SNRequest) {}
}

/// Lock-protected callback container so Core Audio / MediaPlayer / NotificationCenter threads
/// can safely read callbacks without ever hopping to `@MainActor`.
private final class AudioSessionCallbacksBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _onRemotePlayPause: (@Sendable () -> Void)?
    private var _onRouteDisconnected: (@Sendable () -> Void)?
    private var _onRouteChanged: (@Sendable (AudioRouteSnapshot) -> Void)?

    func setCallbacks(
        onRemotePlayPause: (@Sendable () -> Void)?,
        onRouteDisconnected: (@Sendable () -> Void)?,
        onRouteChanged: (@Sendable (AudioRouteSnapshot) -> Void)?
    ) {
        lock.withLock {
            _onRemotePlayPause = onRemotePlayPause
            _onRouteDisconnected = onRouteDisconnected
            _onRouteChanged = onRouteChanged
        }
    }

    var onRemotePlayPause: (@Sendable () -> Void)? {
        lock.withLock { _onRemotePlayPause }
    }

    var onRouteDisconnected: (@Sendable () -> Void)? {
        lock.withLock { _onRouteDisconnected }
    }

    var onRouteChanged: (@Sendable (AudioRouteSnapshot) -> Void)? {
        lock.withLock { _onRouteChanged }
    }
}

/// Manages `MPRemoteCommandCenter` targets and `MPNowPlayingInfoCenter` without inheriting `@MainActor`.
/// Rejects any delayed MediaPlayer callbacks once deactivated.
private final class RemoteMediaControlBridge: @unchecked Sendable {
    private let lock = NSLock()
    private var isConfigured = false
    private var toggleTarget: Any?
    private var playTarget: Any?
    private var pauseTarget: Any?

    func activateForPlayback(
        title: String,
        onPlayPause: @escaping @Sendable () -> Void
    ) {
        lock.withLock {
            let commandCenter = MPRemoteCommandCenter.shared()
            if !isConfigured {
                commandCenter.togglePlayPauseCommand.isEnabled = true
                commandCenter.playCommand.isEnabled = true
                commandCenter.pauseCommand.isEnabled = true

                toggleTarget = commandCenter.togglePlayPauseCommand.addTarget { [weak self] _ in
                    guard let self, self.isCurrentlyConfigured() else { return .commandFailed }
                    onPlayPause()
                    return .success
                }
                playTarget = commandCenter.playCommand.addTarget { [weak self] _ in
                    guard let self, self.isCurrentlyConfigured() else { return .commandFailed }
                    onPlayPause()
                    return .success
                }
                pauseTarget = commandCenter.pauseCommand.addTarget { [weak self] _ in
                    guard let self, self.isCurrentlyConfigured() else { return .commandFailed }
                    onPlayPause()
                    return .success
                }
                isConfigured = true
            }
        }

        let center = MPNowPlayingInfoCenter.default()
        center.nowPlayingInfo = [
            MPMediaItemPropertyTitle: title,
            MPNowPlayingInfoPropertyIsLiveStream: true,
            MPNowPlayingInfoPropertyPlaybackRate: 1.0,
        ]
        center.playbackState = .playing
    }

    func clearNowPlayingOnly() {
        let center = MPNowPlayingInfoCenter.default()
        center.nowPlayingInfo = nil
        center.playbackState = .stopped
    }

    func deactivateAll() {
        lock.withLock {
            isConfigured = false
            let commandCenter = MPRemoteCommandCenter.shared()
            if let token = toggleTarget {
                commandCenter.togglePlayPauseCommand.removeTarget(token)
                toggleTarget = nil
            }
            if let token = playTarget {
                commandCenter.playCommand.removeTarget(token)
                playTarget = nil
            }
            if let token = pauseTarget {
                commandCenter.pauseCommand.removeTarget(token)
                pauseTarget = nil
            }
            commandCenter.togglePlayPauseCommand.isEnabled = false
            commandCenter.playCommand.isEnabled = false
            commandCenter.pauseCommand.isEnabled = false
        }

        let center = MPNowPlayingInfoCenter.default()
        center.nowPlayingInfo = nil
        center.playbackState = .stopped
    }

    private func isCurrentlyConfigured() -> Bool {
        lock.withLock { isConfigured }
    }
}

/// Coordinates a single shared `AVAudioEngine` with hardware Voice Processing AEC,
/// explicit word-boundary-safe audio route management (`Phone · Car · AirPods`),
/// continuous zero-drop two-stage `SoundAnalysis` voice barge-in during TTS playback,
/// `MPRemoteCommandCenter` + Now Playing backup, `AVAudioEngineConfigurationChange` recovery,
/// and immediate pause/teardown on earbud/headset disconnect.
final class LiveAudioSession: VoiceAudioIO, AudioInput, @unchecked Sendable {
    private enum TapMode {
        case none
        case capture
        case bargeInMonitor
        case bargeInHandoff
    }

    private static let logger = Logger(
        subsystem: "com.tarantsov.automation.mobile",
        category: "LiveAudioSession"
    )

    private let queue = DispatchQueue(label: "com.tarantsov.automation.mobile.LiveAudioSession")
    private let analysisQueue = DispatchQueue(
        label: "com.tarantsov.automation.mobile.BargeInAnalysis",
        qos: .userInitiated
    )
    private let callbacks = AudioSessionCallbacksBox()
    private let remoteMedia = RemoteMediaControlBridge()

    // Owned exclusively on `queue`
    private var engine: AVAudioEngine?
    static let speedKey = "mobile.speakingSpeedTenths"
    static let defaultSpeedTenths = 15
    private var speechTempo: AVAudioUnitTimePitch?
    private var requestedSpeed: Float?
    private var playbackClock = SpeechPlaybackClock()
    private var finalSpeechPosition: Double?
    private var playbackDrain: BufferDrainTracker?
    private var playbackStart: Date?
    private var coldStart = true
    private var lastRoute: [String] = []

    func setSpeakingSpeed(tenths: Int) {
        queue.async { [self] in
            let rate = Float(min(20, max(5, tenths))) / 10
            requestedSpeed = rate
            speechTempo?.rate = rate
        }
    }

    private var ttsPlayerNode: AVAudioPlayerNode?
    private var earconPlayerNode: AVAudioPlayerNode?
    private var isAudioSessionActive = false
    private var isPlayingTTS = false
    private var tapMode: TapMode = .none
    private var activeConverterTap: PCM16kConverterTap?
    private var activeCaptureSink: (@Sendable (Data) -> Void)?
    private var activeBargeInConfirmedHandler: (@Sendable ([Data]) -> Void)?
    private var activeMonitorGeneration: UInt64 = 0
    private var playbackGeneration: UInt64 = 0
    private var duckRampGeneration: UInt64 = 0
    private var routeOverrideTracker: AudioRouteOverrideTracker
    private var interruptionObserver: NSObjectProtocol?
    private var routeChangeObserver: NSObjectProtocol?
    private var engineConfigObserver: NSObjectProtocol?

    // Owned exclusively on `analysisQueue`
    private var bargeInGeneration: UInt64 = 0
    private var bargeInStateMachine = BargeInStateMachine(bargeInEnabled: true)
    private var fallbackDetector: BackgroundSpeechDetector?
    private var soundAnalyzer: SNAudioStreamAnalyzer?
    private var speechObserver: SpeechAnalysisObserver?
    private var analyzerOrigin: Date?
    private var firstSampleTime: AVAudioFramePosition?
    private var chunkTime: Date?
    private var confirmTimeoutWorkItem: DispatchWorkItem?

    private let pcm24kFloatFormat: AVAudioFormat = {
        AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000, channels: 1, interleaved: false)!
    }()

    init(initialRoutePreference: AudioRoutePreference = .phone) {
        let initialPorts = Self.currentSessionPortDescriptors().inputs
        self.routeOverrideTracker = AudioRouteOverrideTracker(
            defaultPreference: initialRoutePreference,
            initialHardwarePorts: initialPorts
        )
        installRouteChangeObserver()
    }

    deinit {
        if let observer = interruptionObserver { NotificationCenter.default.removeObserver(observer) }
        if let observer = routeChangeObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = engineConfigObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        remoteMedia.deactivateAll()
    }

    // MARK: - External Callbacks & Route Selection

    func setCallbacks(
        onRemotePlayPause: (@Sendable () -> Void)?,
        onRouteDisconnected: (@Sendable () -> Void)?,
        onRouteChanged: (@Sendable (AudioRouteSnapshot) -> Void)?
    ) {
        callbacks.setCallbacks(
            onRemotePlayPause: onRemotePlayPause,
            onRouteDisconnected: onRouteDisconnected,
            onRouteChanged: onRouteChanged
        )
    }

    func currentRouteSnapshot() -> AudioRouteSnapshot {
        queue.sync {
            makeRouteSnapshotLocked()
        }
    }

    /// Sets the persisted default route preference (e.g. `.phone`).
    func setDefaultRoutePreference(_ preference: AudioRoutePreference) {
        queue.async { [self] in
            routeOverrideTracker.setDefaultPreference(preference)
            if isAudioSessionActive && routeOverrideTracker.temporaryOverride == nil {
                applyAudioRouteLocked()
                rebuildActiveAudioPipelinesForCurrentFormatLocked()
            }
            callbacks.onRouteChanged?(makeRouteSnapshotLocked())
        }
    }

    /// Applies a temporary route override from the route menu that sticks until the actual
    /// connected hardware port set (`kind:uid`) changes.
    func selectRouteOverride(_ preference: AudioRoutePreference) {
        queue.async { [self] in
            if preferredMicID != nil {
                preferredMicID = nil
                try? AVAudioSession.sharedInstance().setPreferredInput(nil)
            }
            routeOverrideTracker.applyTemporaryOverride(preference)
            if isAudioSessionActive {
                applyAudioRouteLocked()
                rebuildActiveAudioPipelinesForCurrentFormatLocked()
            }
            callbacks.onRouteChanged?(makeRouteSnapshotLocked())
        }
    }

    /// Alias for temporary route menu selection.
    func selectRoute(_ preference: AudioRoutePreference) {
        selectRouteOverride(preference)
    }

    // MARK: - AudioInput / VoiceAudioIO Capture

    func start(onPCM16k: @escaping @Sendable (Data) -> Void) async throws {
        try await startCapture(onPCM16k: onPCM16k)
    }

    func stop() async {
        await stopCapture()
    }

    func startCapture(onPCM16k: @escaping @Sendable (Data) -> Void) async throws {
        try await startCapture(onPCM16k: onPCM16k, onLocalSpeechOnset: nil)
    }

    func startCapture(
        onPCM16k: @escaping @Sendable (Data) -> Void,
        onLocalSpeechOnset: (@Sendable () -> Void)?
    ) async throws {
        let liveSink: @Sendable (Data) -> Void
        if let onLocalSpeechOnset {
            let onsetDetector = CaptureOnsetDetectorBox(onSpeechOnset: onLocalSpeechOnset)
            liveSink = { [micMeter] chunk in
                micMeter.consume(chunk)
                onsetDetector.process(pcm16kMono: chunk)
                onPCM16k(chunk)
            }
        } else {
            liveSink = { [micMeter] chunk in micMeter.consume(chunk); onPCM16k(chunk) }
        }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async { [self] in
                do {
                    // Seamless zero-drop barge-in handoff: drain buffered post-confirm chunks AND
                    // atomically switch the converter sink inside ONE serialized `analysisQueue.sync`
                    // block so ZERO PCM frames can arrive in between and get dropped!
                    if tapMode == .bargeInHandoff,
                       let existingConverter = activeConverterTap,
                       let activeEngine = engine,
                       activeEngine.isRunning {
                        analysisQueue.sync {
                            bargeInGeneration &+= 1
                            confirmTimeoutWorkItem?.cancel()
                            confirmTimeoutWorkItem = nil
                            soundAnalyzer?.removeAllRequests()
                            soundAnalyzer = nil
                            speechObserver = nil
                            analyzerOrigin = nil
                            let actions = bargeInStateMachine.handle(.completeHandoff)
                            for action in actions {
                                if case .flushHandoffPCM(let chunks) = action {
                                    for chunk in chunks where !chunk.isEmpty {
                                        onPCM16k(chunk)
                                    }
                                }
                            }
                            existingConverter.switchSink(
                                chunkBytes: PCM16kConverterTap.defaultChunkBytes,
                                onChunk: liveSink
                            )
                        }
                        activeCaptureSink = liveSink
                        activeBargeInConfirmedHandler = nil
                        activeMonitorGeneration = 0
                        tapMode = .capture
                        continuation.resume()
                        return
                    }

                    teardownBargeInAnalyzerAsync()
                    try activateAudioSessionLocked()
                    let activeEngine = try ensureEngineLocked()
                    let inputNode = activeEngine.inputNode

                    if tapMode != .none {
                        inputNode.removeTap(onBus: 0)
                        tapMode = .none
                        activeConverterTap = nil
                    }

                    let inputFormat = inputNode.outputFormat(forBus: 0)
                    guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
                        throw LiveAudioError.invalidInputFormat
                    }

                    let tapConverter = try PCM16kConverterTap(
                        sourceFormat: inputFormat,
                        chunkBytes: PCM16kConverterTap.defaultChunkBytes,
                        onChunk: liveSink
                    )
                    inputNode.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { buffer, _ in
                        tapConverter.process(inputBuffer: buffer)
                    }
                    activeConverterTap = tapConverter
                    activeCaptureSink = liveSink
                    activeBargeInConfirmedHandler = nil
                    tapMode = .capture

                    if !activeEngine.isRunning {
                        activeEngine.prepare()
                        try activeEngine.start()
                    }
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func stopCapture() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { [self] in
                if tapMode == .capture, let activeEngine = engine {
                    activeEngine.inputNode.removeTap(onBus: 0)
                    tapMode = .none
                    activeConverterTap = nil
                    activeCaptureSink = nil
                }
                continuation.resume()
            }
        }
    }

    // MARK: - Two-Stage Voice Barge-In Monitoring

    func setPlaybackDucking(_ ducked: Bool) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { [self] in
                let target: Float = ducked ? BargeInConfig().duckVolume : 1.0
                rampTTSVolumeLocked(to: target)
                continuation.resume()
            }
        }
    }

    // A route change can invalidate the setup we made when creating the engine.
    // Keep tap interruption available if the current graph cannot suppress echo.
    var needsEchoProtection: Bool {
        AudioRouteClassifier.needsEchoProtection(outputs:
            AVAudioSession.sharedInstance().currentRoute.outputs.map(Self.makePortDescriptor))
    }

    private func updateVoiceProcessingBypass(_ engine: AVAudioEngine) {
        let input = engine.inputNode
        let bypass = !needsEchoProtection
        if input.isVoiceProcessingEnabled, input.isVoiceProcessingBypassed != bypass {
            input.isVoiceProcessingBypassed = bypass
        }
    }

    private func canMonitorSpeechLocked(_ engine: AVAudioEngine) -> Bool {
        guard needsEchoProtection else { return true }
        let input = engine.inputNode
        return input.isVoiceProcessingEnabled && engine.outputNode.isVoiceProcessingEnabled
            && !input.isVoiceProcessingBypassed
            && AVAudioSession.sharedInstance().mode == .voiceChat
    }

    func startBargeInMonitoring(
        enabled: Bool,
        onConfirmed: @escaping @Sendable ([Data]) -> Void
    ) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { [self] in
                guard enabled else {
                    stopBargeInMonitoringLocked()
                    continuation.resume()
                    return
                }

                do {
                    try activateAudioSessionLocked()
                    let activeEngine = try ensureEngineLocked()

                    // Hardware AEC is mandatory for hands-free acoustic barge-in; without VPIO,
                    // speaker TTS would self-trigger barge-in, so fall back to physical/remote interrupts.
                    #if DEBUG
                    if CommandLine.arguments.contains("--echo-test") {
                        print("PROBE vpio", activeEngine.inputNode.isVoiceProcessingEnabled, activeEngine.outputNode.isVoiceProcessingEnabled, activeEngine.inputNode.isVoiceProcessingBypassed)
                    }
                    #endif
                    guard canMonitorSpeechLocked(activeEngine) else {
                        Self.logger.notice(
                            "Acoustic barge-in skipped because hardware AEC is unavailable; physical interrupts remain active."
                        )
                        stopBargeInMonitoringLocked()
                        continuation.resume()
                        return
                    }

                    activeBargeInConfirmedHandler = onConfirmed
                    try installBargeInMonitorTapLocked(on: activeEngine)
                } catch {
                    Self.logger.warning(
                        "Barge-in monitoring start failed; restoring full playback volume: \(error.localizedDescription, privacy: .public)"
                    )
                    stopBargeInMonitoringLocked()
                }

                continuation.resume()
            }
        }
    }

    func pendingInterruptionAudio() async -> [Data] {
        await withCheckedContinuation { continuation in
            analysisQueue.async { [self] in
                continuation.resume(returning: bargeInStateMachine.ringBuffer.pendingHandoffAudio)
            }
        }
    }

    func stopBargeInMonitoring() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { [self] in
                stopBargeInMonitoringLocked()
                continuation.resume()
            }
        }
    }

    private func installBargeInMonitorTapLocked(on activeEngine: AVAudioEngine) throws {
        activeMonitorGeneration = 0
        duckRampGeneration &+= 1
        ttsPlayerNode?.volume = 1
        let inputNode = activeEngine.inputNode
        if tapMode != .none {
            inputNode.removeTap(onBus: 0)
            tapMode = .none
            activeConverterTap = nil
        }

        let inputFormat = inputNode.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw LiveAudioError.invalidInputFormat
        }

        // SoundAnalysis classifier setup MUST succeed before installing acoustic onset ducking;
        // otherwise ambient noise could duck playback with no classifier to confirm.
        let protect = needsEchoProtection
        let setupResult: Result<UInt64, Error> = analysisQueue.sync {
            bargeInGeneration &+= 1
            confirmTimeoutWorkItem?.cancel()
            confirmTimeoutWorkItem = nil
            soundAnalyzer?.removeAllRequests()
            soundAnalyzer = nil
            speechObserver = nil
            analyzerOrigin = nil

            let gen = bargeInGeneration
            fallbackDetector = nil
            do {
                let analyzer = SNAudioStreamAnalyzer(format: inputFormat)
                let request = try SNClassifySoundRequest(classifierIdentifier: .version1)
                request.windowDuration = CMTime(seconds: 0.5, preferredTimescale: 600)
                request.overlapFactor = 0.8 // 100 ms hops
                let observer = SpeechAnalysisObserver(
                    onSpeechConfidence: { [weak self] confidence, start, end in
                        self?.handleSpeechClassification(confidence: confidence, start: start, end: end, generation: gen)
                    },
                    onFailure: { [weak self] error in
                        self?.handleSpeechAnalysisFailure(error: error, generation: gen)
                    }
                )
                try analyzer.add(request, withObserver: observer)
                soundAnalyzer = analyzer
                speechObserver = observer
                bargeInStateMachine = BargeInStateMachine(bargeInEnabled: true, echoProtection: protect)
                _ = bargeInStateMachine.handle(.startMonitoring)
                return .success(gen)
            } catch {
                guard let detector = BackgroundSpeechDetector() else { return .failure(error) }
                fallbackDetector = detector
                bargeInStateMachine = BargeInStateMachine(bargeInEnabled: true, echoProtection: protect)
                bargeInStateMachine.handle(.startMonitoring)
                return .success(gen)
            }
        }

        let currentGen = try setupResult.get()
        let converter = try PCM16kConverterTap(
            sourceFormat: inputFormat,
            chunkBytes: PCM16kConverterTap.bargeInChunkBytes
        ) { [weak self] pcmChunk in
            self?.handleBargeInPCMChunk(pcmChunk, generation: currentGen)
        }

        inputNode.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { [weak self] buffer, time in
            let rate = buffer.format.sampleRate
            let sample = time.isSampleTimeValid ? time.sampleTime : nil
            let captured = time.isHostTimeValid
                ? Self.audioTime(time.hostTime)
                : Self.audioTime().addingTimeInterval(-Double(buffer.frameLength) / rate)
            guard let self, let copied = Self.copyPCMBuffer(buffer) else { return }
            let box = SendablePCMBufferBox(copied)
            self.analysisQueue.async {
                // The converter can hold part of the preceding buffer or emit several chunks.
                self.chunkTime = captured.addingTimeInterval(-converter.pendingDuration)
                converter.process(inputBuffer: box.buffer)
                guard self.bargeInGeneration == currentGen, let analyzer = self.soundAnalyzer else { return }
                if self.analyzerOrigin == nil {
                    self.analyzerOrigin = captured
                    self.firstSampleTime = sample
                }
                guard let origin = self.analyzerOrigin else { return }
                let position: AVAudioFramePosition
                if let sample, let first = self.firstSampleTime {
                    position = sample - first
                } else {
                    position = AVAudioFramePosition((captured.timeIntervalSince(origin) * rate).rounded())
                }
                if position >= 0 { analyzer.analyze(box.buffer, atAudioFramePosition: position) }
            }
        }
        activeConverterTap = converter
        activeMonitorGeneration = currentGen
        tapMode = .bargeInMonitor
        if let playbackStart {
            armMonitorLocked(at: coldStart ? Self.audioTime() : playbackStart)
        }

        if !activeEngine.isRunning {
            activeEngine.prepare()
            try activeEngine.start()
        }
    }

    private func installBargeInHandoffTapLocked(on activeEngine: AVAudioEngine) throws {
        let inputNode = activeEngine.inputNode
        if tapMode != .none {
            inputNode.removeTap(onBus: 0)
            tapMode = .none
            activeConverterTap = nil
        }

        let inputFormat = inputNode.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw LiveAudioError.invalidInputFormat
        }

        let currentGen: UInt64 = analysisQueue.sync { bargeInGeneration }
        let converter = try PCM16kConverterTap(
            sourceFormat: inputFormat,
            chunkBytes: PCM16kConverterTap.bargeInChunkBytes
        ) { [weak self] pcmChunk in
            self?.handleBargeInPCMChunk(pcmChunk, generation: currentGen)
        }

        inputNode.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { [weak self] buffer, _ in
            guard let self, let copied = Self.copyPCMBuffer(buffer) else { return }
            let box = SendablePCMBufferBox(copied)
            self.analysisQueue.async {
                converter.process(inputBuffer: box.buffer)
            }
        }
        activeConverterTap = converter
        tapMode = .bargeInHandoff

        if !activeEngine.isRunning {
            activeEngine.prepare()
            try activeEngine.start()
        }
    }

    private func stopBargeInMonitoringLocked() {
        if tapMode == .bargeInMonitor || tapMode == .bargeInHandoff {
            if let activeEngine = engine {
                activeEngine.inputNode.removeTap(onBus: 0)
            }
            tapMode = .none
            activeConverterTap = nil
        }
        activeBargeInConfirmedHandler = nil
        activeMonitorGeneration = 0
        teardownBargeInAnalyzerAsync()
        rampTTSVolumeLocked(to: 1.0)
    }

    private func teardownBargeInAnalyzerAsync() {
        analysisQueue.async { [self] in
            bargeInGeneration &+= 1
            confirmTimeoutWorkItem?.cancel()
            confirmTimeoutWorkItem = nil
            soundAnalyzer?.removeAllRequests()
            soundAnalyzer = nil
            speechObserver = nil
            analyzerOrigin = nil
            fallbackDetector = nil
            _ = bargeInStateMachine.handle(.stopMonitoring)
        }
    }

    // Mic timestamps, playback and ramp completion share Core Audio's monotonic host clock.
    private static func audioTime(_ ticks: UInt64 = mach_absolute_time()) -> Date {
        Date(timeIntervalSinceReferenceDate: AVAudioTime.seconds(forHostTime: ticks))
    }

    private func armMonitorLocked(at start: Date) {
        let generation = activeMonitorGeneration
        let cold = coldStart
        coldStart = false
        analysisQueue.async { [self] in
            guard bargeInGeneration == generation else { return }
            bargeInStateMachine.handle(.playbackStarted(at: start, coldStart: cold))
        }
    }

    private func handleBargeInPCMChunk(_ chunk: Data, generation: UInt64) {
        // Invoked synchronously inside `analysisQueue` from `converter.process`.
        guard bargeInGeneration == generation else { return }
        let start = chunkTime ?? Self.audioTime()
        chunkTime = start.addingTimeInterval(Double(chunk.count) / Double(PCMPreRollRingBuffer.bytesPerSecond))
        let actions = bargeInStateMachine.handle(.pcmFrame(chunk, at: start))
        executeBargeInActions(actions, generation: generation)
        if let end = chunkTime, let event = fallbackDetector?.process(chunk, endingAt: end) {
            executeBargeInActions(bargeInStateMachine.handle(event), generation: generation)
        }
    }

    private func handleSpeechClassification(confidence: Double, start: Double, end: Double, generation: UInt64) {
        analysisQueue.async { [self] in
            guard bargeInGeneration == generation, let analyzerOrigin,
                  start.isFinite, end.isFinite, end > start else { return }
            let actions = bargeInStateMachine.handle(.speechClassification(
                confidence: confidence,
                start: analyzerOrigin.addingTimeInterval(start),
                end: analyzerOrigin.addingTimeInterval(end)
            ))
            executeBargeInActions(actions, generation: generation)
        }
    }

    private func handleSpeechAnalysisFailure(error: Error, generation: UInt64) {
        analysisQueue.async { [self] in
            guard bargeInGeneration == generation else { return }
            guard soundAnalyzer != nil else { return }
            if let detector = BackgroundSpeechDetector() {
                fallbackDetector = detector
                soundAnalyzer?.removeAllRequests()
                soundAnalyzer = nil
                speechObserver = nil
                analyzerOrigin = nil
                Self.logger.notice("SoundAnalysis stopped. Using CPU speech detection.")
                #if DEBUG
                if CommandLine.arguments.contains("--echo-test") { print("PROBE CPU fallback") }
                #endif
                return
            }
            VoiceDiagnostics.record("audio.detectorUnavailable")
            Self.logger.warning("Speech detection unavailable. Disabling voice interruption.")
            bargeInGeneration &+= 1
            confirmTimeoutWorkItem?.cancel()
            confirmTimeoutWorkItem = nil
            soundAnalyzer?.removeAllRequests()
            soundAnalyzer = nil
            speechObserver = nil
            analyzerOrigin = nil
            fallbackDetector = nil
            _ = bargeInStateMachine.handle(.stopMonitoring)

            queue.async { [self] in
                guard activeMonitorGeneration == generation else { return }
                if tapMode == .bargeInMonitor {
                    if let activeEngine = engine {
                        activeEngine.inputNode.removeTap(onBus: 0)
                    }
                    tapMode = .none
                    activeConverterTap = nil
                }
                activeBargeInConfirmedHandler = nil
                activeMonitorGeneration = 0
                rampTTSVolumeLocked(to: 1.0)
            }
        }
    }

    private func executeBargeInActions(_ actions: [BargeInAction], generation: UInt64) {
        for action in actions {
            switch action {
            case .duckPlayback(let volume):
                scheduleConfirmTimeoutOnAnalysisQueue(
                    delay: bargeInStateMachine.config.confirmTimeout,
                    generation: generation
                )
                queue.async { [self] in
                    guard activeMonitorGeneration == generation,
                          tapMode == .bargeInMonitor, playbackStart != nil else { return }
                    rampTTSVolumeLocked(to: volume) { [self] in
                        let effective = Self.audioTime().addingTimeInterval(presentationLatencyLocked())
                        analysisQueue.async { [self] in
                            guard bargeInGeneration == generation else { return }
                            bargeInStateMachine.handle(.duckEffective(at: effective))
                        }
                    }
                }

            case .freezePreRoll, .discardFrozenBuffer, .flushHandoffPCM:
                break

            case .restorePlaybackVolume:
                confirmTimeoutWorkItem?.cancel()
                confirmTimeoutWorkItem = nil
                queue.async { [self] in
                    guard activeMonitorGeneration == generation else { return }
                    rampTTSVolumeLocked(to: 1.0)
                }

            case .confirmBargeIn(let bufferedPCM):
                fallbackDetector = nil
                // Tear down ONLY SoundAnalysis; keep `bargeInStateMachine` in `.handoffBuffering`
                // and keep the live input tap running so ZERO samples drop while Scribe connects!
                confirmTimeoutWorkItem?.cancel()
                confirmTimeoutWorkItem = nil
                soundAnalyzer?.removeAllRequests()
                soundAnalyzer = nil
                speechObserver = nil

                queue.async { [self] in
                    guard activeMonitorGeneration == generation,
                          tapMode == .bargeInMonitor, playbackStart != nil,
                          let handler = activeBargeInConfirmedHandler else {
                        return
                    }
                    tapMode = .bargeInHandoff
                    activeBargeInConfirmedHandler = nil
                    activeMonitorGeneration = 0
                    handler(bufferedPCM)
                }
            }
        }
    }

    private func scheduleConfirmTimeoutOnAnalysisQueue(delay: TimeInterval, generation: UInt64) {
        confirmTimeoutWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.bargeInGeneration == generation else { return }
            let actions = self.bargeInStateMachine.handle(.confirmTimeout)
            self.executeBargeInActions(actions, generation: generation)
        }
        confirmTimeoutWorkItem = item
        analysisQueue.asyncAfter(deadline: .now() + delay, execute: item)
    }

    // MARK: - 24 kHz PCM Streaming TTS Playback

    func playPCM24kStream(_ stream: AsyncThrowingStream<Data, Error>) async throws {
        let tracker = BufferDrainTracker()
        let myGen: UInt64 = try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                do {
                    try activateAudioSessionLocked()
                    let activeEngine = try ensureEngineLocked()
                    if !activeEngine.isRunning {
                        activeEngine.prepare()
                        try activeEngine.start()
                    }
                    endPlaybackLocked()
                    let gen = playbackGeneration
                    playbackClock = SpeechPlaybackClock()
                    finalSpeechPosition = nil
                    playbackDrain = tracker
                    isPlayingTTS = true
                    if let requestedSpeed { speechTempo?.rate = requestedSpeed }
                    remoteMedia.activateForPlayback(title: "Automation Mobile") { [weak self] in
                        self?.callbacks.onRemotePlayPause?()
                    }
                    continuation.resume(returning: gen)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }

        var carryByte: UInt8?

        do {
            for try await rawChunk in stream {
                if Task.isCancelled {
                    await stopPlayback(ifGenerationMatches: myGen)
                    throw CancellationError()
                }
                guard !rawChunk.isEmpty else { continue }

                var aligned = Data()
                if let carry = carryByte {
                    aligned.reserveCapacity(rawChunk.count + 1)
                    aligned.append(carry)
                    aligned.append(rawChunk)
                    carryByte = nil
                } else {
                    aligned = rawChunk
                }
                if aligned.count % 2 != 0 {
                    carryByte = aligned.removeLast()
                }
                guard !aligned.isEmpty else { continue }

                let buffer = try makeFloatBuffer(fromPCM24kInt16: aligned)
                let scheduled = await scheduleTTSBuffer(buffer, generation: myGen, tracker: tracker)
                if !scheduled {
                    throw CancellationError()
                }
            }

            await withTaskCancellationHandler {
                await tracker.waitUntilDrained()
            } onCancel: {
                Task { await self.stopPlayback(ifGenerationMatches: myGen) }
            }

            try Task.checkCancellation()
            try await finishPlaybackCleanup(ifGenerationMatches: myGen)
        } catch {
            await stopPlayback(ifGenerationMatches: myGen)
            throw error
        }
    }

    private func playerTimeLocked() -> Double? {
        // AVAudioPlayerNode raises an Objective-C exception for invalid render timestamps.
        guard engine?.isRunning == true, let node = ttsPlayerNode, node.isPlaying, let render = node.lastRenderTime,
              render.isSampleTimeValid, render.sampleRate > 0, render.sampleRate.isFinite,
              let time = node.playerTime(forNodeTime: render), time.isSampleTimeValid,
              time.sampleRate > 0, time.sampleRate.isFinite, time.sampleTime >= 0 else { return nil }
        return Double(time.sampleTime) / time.sampleRate
    }

    private func presentationLatencyLocked() -> Double {
        // The player's downstream latency already includes the effect and device when reported.
        let latency = ttsPlayerNode?.outputPresentationLatency ?? 0
        if latency > 0 && latency.isFinite { return latency }
        let session = AVAudioSession.sharedInstance()
        return session.outputLatency + session.ioBufferDuration + (speechTempo?.latency ?? 0)
    }

    func renderedSpeechSeconds() -> Double? {
        queue.sync { isPlayingTTS ? speechPositionLocked() : finalSpeechPosition }
    }

    private func speechPositionLocked() -> Double? {
        guard playbackClock.scheduled > 0 else { return nil }
        return playbackClock.position(
            playerTime: playerTimeLocked(),
            presentationLatency: presentationLatencyLocked(),
            rate: Double(speechTempo?.rate ?? 1)
        )
    }

    func stopPlayback() async {
        await stopPlayback(ifGenerationMatches: nil)
    }

    private func stopPlayback(ifGenerationMatches expectedGeneration: UInt64?) async {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                if expectedGeneration == nil || expectedGeneration == playbackGeneration {
                    endPlaybackLocked()
                }
                continuation.resume()
            }
        }
    }

    private func endPlaybackLocked() {
        if isPlayingTTS { finalSpeechPosition = speechPositionLocked() }
        playbackGeneration &+= 1
        duckRampGeneration &+= 1
        isPlayingTTS = false
        playbackStart = nil
        playbackDrain?.cancel()
        playbackDrain = nil
        ttsPlayerNode?.stop()
        speechTempo?.reset()
        ttsPlayerNode?.volume = 1
        remoteMedia.clearNowPlayingOnly()
    }

    /// A reset can release scheduled buffers before the engine notification reaches our queue.
    /// Invalidate the generation, wake the drain waiter, and ask the owner to pause.
    private func playbackGraphIsIntactLocked() -> Bool {
        guard isPlayingTTS else { return true }
        guard engine?.isRunning == true, playbackStart == nil || ttsPlayerNode?.isPlaying == true else {
            stopBargeInMonitoringLocked()
            endPlaybackLocked()
            callbacks.onRouteDisconnected?()
            return false
        }
        return true
    }

    private func finishPlaybackCleanup(ifGenerationMatches expectedGeneration: UInt64) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async { [self] in
                guard playbackGeneration == expectedGeneration else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                // Keep the last completed cursor for residual echo checks until the next reply.
                endPlaybackLocked()
                continuation.resume()
            }
        }
    }

    /// Plays a short synthesized earcon buffer through the shared `AVAudioEngine`.
    func playEarconBuffer(_ buffer: AVAudioPCMBuffer) async {
        let box = SendablePCMBufferBox(buffer)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { [self] in
                do {
                    try activateAudioSessionLocked()
                    let activeEngine = try ensureEngineLocked()
                    if !activeEngine.isRunning {
                        activeEngine.prepare()
                        try activeEngine.start()
                    }
                    guard let node = earconPlayerNode else {
                        continuation.resume()
                        return
                    }
                    node.stop()
                    // Configuration changes can discard an earcon without a callback.
                    let pending = OSAllocatedUnfairLock(initialState: true)
                    let finish: @Sendable () -> Void = {
                        let resume = pending.withLock { flag in
                            defer { flag = false }
                            return flag
                        }
                        if resume { continuation.resume() }
                    }
                    node.scheduleBuffer(box.buffer, completionCallbackType: .dataPlayedBack) { _ in finish() }
                    queue.asyncAfter(deadline: .now() + 1, execute: finish)
                    node.play()
                } catch {
                    continuation.resume()
                }
            }
        }
    }

    func deactivateSession() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { [self] in
                endPlaybackLocked()
                teardownBargeInAnalyzerAsync()
                if tapMode != .none, let activeEngine = engine {
                    activeEngine.inputNode.removeTap(onBus: 0)
                    tapMode = .none
                }
                activeConverterTap = nil
                activeCaptureSink = nil
                activeBargeInConfirmedHandler = nil
                earconPlayerNode?.stop()
                if let observer = engineConfigObserver {
                    NotificationCenter.default.removeObserver(observer)
                    engineConfigObserver = nil
                }
                engine?.stop()
                engine = nil
                ttsPlayerNode = nil
                speechTempo = nil
                earconPlayerNode = nil
                isAudioSessionActive = false
                remoteMedia.deactivateAll()
                try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
                continuation.resume()
            }
        }
    }

    // MARK: - Route Observation, Configuration Recovery & Hardware AEC Engine Helpers

    private func installRouteChangeObserver() {
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: AVAudioSession.sharedInstance(), queue: nil
        ) { [weak self] notification in
            guard let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? NSNumber,
                  raw.uintValue == AVAudioSession.InterruptionType.began.rawValue else { return }
            self?.queue.async { [weak self] in
                guard let self, self.isAudioSessionActive else { return }
                self.isAudioSessionActive = false
                self.stopBargeInMonitoringLocked()
                self.endPlaybackLocked()
                self.remoteMedia.deactivateAll()
                self.callbacks.onRouteDisconnected?()
            }
        }
        routeChangeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: nil
        ) { [weak self] notification in
            let reasonRaw = (notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? NSNumber)?.uintValue
            let reason = reasonRaw.flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))
            self?.handleRouteChange(reason: reason)
        }
    }

    private func handleRouteChange(reason: AVAudioSession.RouteChangeReason?) {
        VoiceDiagnostics.record("audio.routeChange", String(reason?.rawValue ?? 0))
        queue.async { [self] in
            // Track ONLY connected hardware inputs (`availableInputs`), NOT the currently selected
            // output route, so switching between Speaker and already-connected AirPods keeps the
            // temporary route override intact!
            let connectedHardwareInputs = Self.currentSessionPortDescriptors().inputs
            let hardwareChanged = routeOverrideTracker.updateConnectedPorts(connectedHardwareInputs)

            switch reason {
            case .oldDeviceUnavailable:
                // Earbud/headset disconnected: clear override only if hardware set changed,
                // tear down barge-in analyzer, disable remote targets, and pause cleanly.
                stopBargeInMonitoringLocked()
                endPlaybackLocked()
                remoteMedia.deactivateAll()
                callbacks.onRouteChanged?(makeRouteSnapshotLocked())
                callbacks.onRouteDisconnected?()

            default:
                if isAudioSessionActive {
                    if hardwareChanged || reason == .newDeviceAvailable {
                        applyAudioRouteLocked()
                    }
                    if hardwareChanged || lastRoute != Self.activeRouteIDs() || reason == .routeConfigurationChange {
                        rebuildActiveAudioPipelinesForCurrentFormatLocked()
                    }
                }
                callbacks.onRouteChanged?(makeRouteSnapshotLocked())
            }
        }
    }

    private static func activeRouteIDs() -> [String] {
        let route = AVAudioSession.sharedInstance().currentRoute
        return (route.inputs + route.outputs).map { makePortDescriptor($0).hardwareIdentity }
    }

    private func handleEngineConfigurationChange(_ engineID: ObjectIdentifier) {
        queue.async { [self] in
            guard isAudioSessionActive, let engine, ObjectIdentifier(engine) == engineID else { return }
            rebuildActiveAudioPipelinesForCurrentFormatLocked()
            callbacks.onRouteChanged?(makeRouteSnapshotLocked())
        }
    }

    /// Rebuilds the active input tap, converter, and `SNAudioStreamAnalyzer` using the engine's
    /// current hardware input format, restarting `AVAudioEngine` ONLY if an active owner needs it.
    private func rebuildActiveAudioPipelinesForCurrentFormatLocked() {
        guard let activeEngine = engine, isAudioSessionActive else { return }
        lastRoute = Self.activeRouteIDs()
        coldStart = true
        guard playbackGraphIsIntactLocked() else { return }
        if !activeEngine.inputNode.isVoiceProcessingEnabled && !isPlayingTTS {
            if activeEngine.isRunning { activeEngine.stop() }
            enableVoiceProcessingLocked(on: activeEngine)
        }

        updateVoiceProcessingBypass(activeEngine)
        switch tapMode {
        case .none:
            break

        case .capture:
            guard let sink = activeCaptureSink else { return }
            activeEngine.inputNode.removeTap(onBus: 0)
            activeConverterTap = nil

            // Keep `tapMode == .capture` even if the hardware format is transiently invalid
            // (0 Hz mid-route transition) or converter init fails, so the next configuration
            // change notification automatically retries and restores capture!
            let inputFormat = activeEngine.inputNode.outputFormat(forBus: 0)
            guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else { return }
            do {
                let converter = try PCM16kConverterTap(
                    sourceFormat: inputFormat,
                    chunkBytes: PCM16kConverterTap.defaultChunkBytes,
                    onChunk: sink
                )
                activeEngine.inputNode.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { buffer, _ in
                    converter.process(inputBuffer: buffer)
                }
                activeConverterTap = converter
                tapMode = .capture
                if !activeEngine.isRunning {
                    activeEngine.prepare()
                    try activeEngine.start()
                }
            } catch {
                Self.logger.warning(
                    "Capture tap rebuild failed after route/format change; will retry on next configuration change: \(error.localizedDescription, privacy: .public)"
                )
            }

        case .bargeInMonitor:
            guard canMonitorSpeechLocked(activeEngine), activeBargeInConfirmedHandler != nil else {
                stopBargeInMonitoringLocked()
                return
            }
            do {
                try installBargeInMonitorTapLocked(on: activeEngine)
            } catch {
                Self.logger.warning(
                    "Barge-in tap rebuild failed after route/format change; restoring playback volume: \(error.localizedDescription, privacy: .public)"
                )
                stopBargeInMonitoringLocked()
            }

        case .bargeInHandoff:
            do {
                try installBargeInHandoffTapLocked(on: activeEngine)
            } catch {
                Self.logger.warning(
                    "Barge-in handoff tap rebuild failed after route/format change: \(error.localizedDescription, privacy: .public)"
                )
                stopBargeInMonitoringLocked()
            }
        }
    }

    private func activateAudioSessionLocked() throws {
        guard !isAudioSessionActive else { return }
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(
            .playAndRecord,
            mode: .voiceChat,
            options: [.defaultToSpeaker, .allowBluetoothHFP, .allowBluetoothA2DP]
        )
        try? session.setAllowHapticsAndSystemSoundsDuringRecording(true)
        try session.setActive(true)
        isAudioSessionActive = true
        applyAudioRouteLocked()
        lastRoute = Self.activeRouteIDs()
        callbacks.onRouteChanged?(makeRouteSnapshotLocked())
    }

    // Only publish levels while a foreground view subscribes. Never retain PCM here.
    let micMeter = MicMeter()
    private var preferredMicID: String?

    func selectQuickRoute(_ choice: QuickAudioRoute) {
        if choice.mic == nil { selectRouteOverride(.phone); return }
        queue.async { [self] in
            let session = AVAudioSession.sharedInstance()
            guard let mic = session.availableInputs?.first(where: { $0.uid == choice.mic }) else { return }
            let headset = session.availableInputs?.first { $0.uid == choice.headset }
            guard choice.headset == nil || headset != nil else { return }
            if let headset {
                let category = AudioRouteClassifier.classifyPort(Self.makePortDescriptor(headset))
                routeOverrideTracker.applyTemporaryOverride(category == .car ? .car : .airpods)
            } else if choice.useSpeaker {
                routeOverrideTracker.applyTemporaryOverride(.phone)
            }
            preferredMicID = mic.uid
            if isAudioSessionActive {
                do {
                    if let headset {
                        try session.overrideOutputAudioPort(.none)
                        if headset.uid != mic.uid { try session.setPreferredInput(headset) }
                    } else if choice.useSpeaker {
                        try session.overrideOutputAudioPort(.speaker)
                    }
                    try session.setPreferredInput(mic)
                } catch {
                    preferredMicID = nil
                    VoiceDiagnostics.record("audio.error", String((error as NSError).code))
                }
            }
            callbacks.onRouteChanged?(makeRouteSnapshotLocked())
        }
    }

    func selectMicrophone(_ uid: String?) {
        queue.async { [self] in
            let session = AVAudioSession.sharedInstance()
            let input = session.availableInputs?.first { $0.uid == uid }
            guard uid == nil || input != nil else { return }
            do {
                try session.setPreferredInput(input)
                preferredMicID = uid
                if uid == nil { applyAudioRouteLocked() }
            } catch {
                VoiceDiagnostics.record("audio.error", String((error as NSError).code))
                Self.logger.warning("Microphone selection failed")
            }
            callbacks.onRouteChanged?(makeRouteSnapshotLocked())
        }
    }

    private func applyAudioRouteLocked() {
        let session = AVAudioSession.sharedInstance()
        if let preferredMicID, let mic = session.availableInputs?.first(where: { $0.uid == preferredMicID }) {
            if session.preferredInput?.uid != mic.uid { try? session.setPreferredInput(mic) }
            return
        }
        preferredMicID = nil
        // Keep the playback route chosen by iOS. Selecting the AirPods HFP
        // input or forcing speaker output would displace the USB receiver.
        let candidates = session.availableInputs ?? []
        if let external = AudioRouteClassifier.automaticExternalMic(
            inputs: candidates.map(Self.makePortDescriptor), override: routeOverrideTracker.temporaryOverride
        ), let usb = candidates.first(where: { $0.uid == external.uid }) {
            if session.preferredInput?.uid != usb.uid {
                do { try session.setPreferredInput(usb) }
                catch { Self.logger.warning("USB microphone unavailable") }
            }
            return
        }
        // Do not force a connected headset back onto the loudspeaker merely
        // because Phone is the default. An explicit route-menu choice wins.
        if Self.hasHeadphoneOutput,
           routeOverrideTracker.effectivePreference == .airpods ||
           (routeOverrideTracker.temporaryOverride == nil && routeOverrideTracker.defaultPreference == .phone) {
            return
        }
        let avInputs = session.availableInputs ?? []
        let descriptors = avInputs.map(Self.makePortDescriptor)
        let resolution = AudioRouteClassifier.resolveInput(
            for: routeOverrideTracker.effectivePreference,
            from: descriptors
        )

        let selectedAVPort = resolution.selectedInput.flatMap { target in
            avInputs.first(where: { $0.uid == target.uid && Self.mapPortKind($0.portType) == target.kind })
        }

        do {
            switch resolution.effectiveRoute {
            case .phone:
                // Reapplying the current route can stop a newly started voice
                // processing engine asynchronously during the first utterance.
                if session.currentRoute.inputs.first?.uid != selectedAVPort?.uid {
                    try session.setPreferredInput(selectedAVPort)
                }
                if session.currentRoute.outputs.first?.portType != .builtInSpeaker {
                    try session.overrideOutputAudioPort(.speaker)
                }
            case .car, .airpods:
                try session.overrideOutputAudioPort(.none)
                try session.setPreferredInput(selectedAVPort)
            }
        } catch {
            Self.logger.warning("Audio route selection failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private static var hasHeadphoneOutput: Bool {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        return !outputs.isEmpty && outputs.allSatisfy {
            $0.portType != .builtInReceiver &&
            !AudioRouteClassifier.needsEchoProtection(outputs: [makePortDescriptor($0)])
        }
    }

    private func makeRouteSnapshotLocked() -> AudioRouteSnapshot {
        let session = AVAudioSession.sharedInstance()
        let ports = Self.currentSessionPortDescriptors()
        var available = AudioRouteClassifier.availableRoutes(
            inputs: ports.inputs,
            outputs: ports.outputs
        )

        let route = session.currentRoute
        let outputs = route.outputs
        let headset = Self.hasHeadphoneOutput
        if headset && !available.contains(.airpods) { available.append(.airpods) }
        let effectivePref: AudioRoutePreference = headset ? .airpods : routeOverrideTracker.effectivePreference
        let inputKind = route.inputs.first.map { Self.mapPortKind($0.portType).rawValue } ?? "none"
        let outputKind = outputs.first.map { Self.mapPortKind($0.portType).rawValue } ?? "none"
        Self.logger.info("Requested \(effectivePref.rawValue, privacy: .public), input \(inputKind, privacy: .public), output \(outputKind, privacy: .public)")
        let activeDescription: String
        if let primaryOutput = outputs.first {
            switch primaryOutput.portType {
            case .builtInSpeaker:
                activeDescription = "Phone Speaker"
            case .builtInReceiver:
                activeDescription = "Phone Earpiece"
            case .carAudio:
                activeDescription = primaryOutput.portName.isEmpty ? "Car Audio" : primaryOutput.portName
            case .bluetoothHFP, .bluetoothA2DP, .bluetoothLE, .headphones:
                activeDescription = primaryOutput.portName.isEmpty ? "Headset" : primaryOutput.portName
            default:
                activeDescription = primaryOutput.portName.isEmpty
                    ? primaryOutput.portType.rawValue
                    : primaryOutput.portName
            }
        } else {
            activeDescription = "No output"
        }

        return AudioRouteSnapshot(
            preference: effectivePref,
            availableRoutes: available,
            activeDescription: activeDescription,
            activeOutput: outputs.first.map(Self.makePortDescriptor),
            inputs: ports.inputs,
            activeInput: route.inputs.first.map(Self.makePortDescriptor),
            preferredInputID: preferredMicID
        )
    }

    private static func currentSessionPortDescriptors() -> (
        inputs: [AudioPortDescriptor],
        outputs: [AudioPortDescriptor]
    ) {
        let session = AVAudioSession.sharedInstance()
        let inputs = (session.availableInputs ?? []).map(makePortDescriptor)
        let outputs = session.currentRoute.outputs.map(makePortDescriptor)
        return (inputs, outputs)
    }

    private static func makePortDescriptor(_ port: AVAudioSessionPortDescription) -> AudioPortDescriptor {
        AudioPortDescriptor(
            uid: port.uid,
            name: port.portName,
            kind: mapPortKind(port.portType)
        )
    }

    private static func mapPortKind(_ portType: AVAudioSession.Port) -> AudioPortKind {
        switch portType {
        case .builtInMic:
            return .builtInMic
        case .builtInSpeaker:
            return .builtInSpeaker
        case .builtInReceiver:
            return .builtInReceiver
        case .carAudio:
            return .carAudio
        case .bluetoothHFP:
            return .bluetoothHFP
        case .bluetoothA2DP:
            return .bluetoothA2DP
        case .bluetoothLE:
            return .bluetoothLE
        case .headsetMic:
            return .headsetMic
        case .headphones:
            return .headphones
        case .usbAudio:
            return .usbAudio
        default:
            return .other
        }
    }

    private func enableVoiceProcessingLocked(on engine: AVAudioEngine) {
        guard !engine.isRunning, !engine.inputNode.isVoiceProcessingEnabled else { return }
        do {
            try engine.inputNode.setVoiceProcessingEnabled(true)
        } catch {
            Self.logger.warning(
                "Hardware AEC (VoiceProcessing) unavailable; acoustic barge-in disabled: \(error.localizedDescription, privacy: .public)"
            )
        }
    }

    private func ensureEngineLocked() throws -> AVAudioEngine {
        if let existing = engine {
            if !isPlayingTTS, tapMode == .none, !existing.inputNode.isVoiceProcessingEnabled, existing.isRunning {
                existing.stop()
            }
            if !existing.isRunning {
                coldStart = true
                enableVoiceProcessingLocked(on: existing)
            }
            updateVoiceProcessingBypass(existing)
            return existing
        }
        let newEngine = AVAudioEngine()
        coldStart = true
        enableVoiceProcessingLocked(on: newEngine)
        updateVoiceProcessingBypass(newEngine)

        let ttsNode = AVAudioPlayerNode()
        let earconNode = AVAudioPlayerNode()
        newEngine.attach(ttsNode)
        newEngine.attach(earconNode)
        // Adjust speech independently of the microphone and audio cues.
        let tempo = AVAudioUnitTimePitch()
        let tenths = UserDefaults.standard.object(forKey: Self.speedKey) as? Int ?? Self.defaultSpeedTenths
        tempo.rate = requestedSpeed ?? Float(min(20, max(5, tenths))) / 10
        newEngine.attach(tempo)
        newEngine.connect(ttsNode, to: tempo, format: pcm24kFloatFormat)
        newEngine.connect(tempo, to: newEngine.mainMixerNode, format: pcm24kFloatFormat)
        speechTempo = tempo
        newEngine.connect(earconNode, to: newEngine.mainMixerNode, format: pcm24kFloatFormat)

        if let oldObserver = engineConfigObserver {
            NotificationCenter.default.removeObserver(oldObserver)
        }
        let engineID = ObjectIdentifier(newEngine)
        engineConfigObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: newEngine,
            queue: nil
        ) { [weak self] _ in
            self?.handleEngineConfigurationChange(engineID)
        }

        self.engine = newEngine
        self.ttsPlayerNode = ttsNode
        self.earconPlayerNode = earconNode
        return newEngine
    }

    private func rampTTSVolumeLocked(to target: Float, completion: (@Sendable () -> Void)? = nil) {
        duckRampGeneration &+= 1
        let myGen = duckRampGeneration
        guard let node = ttsPlayerNode else { return }

        let clampedTarget = min(max(target, 0.0), 1.0)
        let startVolume = node.volume
        guard abs(startVolume - clampedTarget) > 0.01 else {
            node.volume = clampedTarget
            completion?()
            return
        }

        let steps = 4
        let stepDuration = 0.015 // 60 ms smooth ramp
        for step in 1...steps {
            let fraction = Float(step) / Float(steps)
            let intermediate = startVolume + (clampedTarget - startVolume) * fraction
            queue.asyncAfter(deadline: .now() + stepDuration * Double(step)) { [weak self] in
                guard let self, self.duckRampGeneration == myGen else { return }
                self.ttsPlayerNode?.volume = intermediate
                if step == steps { completion?() }
            }
        }
    }

    private func scheduleTTSBuffer(
        _ buffer: AVAudioPCMBuffer,
        generation: UInt64,
        tracker: BufferDrainTracker
    ) async -> Bool {
        let box = SendablePCMBufferBox(buffer)
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            queue.async { [self] in
                guard playbackGeneration == generation, playbackGraphIsIntactLocked(), let node = ttsPlayerNode else {
                    continuation.resume(returning: false)
                    return
                }
                playbackClock.schedule(
                    duration: Double(box.buffer.frameLength) / box.buffer.format.sampleRate,
                    playerTime: playerTimeLocked()
                )
                let end = playbackClock.scheduled
                tracker.increment()
                node.scheduleBuffer(box.buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                    self?.queue.async { [weak self] in
                        guard let self, self.playbackGeneration == generation, self.playbackGraphIsIntactLocked() else { return }
                        self.playbackClock.didPlay(through: end)
                        tracker.decrement()
                    }
                }
                if !node.isPlaying {
                    node.play()
                    let start = Self.audioTime().addingTimeInterval(presentationLatencyLocked())
                    playbackStart = start
                    if tapMode == .bargeInMonitor { armMonitorLocked(at: start) }
                }
                continuation.resume(returning: true)
            }
        }
    }

    private func makeFloatBuffer(fromPCM24kInt16 data: Data) throws -> AVAudioPCMBuffer {
        let sampleCount = data.count / MemoryLayout<Int16>.size
        guard sampleCount > 0,
              let buffer = AVAudioPCMBuffer(
                pcmFormat: pcm24kFloatFormat,
                frameCapacity: AVAudioFrameCount(sampleCount)
              ),
              let floatChannel = buffer.floatChannelData?[0] else {
            throw LiveAudioError.invalidPCMBuffer
        }

        buffer.frameLength = AVAudioFrameCount(sampleCount)
        let scale: Float = 1.0 / 32768.0
        data.withUnsafeBytes { rawPtr in
            let int16Ptr = rawPtr.bindMemory(to: Int16.self)
            for i in 0..<sampleCount {
                floatChannel[i] = Float(Int16(littleEndian: int16Ptr[i])) * scale
            }
        }
        return buffer
    }

    /// Deep-copies an `AVAudioPCMBuffer` on the audio tap thread so it can be safely
    /// processed asynchronously on `analysisQueue` without buffer reuse races.
    private static func copyPCMBuffer(_ source: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let frameLength = source.frameLength
        guard frameLength > 0,
              let copy = AVAudioPCMBuffer(pcmFormat: source.format, frameCapacity: frameLength) else {
            return nil
        }
        copy.frameLength = frameLength
        let channelCount = Int(source.format.channelCount)
        let frames = Int(frameLength)

        if let srcFloat = source.floatChannelData, let dstFloat = copy.floatChannelData {
            if source.format.isInterleaved {
                memcpy(dstFloat[0], srcFloat[0], frames * channelCount * MemoryLayout<Float>.size)
            } else {
                for ch in 0..<channelCount {
                    memcpy(dstFloat[ch], srcFloat[ch], frames * MemoryLayout<Float>.size)
                }
            }
            return copy
        }

        if let srcInt16 = source.int16ChannelData, let dstInt16 = copy.int16ChannelData {
            if source.format.isInterleaved {
                memcpy(dstInt16[0], srcInt16[0], frames * channelCount * MemoryLayout<Int16>.size)
            } else {
                for ch in 0..<channelCount {
                    memcpy(dstInt16[ch], srcInt16[ch], frames * MemoryLayout<Int16>.size)
                }
            }
            return copy
        }

        if let srcInt32 = source.int32ChannelData, let dstInt32 = copy.int32ChannelData {
            if source.format.isInterleaved {
                memcpy(dstInt32[0], srcInt32[0], frames * channelCount * MemoryLayout<Int32>.size)
            } else {
                for ch in 0..<channelCount {
                    memcpy(dstInt32[ch], srcInt32[ch], frames * MemoryLayout<Int32>.size)
                }
            }
            return copy
        }

        return nil
    }
}

private final class SendablePCMBufferBox: @unchecked Sendable {
    let buffer: AVAudioPCMBuffer

    init(_ buffer: AVAudioPCMBuffer) {
        self.buffer = buffer
    }
}

private final class BufferDrainTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var inFlight: Int = 0
    private var waiter: CheckedContinuation<Void, Never>?

    func cancel() {
        let pending = lock.withLock {
            inFlight = 0
            defer { waiter = nil }
            return waiter
        }
        pending?.resume()
    }

    func increment() {
        lock.withLock { inFlight += 1 }
    }

    func decrement() {
        let toResume: CheckedContinuation<Void, Never>? = lock.withLock {
            inFlight = max(0, inFlight - 1)
            if inFlight == 0, let cont = waiter {
                waiter = nil
                return cont
            }
            return nil
        }
        toResume?.resume()
    }

    func waitUntilDrained() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumeNow: Bool = lock.withLock {
                if inFlight == 0 {
                    return true
                }
                waiter = continuation
                return false
            }
            if resumeNow {
                continuation.resume()
            }
        }
    }
}

#if DEBUG
extension LiveAudioSession {
    func debugEchoMonitorActive() -> Bool {
        queue.sync {
            print("PROBE status", tapMode, engine?.isRunning == true, activeMonitorGeneration)
            return tapMode == .bargeInMonitor && engine?.isRunning == true && activeBargeInConfirmedHandler != nil
        }
    }

    func debugEchoMixer() -> AVAudioMixerNode? {
        queue.sync { engine?.mainMixerNode }
    }
}
#endif

final class MicMeter: Sendable {
    private typealias Subscription = (id: UUID, sink: AsyncStream<Float>.Continuation)
    private let subscription = OSAllocatedUnfairLock<Subscription?>(initialState: nil)

    func levels() -> AsyncStream<Float> {
        AsyncStream(bufferingPolicy: .bufferingNewest(2)) { sink in
            let id = UUID()
            sink.onTermination = { [weak self] _ in
                self?.subscription.withLock { if $0?.id == id { $0 = nil } }
            }
            let old = subscription.withLock { current in
                defer { current = (id, sink) }
                return current
            }
            old?.sink.finish()
        }
    }

    func consume(_ pcm: Data) {
        guard let sink = subscription.withLock({ $0?.sink }) else { return }
        let rms = AdaptiveRMSOnsetDetector.computeRMS(pcm16kMono: pcm)
        let db = 20 * log10(max(0.0001, rms))
        sink.yield(min(1, max(0, (db + 60) / 60)))
    }
}
