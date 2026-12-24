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
    private var detector = AdaptiveRMSOnsetDetector()
    private var wasTriggered = false
    private let onSpeechOnset: @Sendable () -> Void

    init(onSpeechOnset: @escaping @Sendable () -> Void) {
        self.onSpeechOnset = onSpeechOnset
    }

    func process(pcm16kMono: Data) {
        let shouldNotify: Bool = lock.withLock {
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
        }
    }
}

/// Non-MainActor `SoundAnalysis` observer bridge.
/// Delivers `"speech"` confidence scores and runtime errors off the main actor without risking Swift 6 executor traps.
private final class SpeechAnalysisObserver: NSObject, SNResultsObserving, @unchecked Sendable {
    private let onSpeechConfidence: @Sendable (Double) -> Void
    private let onFailure: @Sendable (Error) -> Void

    init(
        onSpeechConfidence: @escaping @Sendable (Double) -> Void,
        onFailure: @escaping @Sendable (Error) -> Void
    ) {
        self.onSpeechConfidence = onSpeechConfidence
        self.onFailure = onFailure
        super.init()
    }

    func request(_ request: any SNRequest, didProduce result: any SNResult) {
        guard let classificationResult = result as? SNClassificationResult else { return }
        if let speech = classificationResult.classification(forIdentifier: "speech") {
            onSpeechConfidence(speech.confidence)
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
        subsystem: "com.andreyvit.AutomationMobile",
        category: "LiveAudioSession"
    )

    private let queue = DispatchQueue(label: "com.andreyvit.AutomationMobile.LiveAudioSession")
    private let analysisQueue = DispatchQueue(
        label: "com.andreyvit.AutomationMobile.BargeInAnalysis",
        qos: .userInitiated
    )
    private let callbacks = AudioSessionCallbacksBox()
    private let remoteMedia = RemoteMediaControlBridge()

    // Owned exclusively on `queue`
    private var engine: AVAudioEngine?
    private var ttsPlayerNode: AVAudioPlayerNode?
    private var earconPlayerNode: AVAudioPlayerNode?
    private var isVoiceProcessingEnabled = false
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
    private var routeChangeObserver: NSObjectProtocol?
    private var engineConfigObserver: NSObjectProtocol?

    // Owned exclusively on `analysisQueue`
    private var bargeInGeneration: UInt64 = 0
    private var bargeInStateMachine = BargeInStateMachine(bargeInEnabled: true)
    private var soundAnalyzer: SNAudioStreamAnalyzer?
    private var speechObserver: SpeechAnalysisObserver?
    private var analyzedFramePosition: AVAudioFramePosition = 0
    private var confirmTimeoutWorkItem: DispatchWorkItem?

    private let pcm24kFloatFormat: AVAudioFormat = {
        AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000, channels: 1, interleaved: false)!
    }()

    init(initialRoutePreference: AudioRoutePreference = .phone) {
        let initialPorts = Self.currentSessionPortDescriptors().all
        self.routeOverrideTracker = AudioRouteOverrideTracker(
            defaultPreference: initialRoutePreference,
            initialHardwarePorts: initialPorts
        )
        installRouteChangeObserver()
    }

    deinit {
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
            liveSink = { chunk in
                onsetDetector.process(pcm16kMono: chunk)
                onPCM16k(chunk)
            }
        } else {
            liveSink = onPCM16k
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
                            analyzedFramePosition = 0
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
                    guard isVoiceProcessingEnabled else {
                        Self.logger.notice(
                            "Acoustic barge-in skipped because hardware AEC is unavailable; physical interrupts remain active."
                        )
                        stopBargeInMonitoringLocked()
                        continuation.resume()
                        return
                    }

                    activeBargeInConfirmedHandler = onConfirmed
                    try installBargeInMonitorTapLocked(on: activeEngine, resetStateMachine: true)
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

    func stopBargeInMonitoring() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { [self] in
                stopBargeInMonitoringLocked()
                continuation.resume()
            }
        }
    }

    private func installBargeInMonitorTapLocked(
        on activeEngine: AVAudioEngine,
        resetStateMachine: Bool
    ) throws {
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
        let setupResult: Result<UInt64, Error> = analysisQueue.sync {
            bargeInGeneration &+= 1
            confirmTimeoutWorkItem?.cancel()
            confirmTimeoutWorkItem = nil
            soundAnalyzer?.removeAllRequests()
            soundAnalyzer = nil
            speechObserver = nil
            analyzedFramePosition = 0

            let gen = bargeInGeneration
            do {
                let analyzer = SNAudioStreamAnalyzer(format: inputFormat)
                let request = try SNClassifySoundRequest(classifierIdentifier: .version1)
                request.windowDuration = CMTime(seconds: 0.5, preferredTimescale: 600)
                request.overlapFactor = 0.8 // 100 ms hops
                let observer = SpeechAnalysisObserver(
                    onSpeechConfidence: { [weak self] confidence in
                        self?.handleSpeechClassification(confidence: confidence, generation: gen)
                    },
                    onFailure: { [weak self] error in
                        self?.handleSpeechAnalysisFailure(error: error, generation: gen)
                    }
                )
                try analyzer.add(request, withObserver: observer)
                soundAnalyzer = analyzer
                speechObserver = observer
                if resetStateMachine {
                    bargeInStateMachine = BargeInStateMachine(bargeInEnabled: true)
                    _ = bargeInStateMachine.handle(.startMonitoring)
                }
                return .success(gen)
            } catch {
                _ = bargeInStateMachine.handle(.stopMonitoring)
                return .failure(error)
            }
        }

        let currentGen = try setupResult.get()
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
                guard self.bargeInGeneration == currentGen,
                      let analyzer = self.soundAnalyzer else {
                    return
                }
                let framePos = self.analyzedFramePosition
                self.analyzedFramePosition += AVAudioFramePosition(box.buffer.frameLength)
                analyzer.analyze(box.buffer, atAudioFramePosition: framePos)
            }
        }
        activeConverterTap = converter
        activeMonitorGeneration = currentGen
        tapMode = .bargeInMonitor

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
            analyzedFramePosition = 0
            _ = bargeInStateMachine.handle(.stopMonitoring)
        }
    }

    private func handleBargeInPCMChunk(_ chunk: Data, generation: UInt64) {
        // Invoked synchronously inside `analysisQueue` from `converter.process`.
        guard bargeInGeneration == generation else { return }
        let actions = bargeInStateMachine.handle(.pcmFrame(chunk, at: Date()))
        executeBargeInActions(actions, generation: generation)
    }

    private func handleSpeechClassification(confidence: Double, generation: UInt64) {
        analysisQueue.async { [self] in
            guard bargeInGeneration == generation else { return }
            let actions = bargeInStateMachine.handle(.speechConfirmed(confidence: confidence))
            executeBargeInActions(actions, generation: generation)
        }
    }

    private func handleSpeechAnalysisFailure(error: Error, generation: UInt64) {
        analysisQueue.async { [self] in
            guard bargeInGeneration == generation else { return }
            Self.logger.warning(
                "SoundAnalysis runtime failure; disabling acoustic barge-in and restoring volume: \(error.localizedDescription, privacy: .public)"
            )
            bargeInGeneration &+= 1
            confirmTimeoutWorkItem?.cancel()
            confirmTimeoutWorkItem = nil
            soundAnalyzer?.removeAllRequests()
            soundAnalyzer = nil
            speechObserver = nil
            analyzedFramePosition = 0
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
                          tapMode == .bargeInMonitor else { return }
                    rampTTSVolumeLocked(to: volume)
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
                // Tear down ONLY SoundAnalysis; keep `bargeInStateMachine` in `.handoffBuffering`
                // and keep the live input tap running so ZERO samples drop while Scribe connects!
                confirmTimeoutWorkItem?.cancel()
                confirmTimeoutWorkItem = nil
                soundAnalyzer?.removeAllRequests()
                soundAnalyzer = nil
                speechObserver = nil

                queue.async { [self] in
                    guard activeMonitorGeneration == generation,
                          tapMode == .bargeInMonitor,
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
        let myGen: UInt64 = try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                do {
                    try activateAudioSessionLocked()
                    let activeEngine = try ensureEngineLocked()
                    if !activeEngine.isRunning {
                        activeEngine.prepare()
                        try activeEngine.start()
                    }
                    playbackGeneration &+= 1
                    let gen = playbackGeneration
                    duckRampGeneration &+= 1
                    isPlayingTTS = true
                    ttsPlayerNode?.stop()
                    ttsPlayerNode?.volume = 1.0
                    ttsPlayerNode?.play()
                    remoteMedia.activateForPlayback(title: "Automation Mobile") { [weak self] in
                        self?.callbacks.onRemotePlayPause?()
                    }
                    continuation.resume(returning: gen)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }

        let tracker = BufferDrainTracker()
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

            await finishPlaybackCleanup(ifGenerationMatches: myGen)
        } catch {
            await stopPlayback(ifGenerationMatches: myGen)
            throw error
        }
    }

    func stopPlayback() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { [self] in
                playbackGeneration &+= 1
                duckRampGeneration &+= 1
                isPlayingTTS = false
                ttsPlayerNode?.stop()
                ttsPlayerNode?.volume = 1.0
                remoteMedia.clearNowPlayingOnly()
                continuation.resume()
            }
        }
    }

    private func stopPlayback(ifGenerationMatches expectedGeneration: UInt64) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { [self] in
                guard playbackGeneration == expectedGeneration else {
                    continuation.resume()
                    return
                }
                playbackGeneration &+= 1
                duckRampGeneration &+= 1
                isPlayingTTS = false
                ttsPlayerNode?.stop()
                ttsPlayerNode?.volume = 1.0
                remoteMedia.clearNowPlayingOnly()
                continuation.resume()
            }
        }
    }

    private func finishPlaybackCleanup(ifGenerationMatches expectedGeneration: UInt64) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { [self] in
                guard playbackGeneration == expectedGeneration else {
                    continuation.resume()
                    return
                }
                duckRampGeneration &+= 1
                isPlayingTTS = false
                ttsPlayerNode?.volume = 1.0
                remoteMedia.clearNowPlayingOnly()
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
                    node.scheduleBuffer(box.buffer, completionCallbackType: .dataPlayedBack) { _ in
                        continuation.resume()
                    }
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
                playbackGeneration &+= 1
                duckRampGeneration &+= 1
                isPlayingTTS = false
                teardownBargeInAnalyzerAsync()
                if tapMode != .none, let activeEngine = engine {
                    activeEngine.inputNode.removeTap(onBus: 0)
                    tapMode = .none
                }
                activeConverterTap = nil
                activeCaptureSink = nil
                activeBargeInConfirmedHandler = nil
                ttsPlayerNode?.stop()
                ttsPlayerNode?.volume = 1.0
                earconPlayerNode?.stop()
                if let observer = engineConfigObserver {
                    NotificationCenter.default.removeObserver(observer)
                    engineConfigObserver = nil
                }
                engine?.stop()
                engine = nil
                ttsPlayerNode = nil
                earconPlayerNode = nil
                isVoiceProcessingEnabled = false
                isAudioSessionActive = false
                remoteMedia.deactivateAll()
                try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
                continuation.resume()
            }
        }
    }

    // MARK: - Route Observation, Configuration Recovery & Hardware AEC Engine Helpers

    private func installRouteChangeObserver() {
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
                remoteMedia.deactivateAll()
                callbacks.onRouteChanged?(makeRouteSnapshotLocked())
                callbacks.onRouteDisconnected?()

            case .newDeviceAvailable:
                if isAudioSessionActive {
                    applyAudioRouteLocked()
                    rebuildActiveAudioPipelinesForCurrentFormatLocked()
                }
                callbacks.onRouteChanged?(makeRouteSnapshotLocked())

            default:
                // Category reconfigurations do NOT clear temporaryOverride unless hardware ports actually changed.
                if hardwareChanged && isAudioSessionActive {
                    applyAudioRouteLocked()
                    rebuildActiveAudioPipelinesForCurrentFormatLocked()
                }
                callbacks.onRouteChanged?(makeRouteSnapshotLocked())
            }
        }
    }

    private func handleEngineConfigurationChange() {
        queue.async { [self] in
            guard isAudioSessionActive else { return }
            rebuildActiveAudioPipelinesForCurrentFormatLocked()
        }
    }

    /// Rebuilds the active input tap, converter, and `SNAudioStreamAnalyzer` using the engine's
    /// current hardware input format, restarting `AVAudioEngine` ONLY if an active owner needs it.
    private func rebuildActiveAudioPipelinesForCurrentFormatLocked() {
        guard let activeEngine = engine, isAudioSessionActive else { return }

        switch tapMode {
        case .none:
            if isPlayingTTS, !activeEngine.isRunning {
                activeEngine.prepare()
                try? activeEngine.start()
            }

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
            guard isVoiceProcessingEnabled, activeBargeInConfirmedHandler != nil else {
                stopBargeInMonitoringLocked()
                return
            }
            do {
                try installBargeInMonitorTapLocked(on: activeEngine, resetStateMachine: false)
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
        try session.setActive(true)
        isAudioSessionActive = true
        applyAudioRouteLocked()
        callbacks.onRouteChanged?(makeRouteSnapshotLocked())
    }

    private func applyAudioRouteLocked() {
        let session = AVAudioSession.sharedInstance()
        let avInputs = session.availableInputs ?? []
        let descriptors = avInputs.map(Self.makePortDescriptor)
        let resolution = AudioRouteClassifier.resolveInput(
            for: routeOverrideTracker.effectivePreference,
            from: descriptors
        )

        let selectedAVPort = resolution.selectedInput.flatMap { target in
            avInputs.first(where: { $0.uid == target.uid && Self.mapPortKind($0.portType) == target.kind })
        }

        switch resolution.effectiveRoute {
        case .phone:
            // Mounted-phone default (and explicit fallback when requested BT route is absent):
            // prefer built-in mic + phone speaker for hardware AEC and privacy.
            try? session.setPreferredInput(selectedAVPort)
            try? session.overrideOutputAudioPort(.speaker)

        case .car, .airpods:
            try? session.overrideOutputAudioPort(.none)
            try? session.setPreferredInput(selectedAVPort)
        }
    }

    private func makeRouteSnapshotLocked() -> AudioRouteSnapshot {
        let session = AVAudioSession.sharedInstance()
        let ports = Self.currentSessionPortDescriptors()
        let available = AudioRouteClassifier.availableRoutes(
            inputs: ports.inputs,
            outputs: ports.outputs
        )

        let outputs = session.currentRoute.outputs
        let effectivePref = routeOverrideTracker.effectivePreference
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
                    ? effectivePref.displayName
                    : primaryOutput.portName
            }
        } else {
            activeDescription = effectivePref.displayName
        }

        return AudioRouteSnapshot(
            preference: effectivePref,
            availableRoutes: available,
            activeDescription: activeDescription
        )
    }

    private static func currentSessionPortDescriptors() -> (
        inputs: [AudioPortDescriptor],
        outputs: [AudioPortDescriptor],
        all: [AudioPortDescriptor]
    ) {
        let session = AVAudioSession.sharedInstance()
        let inputs = (session.availableInputs ?? []).map(makePortDescriptor)
        let outputs = session.currentRoute.outputs.map(makePortDescriptor)
        return (inputs, outputs, inputs + outputs)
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
        default:
            return .other
        }
    }

    private func ensureEngineLocked() throws -> AVAudioEngine {
        if let existing = engine {
            return existing
        }
        let newEngine = AVAudioEngine()
        // Enable hardware Voice Processing AEC BEFORE connecting/starting the engine.
        // Guarded cleanly because simulator or certain routes can throw.
        do {
            try newEngine.inputNode.setVoiceProcessingEnabled(true)
            isVoiceProcessingEnabled = true
        } catch {
            isVoiceProcessingEnabled = false
            Self.logger.warning(
                "Hardware AEC (VoiceProcessing) unavailable; acoustic barge-in disabled: \(error.localizedDescription, privacy: .public)"
            )
        }

        let ttsNode = AVAudioPlayerNode()
        let earconNode = AVAudioPlayerNode()
        newEngine.attach(ttsNode)
        newEngine.attach(earconNode)
        newEngine.connect(ttsNode, to: newEngine.mainMixerNode, format: pcm24kFloatFormat)
        newEngine.connect(earconNode, to: newEngine.mainMixerNode, format: pcm24kFloatFormat)

        if let oldObserver = engineConfigObserver {
            NotificationCenter.default.removeObserver(oldObserver)
        }
        engineConfigObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: newEngine,
            queue: nil
        ) { [weak self] _ in
            self?.handleEngineConfigurationChange()
        }

        self.engine = newEngine
        self.ttsPlayerNode = ttsNode
        self.earconPlayerNode = earconNode
        return newEngine
    }

    private func rampTTSVolumeLocked(to target: Float) {
        duckRampGeneration &+= 1
        let myGen = duckRampGeneration
        guard let node = ttsPlayerNode else { return }

        let clampedTarget = min(max(target, 0.0), 1.0)
        let startVolume = node.volume
        guard abs(startVolume - clampedTarget) > 0.01 else {
            node.volume = clampedTarget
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
                guard playbackGeneration == generation, let node = ttsPlayerNode else {
                    continuation.resume(returning: false)
                    return
                }
                tracker.increment()
                node.scheduleBuffer(box.buffer, completionCallbackType: .dataPlayedBack) { _ in
                    tracker.decrement()
                }
                if !node.isPlaying {
                    node.play()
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
