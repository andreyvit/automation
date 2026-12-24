import Foundation

// MARK: - Audio Input Seam (Phone VPIO Mic / Future Omi BLE)

/// Platform-agnostic 16 kHz mono signed Int16 PCM microphone input seam.
/// Implemented by `LiveAudioSession` on iOS and ready for future BLE audio devices (e.g. Omi).
public protocol AudioInput: Sendable {
    func start(onPCM16k: @escaping @Sendable (Data) -> Void) async throws
    func stop() async
}

// MARK: - Audio Route Preference, Classification & Sticky Override Tracking

/// User-selectable audio route preference.
/// Mounted-phone default is `.phone` (built-in mic + phone speaker) for optimal hardware AEC.
public enum AudioRoutePreference: String, Codable, Sendable, Equatable, CaseIterable, Identifiable {
    case phone
    case car
    case airpods

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .phone:
            return "Phone"
        case .car:
            return "Car"
        case .airpods:
            return "AirPods"
        }
    }
}

/// Snapshot of the current audio route state reported by the platform audio session.
public struct AudioRouteSnapshot: Sendable, Equatable {
    public let preference: AudioRoutePreference
    public let availableRoutes: [AudioRoutePreference]
    public let activeOutput: AudioPortDescriptor?
    public let activeDescription: String
    public let inputs: [AudioPortDescriptor]
    public let activeInput: AudioPortDescriptor?
    public let preferredInputID: String?

    public init(
        preference: AudioRoutePreference,
        availableRoutes: [AudioRoutePreference],
        activeDescription: String,
        activeOutput: AudioPortDescriptor? = nil,
        inputs: [AudioPortDescriptor] = [],
        activeInput: AudioPortDescriptor? = nil,
        preferredInputID: String? = nil
    ) {
        self.preference = preference
        self.availableRoutes = availableRoutes
        self.activeOutput = activeOutput
        self.activeDescription = activeDescription
        self.inputs = inputs
        self.activeInput = activeInput
        self.preferredInputID = preferredInputID
    }
}

/// Platform-neutral representation of an `AVAudioSession` port kind for testable route classification.
public enum AudioPortKind: String, Codable, Sendable, Equatable, Hashable {
    case builtInMic
    case builtInSpeaker
    case builtInReceiver
    case carAudio
    case bluetoothHFP
    case bluetoothA2DP
    case bluetoothLE
    case headsetMic
    case headphones
    case usbAudio
    case other
}

/// Platform-neutral audio port descriptor.
public struct AudioPortDescriptor: Sendable, Equatable, Hashable {
    public let uid: String
    public let name: String
    public let kind: AudioPortKind

    public init(uid: String, name: String, kind: AudioPortKind) {
        self.uid = uid
        self.name = name
        self.kind = kind
    }

    public var hardwareIdentity: String {
        "\(kind.rawValue):\(uid)"
    }
}

/// Semantic route category for an audio port.
public enum AudioRouteCategory: String, Sendable, Equatable {
    case phone
    case car
    case airpods
    case unknown
}

/// Result of resolving a requested route preference against currently connected inputs.
public struct AudioRouteResolution: Sendable, Equatable {
    public let selectedInput: AudioPortDescriptor?
    public let effectiveRoute: AudioRoutePreference

    public init(selectedInput: AudioPortDescriptor?, effectiveRoute: AudioRoutePreference) {
        self.selectedInput = selectedInput
        self.effectiveRoute = effectiveRoute
    }
}

/// Pure, word-boundary-safe route classifier that distinguishes Phone, Car, and AirPods/Headset ports.
/// Never matches substrings like `"audi"` inside `"audio"`, and never falls back from `.airpods`
/// to a car Bluetooth device (falls back explicitly to `.phone` when the requested device is absent).
public enum AudioRouteClassifier {
    /// A receiver can expose both an input and an output. Only select its
    /// input. Explicit speaker and car selections still take precedence.
    public static func automaticExternalMic(inputs: [AudioPortDescriptor],
                                            override: AudioRoutePreference?) -> AudioPortDescriptor? {
        guard override == nil || override == .airpods else { return nil }
        return inputs.first { $0.kind == .usbAudio }
    }

    /// Use actual outputs. A USB mic or a paired headset alone says nothing about echo.
    public static func needsEchoProtection(outputs: [AudioPortDescriptor]) -> Bool {
        outputs.isEmpty || outputs.contains { port in
            switch port.kind {
            case .headphones, .builtInReceiver, .usbAudio: return false
            case .bluetoothHFP, .bluetoothA2DP, .bluetoothLE: return classifyPort(port) == .car
            default: return true
            }
        }
    }

    private static let personalHeadsetTokens: Set<String> = [
        "airpods", "airpod", "beats", "powerbeats", "earbuds", "earbud",
        "earphones", "earphone", "headset", "headphones", "headphone",
        "buds", "bose", "quietcomfort", "jabra", "shokz", "aftershokz",
        "sennheiser", "pixelbuds", "galaxybuds", "wh1000xm", "wf1000xm",
    ]

    private static let carExactTokens: Set<String> = [
        "car", "carplay", "handsfree", "uconnect", "myford", "sync",
        "mbux", "idrive", "entune", "starlink",
        "tesla", "bmw", "audi", "porsche", "mercedes", "volvo",
        "honda", "toyota", "subaru", "mazda", "lexus", "kia",
        "hyundai", "ford", "chevy", "chevrolet", "rivian", "lucid",
        "nissan", "acura", "infiniti", "vw", "volkswagen", "jeep",
        "dodge", "ram", "gmc", "cadillac", "buick", "chrysler",
        "mini", "landrover", "jaguar", "fiat", "peugeot", "renault",
        "skoda", "seat", "genesis", "polestar", "vehicle", "auto",
    ]

    private static let carMultiWordPhrases: [[String]] = [
        ["car", "audio"],
        ["car", "play"],
        ["hands", "free"],
        ["android", "auto"],
        ["land", "rover"],
        ["range", "rover"],
        ["mercedes", "benz"],
        ["alfa", "romeo"],
        ["aston", "martin"],
    ]

    /// Classifies a single audio port into `.phone`, `.car`, `.airpods`, or `.unknown`.
    public static func classifyPort(_ port: AudioPortDescriptor) -> AudioRouteCategory {
        switch port.kind {
        case .builtInMic, .builtInSpeaker, .builtInReceiver:
            return .phone
        case .carAudio:
            return .car
        case .headsetMic, .headphones:
            return .airpods
        case .bluetoothHFP, .bluetoothA2DP, .bluetoothLE:
            let tokens = tokenize(port.name)
            let tokenSet = Set(tokens)
            if !tokenSet.isDisjoint(with: personalHeadsetTokens) {
                return .airpods
            }
            if !tokenSet.isDisjoint(with: carExactTokens) || containsAnyPhrase(carMultiWordPhrases, in: tokens) {
                return .car
            }
            return .unknown
        case .usbAudio, .other:
            return .unknown
        }
    }

    /// Computes available route choices given currently connected inputs and outputs.
    public static func availableRoutes(
        inputs: [AudioPortDescriptor],
        outputs: [AudioPortDescriptor]
    ) -> [AudioRoutePreference] {
        var routes: [AudioRoutePreference] = [.phone]
        let allPorts = inputs + outputs
        if allPorts.contains(where: { classifyPort($0) == .car }) {
            routes.append(.car)
        }
        if allPorts.contains(where: { classifyPort($0) == .airpods }) {
            routes.append(.airpods)
        }
        return routes
    }

    /// Resolves the input port and effective route for a requested preference.
    /// - `.phone`: picks `.builtInMic`.
    /// - `.airpods`: picks ONLY a port classified as `.airpods` (never a car or unknown BT device);
    ///   if unavailable, falls back explicitly to `.phone` (`.builtInMic`).
    /// - `.car`: picks `.carAudio` first, then a port classified as `.car` (never AirPods/headsets);
    ///   if unavailable, falls back explicitly to `.phone` (`.builtInMic`).
    public static func resolveInput(
        for preference: AudioRoutePreference,
        from inputs: [AudioPortDescriptor]
    ) -> AudioRouteResolution {
        let builtInMic = inputs.first(where: { $0.kind == .builtInMic })

        switch preference {
        case .phone:
            return AudioRouteResolution(selectedInput: builtInMic, effectiveRoute: .phone)

        case .airpods:
            if let airpodsInput = inputs.first(where: { classifyPort($0) == .airpods }) {
                return AudioRouteResolution(selectedInput: airpodsInput, effectiveRoute: .airpods)
            }
            return AudioRouteResolution(selectedInput: builtInMic, effectiveRoute: .phone)

        case .car:
            if let carPort = inputs.first(where: { $0.kind == .carAudio })
                ?? inputs.first(where: { classifyPort($0) == .car }) {
                return AudioRouteResolution(selectedInput: carPort, effectiveRoute: .car)
            }
            return AudioRouteResolution(selectedInput: builtInMic, effectiveRoute: .phone)
        }
    }

    private static func tokenize(_ raw: String) -> [String] {
        raw.lowercased()
            .split { !$0.isLetter && !$0.isNumber }
            .map(String.init)
            .filter { !$0.isEmpty }
    }

    private static func containsAnyPhrase(_ phrases: [[String]], in tokens: [String]) -> Bool {
        for phrase in phrases {
            guard !phrase.isEmpty, tokens.count >= phrase.count else { continue }
            for start in 0...(tokens.count - phrase.count) {
                var matched = true
                for offset in 0..<phrase.count where tokens[start + offset] != phrase[offset] {
                    matched = false
                    break
                }
                if matched { return true }
            }
        }
        return false
    }
}

/// Separates the persisted `defaultPreference` (e.g. `.phone`) from a user's `temporaryOverride`
/// selected from the route menu. The temporary override sticks across category reconfigurations
/// and clears ONLY when the actual connected hardware port set (`kind:uid`) changes.
public struct AudioRouteOverrideTracker: Sendable, Equatable {
    public private(set) var defaultPreference: AudioRoutePreference
    public private(set) var temporaryOverride: AudioRoutePreference?
    public private(set) var connectedHardwarePortIDs: Set<String>
    private var hasInitializedHardwareSet: Bool

    public init(
        defaultPreference: AudioRoutePreference = .phone,
        initialHardwarePorts: [AudioPortDescriptor]? = nil
    ) {
        self.defaultPreference = defaultPreference
        self.temporaryOverride = nil
        if let initialHardwarePorts {
            self.connectedHardwarePortIDs = Self.portIdentities(initialHardwarePorts)
            self.hasInitializedHardwareSet = true
        } else {
            self.connectedHardwarePortIDs = []
            self.hasInitializedHardwareSet = false
        }
    }

    public var effectivePreference: AudioRoutePreference {
        temporaryOverride ?? defaultPreference
    }

    public mutating func setDefaultPreference(_ preference: AudioRoutePreference) {
        defaultPreference = preference
    }

    public mutating func applyTemporaryOverride(_ preference: AudioRoutePreference) {
        temporaryOverride = preference
    }

    public mutating func clearTemporaryOverride() {
        temporaryOverride = nil
    }

    /// Updates the tracked connected hardware ports.
    /// Clears `temporaryOverride` ONLY if the actual set of connected hardware port IDs changed
    /// (never on category reconfiguration or identical port lists).
    /// Returns `true` if the connected hardware set actually changed.
    @discardableResult
    public mutating func updateConnectedPorts(_ ports: [AudioPortDescriptor]) -> Bool {
        let newIDs = Self.portIdentities(ports)
        if !hasInitializedHardwareSet {
            connectedHardwarePortIDs = newIDs
            hasInitializedHardwareSet = true
            return false
        }
        if newIDs != connectedHardwarePortIDs {
            connectedHardwarePortIDs = newIDs
            temporaryOverride = nil
            return true
        }
        return false
    }

    private static func portIdentities(_ ports: [AudioPortDescriptor]) -> Set<String> {
        Set(ports.map(\.hardwareIdentity))
    }
}

// MARK: - Barge-In Monitoring Token

/// Binds a barge-in monitoring session to the exact speaking turn and active bot so stale
/// confirmations from a prior turn, bot, or disconnected session can never interrupt a new one.
public struct BargeInMonitoringToken: Sendable, Equatable, Hashable {
    public let sessionGeneration: UInt64
    public let speechGeneration: UInt64
    public let botId: String

    public init(sessionGeneration: UInt64, speechGeneration: UInt64, botId: String) {
        self.sessionGeneration = sessionGeneration
        self.speechGeneration = speechGeneration
        self.botId = botId
    }
}

// MARK: - 700 ms PCM Pre-Roll Ring Buffer + Bounded Post-Onset Reconnect Buffer

/// Circular pre-roll buffer holding an exact 700 ms window of 16 kHz mono signed Int16 PCM
/// (11,200 samples = 22,400 bytes), plus a bounded post-onset reconnect buffer (default 5 s)
/// so barge-in captures the user's very first syllables without unbounded memory growth.
public struct PCMPreRollRingBuffer: Sendable {
    public static let sampleRate: Int = 16_000
    public static let bytesPerSample: Int = MemoryLayout<Int16>.size
    public static let bytesPerSecond: Int = sampleRate * bytesPerSample // 32,000 bytes/s
    public static let defaultPreRollDurationMs: Int = 700
    public static let defaultPreRollBytes: Int = 22_400 // 11,200 samples * 2 bytes
    public static let defaultMaxPostOnsetBytes: Int = 5 * bytesPerSecond // 160,000 bytes (5 s)

    public let capacityBytes: Int
    public let maxPostOnsetBytes: Int

    private var storage: [UInt8]
    private var writeIndex: Int = 0
    private var storedCount: Int = 0

    private var frozenPreRoll: Data?
    private var postOnsetChunks: [Data] = []
    private var postOnsetByteCount: Int = 0

    public init(
        capacityBytes: Int = defaultPreRollBytes,
        maxPostOnsetBytes: Int = defaultMaxPostOnsetBytes
    ) {
        let evenCapacity = max(2, capacityBytes - (capacityBytes % 2))
        let evenMaxPostOnset = max(2, maxPostOnsetBytes - (maxPostOnsetBytes % 2))
        self.capacityBytes = evenCapacity
        self.maxPostOnsetBytes = evenMaxPostOnset
        self.storage = [UInt8](repeating: 0, count: evenCapacity)
    }

    public var currentPreRollByteCount: Int { storedCount }
    public var isFrozen: Bool { frozenPreRoll != nil }
    public var pendingHandoffAudio: [Data] { postOnsetChunks }
    public var postOnsetBytes: Int { postOnsetByteCount }

    /// Appends live 16 kHz mono Int16 PCM bytes into the rolling circular pre-roll buffer.
    public mutating func append(_ pcm16kMono: Data) {
        guard !pcm16kMono.isEmpty else { return }

        if pcm16kMono.count >= capacityBytes {
            let tailStart = pcm16kMono.count - capacityBytes
            pcm16kMono.withUnsafeBytes { raw in
                guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                let src = UnsafeBufferPointer(start: base.advanced(by: tailStart), count: capacityBytes)
                storage.replaceSubrange(0..<capacityBytes, with: src)
            }
            writeIndex = 0
            storedCount = capacityBytes
            return
        }

        let count = pcm16kMono.count
        pcm16kMono.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            let firstPart = min(count, capacityBytes - writeIndex)
            let firstSrc = UnsafeBufferPointer(start: base, count: firstPart)
            storage.replaceSubrange(writeIndex..<(writeIndex + firstPart), with: firstSrc)

            let remainder = count - firstPart
            if remainder > 0 {
                let secondSrc = UnsafeBufferPointer(start: base.advanced(by: firstPart), count: remainder)
                storage.replaceSubrange(0..<remainder, with: secondSrc)
            }
        }

        writeIndex = (writeIndex + count) % capacityBytes
        storedCount = min(capacityBytes, storedCount + count)
    }

    /// Returns a chronological snapshot of the current rolling pre-roll bytes without freezing.
    public func snapshotPreRoll() -> Data {
        guard storedCount > 0 else { return Data() }
        if storedCount < capacityBytes {
            return Data(storage[0..<storedCount])
        }
        var out = Data()
        out.reserveCapacity(capacityBytes)
        let tailCount = capacityBytes - writeIndex
        if tailCount > 0 {
            out.append(contentsOf: storage[writeIndex..<capacityBytes])
        }
        if writeIndex > 0 {
            out.append(contentsOf: storage[0..<writeIndex])
        }
        return out
    }

    /// Freezes the current 700 ms pre-roll snapshot at acoustic onset and prepares
    /// for bounded post-onset buffering while speech confirmation / Scribe connect runs.
    @discardableResult
    public mutating func freezeSnapshot() -> Data {
        let snapshot = snapshotPreRoll()
        frozenPreRoll = snapshot
        postOnsetChunks.removeAll(keepingCapacity: true)
        postOnsetByteCount = 0
        return snapshot
    }

    /// Appends post-onset PCM captured during provisional ducking or Scribe reconnect handoff.
    /// Bounded strictly to `maxPostOnsetBytes` (dropping oldest bytes while keeping Int16 alignment).
    public mutating func appendPostOnset(_ pcm16kMono: Data) {
        guard !pcm16kMono.isEmpty else { return }

        if pcm16kMono.count >= maxPostOnsetBytes {
            let trimmed = Data(pcm16kMono.suffix(maxPostOnsetBytes))
            postOnsetChunks = [trimmed]
            postOnsetByteCount = trimmed.count
            return
        }

        postOnsetChunks.append(pcm16kMono)
        postOnsetByteCount += pcm16kMono.count

        while postOnsetByteCount > maxPostOnsetBytes, !postOnsetChunks.isEmpty {
            let excess = postOnsetByteCount - maxPostOnsetBytes
            let firstCount = postOnsetChunks[0].count
            if firstCount <= excess {
                postOnsetChunks.removeFirst()
                postOnsetByteCount -= firstCount
            } else {
                // Keep 2-byte Int16 sample alignment when trimming partial chunk from front.
                let alignedTrim = min(firstCount, excess + (excess % 2))
                if alignedTrim >= firstCount {
                    postOnsetChunks.removeFirst()
                    postOnsetByteCount -= firstCount
                } else {
                    postOnsetChunks[0] = Data(postOnsetChunks[0].dropFirst(alignedTrim))
                    postOnsetByteCount -= alignedTrim
                }
            }
        }
    }

    /// Discards the frozen pre-roll and post-onset buffer after a false alarm or timeout,
    /// leaving the rolling circular ring intact for subsequent onsets.
    public mutating func discardFrozen() {
        frozenPreRoll = nil
        postOnsetChunks.removeAll(keepingCapacity: true)
        postOnsetByteCount = 0
    }

    /// Drains all buffered audio in strict chronological order for Scribe:
    /// frozen 700 ms pre-roll FIRST, followed by all post-onset reconnect chunks.
    /// Clears all buffer state afterward so audio can never be replayed twice.
    public mutating func drainAllForScribe() -> [Data] {
        var result: [Data] = []
        let preRoll = frozenPreRoll ?? snapshotPreRoll()
        if !preRoll.isEmpty {
            result.append(preRoll)
        }
        for chunk in postOnsetChunks where !chunk.isEmpty {
            result.append(chunk)
        }
        reset()
        return result
    }

    /// Drains only the post-onset handoff chunks (without touching the circular pre-roll ring).
    public mutating func drainPostOnsetOnly() -> [Data] {
        let chunks = postOnsetChunks.filter { !$0.isEmpty }
        postOnsetChunks.removeAll(keepingCapacity: false)
        postOnsetByteCount = 0
        return chunks
    }

    /// Resets both the rolling pre-roll ring and any frozen / post-onset audio.
    public mutating func reset() {
        writeIndex = 0
        storedCount = 0
        frozenPreRoll = nil
        postOnsetChunks.removeAll(keepingCapacity: false)
        postOnsetByteCount = 0
    }
}

// MARK: - Adaptive RMS Acoustic Onset Detector

public struct AdaptiveRMSOnsetConfig: Sendable, Equatable {
    public var absoluteRMSFloor: Float
    public var snrRatioThreshold: Float
    public var consecutiveFramesRequired: Int
    public var initialNoiseFloor: Float
    public var minNoiseFloor: Float
    public var maxNoiseFloor: Float
    public var noiseFloorAttackAlpha: Float
    public var noiseFloorReleaseAlpha: Float

    public init(
        absoluteRMSFloor: Float = 0.02,
        snrRatioThreshold: Float = 2.5,
        consecutiveFramesRequired: Int = 2,
        initialNoiseFloor: Float = 0.01,
        minNoiseFloor: Float = 0.002,
        maxNoiseFloor: Float = 0.25,
        noiseFloorAttackAlpha: Float = 0.05,
        noiseFloorReleaseAlpha: Float = 0.12
    ) {
        self.absoluteRMSFloor = max(0.0001, absoluteRMSFloor)
        self.snrRatioThreshold = max(1.0, snrRatioThreshold)
        self.consecutiveFramesRequired = max(1, consecutiveFramesRequired)
        self.initialNoiseFloor = min(max(initialNoiseFloor, minNoiseFloor), maxNoiseFloor)
        self.minNoiseFloor = max(0.0001, minNoiseFloor)
        self.maxNoiseFloor = max(self.minNoiseFloor, maxNoiseFloor)
        self.noiseFloorAttackAlpha = min(max(noiseFloorAttackAlpha, 0.001), 1.0)
        self.noiseFloorReleaseAlpha = min(max(noiseFloorReleaseAlpha, 0.001), 1.0)
    }
}

public struct OnsetDetectionResult: Sendable, Equatable {
    public let rms: Float
    public let noiseFloor: Float
    public let threshold: Float
    public let triggeredOnset: Bool

    public init(rms: Float, noiseFloor: Float, threshold: Float, triggeredOnset: Bool) {
        self.rms = rms
        self.noiseFloor = noiseFloor
        self.threshold = threshold
        self.triggeredOnset = triggeredOnset
    }
}

/// Tracks a smoothed ambient noise floor (adapting only when speech is NOT active)
/// and fires provisional acoustic onset when frame RMS exceeds both an absolute floor
/// and a configurable SNR ratio above ambient noise for consecutive frames.
public struct AdaptiveRMSOnsetDetector: Sendable {
    public let config: AdaptiveRMSOnsetConfig
    public private(set) var noiseFloor: Float
    public private(set) var consecutiveAboveCount: Int = 0

    public init(config: AdaptiveRMSOnsetConfig = AdaptiveRMSOnsetConfig()) {
        self.config = config
        self.noiseFloor = config.initialNoiseFloor
    }

    public var currentThreshold: Float {
        max(config.absoluteRMSFloor, noiseFloor * config.snrRatioThreshold)
    }

    /// Computes normalized RMS in [0.0, 1.0] for little-endian signed Int16 PCM data.
    public static func computeRMS(pcm16kMono: Data) -> Float {
        let sampleCount = pcm16kMono.count / MemoryLayout<Int16>.size
        guard sampleCount > 0 else { return 0 }

        var sumSquares: Double = 0
        let scale = 1.0 / 32768.0
        pcm16kMono.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            let byteCount = sampleCount * MemoryLayout<Int16>.size
            var offset = 0
            while offset < byteCount {
                let lo = UInt16(base.load(fromByteOffset: offset, as: UInt8.self))
                let hi = UInt16(base.load(fromByteOffset: offset + 1, as: UInt8.self))
                let sample = Int16(bitPattern: lo | (hi << 8))
                let normalized = Double(sample) * scale
                sumSquares += normalized * normalized
                offset += 2
            }
        }
        return Float(sqrt(sumSquares / Double(sampleCount)))
    }

    /// Evaluates one PCM frame against the adaptive ambient noise floor.
    public mutating func process(pcm16kMono: Data, isSpeechActive: Bool = false) -> OnsetDetectionResult {
        let rms = Self.computeRMS(pcm16kMono: pcm16kMono)
        return process(rms: rms, isSpeechActive: isSpeechActive)
    }

    /// Evaluates a precomputed normalized RMS value in [0.0, 1.0].
    public mutating func process(rms rawRMS: Float, isSpeechActive: Bool = false) -> OnsetDetectionResult {
        let rms = max(0, rawRMS)
        let threshold = currentThreshold
        let above = rms >= threshold

        let triggered: Bool
        if above {
            consecutiveAboveCount += 1
            triggered = consecutiveAboveCount >= config.consecutiveFramesRequired
        } else {
            consecutiveAboveCount = 0
            triggered = false
        }

        // Adapt ambient noise floor ONLY when speech is not active.
        // Avoid letting a single-frame impulse spike pollute the floor.
        if !isSpeechActive {
            if !above {
                let alpha = (rms > noiseFloor) ? config.noiseFloorAttackAlpha : config.noiseFloorReleaseAlpha
                noiseFloor = clampNoiseFloor(noiseFloor + alpha * (rms - noiseFloor))
            } else if consecutiveAboveCount >= config.consecutiveFramesRequired {
                // Slow upward tracking if sustained non-speech background noise rises abruptly.
                let slowAlpha = config.noiseFloorAttackAlpha * 0.5
                noiseFloor = clampNoiseFloor(noiseFloor + slowAlpha * (rms - noiseFloor))
            }
        }

        return OnsetDetectionResult(
            rms: rms,
            noiseFloor: noiseFloor,
            threshold: threshold,
            triggeredOnset: triggered
        )
    }

    public mutating func resetConsecutiveCount() {
        consecutiveAboveCount = 0
    }

    public mutating func reset() {
        noiseFloor = config.initialNoiseFloor
        consecutiveAboveCount = 0
    }

    private func clampNoiseFloor(_ value: Float) -> Float {
        min(max(value, config.minNoiseFloor), config.maxNoiseFloor)
    }
}

// MARK: - Two-Stage Voice Barge-In State Machine

public struct BargeInConfig: Sendable, Equatable {
    public var duckVolume: Float
    public var speechConfidenceThreshold: Double
    public var confirmTimeout: TimeInterval
    public var preRollBytes: Int
    public var maxPostOnsetBytes: Int
    public var onsetConfig: AdaptiveRMSOnsetConfig

    public init(
        duckVolume: Float = 0.3,
        speechConfidenceThreshold: Double = 0.55,
        confirmTimeout: TimeInterval = 1.0,
        preRollBytes: Int = PCMPreRollRingBuffer.defaultPreRollBytes,
        maxPostOnsetBytes: Int = PCMPreRollRingBuffer.defaultMaxPostOnsetBytes,
        onsetConfig: AdaptiveRMSOnsetConfig = AdaptiveRMSOnsetConfig()
    ) {
        self.duckVolume = min(max(duckVolume, 0.0), 1.0)
        self.speechConfidenceThreshold = min(max(speechConfidenceThreshold, 0.0), 1.0)
        self.confirmTimeout = max(0.05, confirmTimeout)
        self.preRollBytes = preRollBytes
        self.maxPostOnsetBytes = maxPostOnsetBytes
        self.onsetConfig = onsetConfig
    }
}

public enum BargeInState: Sendable, Equatable {
    case inactive
    case monitoring
    case provisionalDuck(onsetAt: Date)
    /// Speech confirmed; live tap stays running and appends incoming PCM into the bounded
    /// post-onset queue until live capture atomically drains and takes over.
    case handoffBuffering
    case confirmed
}

public enum BargeInEvent: Sendable, Equatable {
    case startMonitoring
    case playbackStarted(at: Date, coldStart: Bool)
    case duckEffective(at: Date)
    case speechClassification(confidence: Double, start: Date, end: Date)
    case stopMonitoring
    case setEnabled(Bool)
    case pcmFrame(Data, at: Date)
    case acousticOnset(at: Date)
    case postOnsetPCM(Data)
    /// Already verified speech, never a raw SoundAnalysis result.
    case speechConfirmed(confidence: Double)
    case speechRejected
    case confirmTimeout
    case completeHandoff
}

public enum BargeInAction: Sendable, Equatable {
    case duckPlayback(volume: Float)
    case freezePreRoll
    case confirmBargeIn(bufferedPCM: [Data])
    case flushHandoffPCM(bufferedPCM: [Data])
    case restorePlaybackVolume
    case discardFrozenBuffer
}

/// Pure value-type two-stage voice barge-in state machine:
/// Stage 1: Acoustic RMS onset over adaptive noise floor provisionally ducks TTS and freezes 700 ms pre-roll.
/// Stage 2: Speech classification (`SoundAnalysis`) confirms continuing speech -> transitions to
/// `.handoffBuffering` while emitting frozen pre-roll + provisional post-onset PCM, keeping the
/// live audio stream buffered continuously until `.completeHandoff` drains into live capture.
public struct BargeInStateMachine: Sendable {
    public let config: BargeInConfig
    public private(set) var state: BargeInState = .inactive
    public private(set) var bargeInEnabled: Bool
    public private(set) var ringBuffer: PCMPreRollRingBuffer
    public private(set) var onsetDetector: AdaptiveRMSOnsetDetector
    private let echoProtection: Bool
    private var armedAt: Date?
    private var duckEffectiveAt: Date?
    private var onsetRMS: Float = 0
    private var postDuckFrames: [DateInterval] = []

    public init(
        bargeInEnabled: Bool = true,
        config: BargeInConfig = BargeInConfig(),
        echoProtection: Bool = true
    ) {
        self.echoProtection = echoProtection
        self.config = config
        self.bargeInEnabled = bargeInEnabled
        self.ringBuffer = PCMPreRollRingBuffer(
            capacityBytes: config.preRollBytes,
            maxPostOnsetBytes: config.maxPostOnsetBytes
        )
        self.onsetDetector = AdaptiveRMSOnsetDetector(config: config.onsetConfig)
    }

    @discardableResult
    public mutating func handle(_ event: BargeInEvent) -> [BargeInAction] {
        switch event {
        case .startMonitoring:
            armedAt = nil
            ringBuffer.reset()
            onsetDetector.reset()
            guard bargeInEnabled else {
                state = .inactive
                return []
            }
            state = .monitoring
            return []

        case .playbackStarted(let start, let coldStart):
            guard state == .monitoring else { return [] }
            armedAt = start.addingTimeInterval(coldStart && echoProtection ? 0.30 : 0)
            return []

        case .duckEffective(let time):
            guard case .provisionalDuck = state else { return [] }
            duckEffectiveAt = time
            return []

        case .speechClassification(let confidence, let start, let end):
            if !echoProtection {
                guard case .provisionalDuck(let onset) = state, end > onset,
                      end.timeIntervalSince(onset) < config.confirmTimeout else { return [] }
                return handle(.speechConfirmed(confidence: confidence))
            }
            // A 500 ms classifier window may still describe loud playback from before the ramp.
            // Require its second half and two audible 64 ms frames to be under the new gain.
            guard case .provisionalDuck(let onset) = state, let duckEffectiveAt,
                  end.timeIntervalSince(onset) < config.confirmTimeout,
                  end.timeIntervalSince(duckEffectiveAt) >= end.timeIntervalSince(start) / 2,
                  postDuckFrames.filter({ $0.start >= start && $0.end <= end }).count >= 2
            else { return [] }
            return handle(.speechConfirmed(confidence: confidence))

        case .stopMonitoring:
            let wasDucked: Bool
            if case .provisionalDuck = state {
                wasDucked = true
            } else {
                wasDucked = false
            }
            state = .inactive
            ringBuffer.reset()
            onsetDetector.reset()
            return wasDucked ? [.restorePlaybackVolume, .discardFrozenBuffer] : []

        case .setEnabled(let enabled):
            bargeInEnabled = enabled
            if !enabled {
                let wasDucked: Bool
                if case .provisionalDuck = state {
                    wasDucked = true
                } else {
                    wasDucked = false
                }
                state = .inactive
                ringBuffer.reset()
                onsetDetector.reset()
                return wasDucked ? [.restorePlaybackVolume, .discardFrozenBuffer] : []
            }
            return []

        case .pcmFrame(let pcm, let timestamp):
            guard bargeInEnabled else { return [] }
            switch state {
            case .inactive, .confirmed:
                return []

            case .monitoring:
                ringBuffer.append(pcm)
                guard let armedAt, timestamp >= armedAt else { return [] }
                let result = onsetDetector.process(pcm16kMono: pcm, isSpeechActive: false)
                if result.triggeredOnset {
                    onsetRMS = result.rms
                    return handle(.acousticOnset(at: timestamp))
                }
                return []

            case .provisionalDuck(let onsetAt):
                // Buffer post-onset audio for Scribe while keeping rolling ring fresh for false alarms.
                ringBuffer.appendPostOnset(pcm)
                ringBuffer.append(pcm)
                if timestamp.timeIntervalSince(onsetAt) >= config.confirmTimeout {
                    return cancelProvisionalDuck()
                }
                if let duckEffectiveAt, timestamp >= duckEffectiveAt {
                    let rms = AdaptiveRMSOnsetDetector.computeRMS(pcm16kMono: pcm)
                    // Even loud echo can stay well above the noise floor. Allow some
                    // variation around the predicted residual at the new speaker gain.
                    let residual = onsetRMS * config.duckVolume
                    if rms >= max(onsetDetector.currentThreshold * 0.65, residual * 1.5) {
                        let duration = Double(pcm.count) / Double(PCMPreRollRingBuffer.bytesPerSecond)
                        postDuckFrames.append(DateInterval(start: timestamp, duration: duration))
                    }
                }
                return []

            case .handoffBuffering:
                // Continuously buffer post-confirm audio while TTS cancels and Scribe connects.
                ringBuffer.appendPostOnset(pcm)
                return []
            }

        case .acousticOnset(let timestamp):
            guard bargeInEnabled, state == .monitoring else { return [] }
            duckEffectiveAt = nil
            postDuckFrames.removeAll(keepingCapacity: true)
            ringBuffer.freezeSnapshot()
            state = .provisionalDuck(onsetAt: timestamp)
            return echoProtection ? [.duckPlayback(volume: config.duckVolume), .freezePreRoll] : [.freezePreRoll]

        case .postOnsetPCM(let pcm):
            guard bargeInEnabled else { return [] }
            switch state {
            case .provisionalDuck:
                ringBuffer.appendPostOnset(pcm)
                ringBuffer.append(pcm)
                return []
            case .handoffBuffering:
                ringBuffer.appendPostOnset(pcm)
                return []
            default:
                return []
            }

        case .speechConfirmed(let confidence):
            guard bargeInEnabled, case .provisionalDuck = state else { return [] }
            guard confidence >= config.speechConfidenceThreshold else { return [] }
            let buffered = ringBuffer.drainAllForScribe()
            state = .handoffBuffering
            return [.confirmBargeIn(bufferedPCM: buffered)]

        case .completeHandoff:
            guard state == .handoffBuffering else { return [] }
            let handoffChunks = ringBuffer.drainPostOnsetOnly()
            state = .confirmed
            return handoffChunks.isEmpty ? [] : [.flushHandoffPCM(bufferedPCM: handoffChunks)]

        case .speechRejected, .confirmTimeout:
            guard case .provisionalDuck = state else { return [] }
            return cancelProvisionalDuck()
        }
    }

    private mutating func cancelProvisionalDuck() -> [BargeInAction] {
        ringBuffer.discardFrozen()
        onsetDetector.resetConsecutiveCount()
        state = .monitoring
        return [.restorePlaybackVolume, .discardFrozenBuffer]
    }
}

// MARK: - Source position during streaming playback

/// Maps the upstream player's sample clock to speech, excluding silence while the network stalls.
/// All positions are in source seconds. Only the downstream delay uses wall-clock seconds.
public struct SpeechPlaybackClock: Sendable {
    private struct Segment: Sendable {
        var playerStart: Double
        var sourceStart: Double
    }

    private var segments: [Segment] = []
    public private(set) var scheduled: Double = 0
    private var played: Double = 0

    public init() {}

    public mutating func schedule(duration: Double, playerTime: Double?) {
        if let last = segments.last {
            let expected = last.playerStart + (scheduled - last.sourceStart)
            if let playerTime, playerTime > expected {
                segments.append(Segment(playerStart: playerTime, sourceStart: scheduled))
            }
        } else {
            segments.append(Segment(playerStart: 0, sourceStart: 0))
        }
        scheduled += duration
    }

    public mutating func didPlay(through position: Double) {
        played = min(scheduled, max(played, position))
        while segments.count > 1, segments[1].sourceStart <= played {
            segments.removeFirst()
        }
    }

    public func position(playerTime: Double?, presentationLatency: Double, rate: Double) -> Double {
        guard let playerTime, playerTime.isFinite else { return played }
        let cursor = playerTime - max(0, presentationLatency) * rate
        var ceiling = scheduled
        for segment in segments.reversed() {
            if cursor >= segment.playerStart {
                return max(played, min(ceiling, segment.sourceStart + (cursor - segment.playerStart)))
            }
            ceiling = segment.sourceStart
        }
        return played
    }
}

public struct QuickAudioRoute: Equatable, Sendable {
    public let title: String
    public let headset: String?
    public let mic: String?
    public var useSpeaker = false
}

extension AudioRouteSnapshot {
    private func shortName(_ port: AudioPortDescriptor) -> String {
        switch port.kind {
        case .bluetoothA2DP, .bluetoothHFP, .bluetoothLE:
            if port.name.localizedCaseInsensitiveContains("AirPods") { return "AirPods" }
            return AudioRouteClassifier.classifyPort(port) == .car ? "Car" : "Bluetooth"
        case .builtInSpeaker: return "Speaker"
        case .builtInReceiver: return "Earpiece"
        case .builtInMic: return "iPhone"
        case .headphones, .headsetMic: return "Wired"
        case .carAudio: return "Car"
        case .usbAudio: return "USB"
        default: return port.name
        }
    }

    private func label(_ output: AudioPortDescriptor, _ input: AudioPortDescriptor) -> String {
        let name = shortName(output)
        if input.kind == .builtInMic && [.builtInSpeaker, .builtInReceiver].contains(output.kind) { return name }
        if name == shortName(input) && output.name == input.name { return name }
        return name + " + " + (input.kind == .usbAudio ? "USB Mic" : shortName(input))
    }

    public var compactLabel: String {
        guard let output = activeOutput else { return activeDescription == "Phone Speaker" ? "Speaker" : activeDescription }
        guard let input = activeInput else { return shortName(output) + " · Mic off" }
        return label(output, input)
    }

    public var quickChoices: [QuickAudioRoute] {
        var result = [QuickAudioRoute(title: "Speaker", headset: nil, mic: nil)]
        let devices: [AudioPortKind] = [.bluetoothHFP, .bluetoothLE, .headsetMic, .carAudio]
        let headsets = inputs.filter { devices.contains($0.kind) }
        for input in headsets {
            result.append(.init(title: shortName(input), headset: input.uid, mic: input.uid))
        }
        // Build from connected hardware even when a speaker override is active.
        // Include output-only devices when iOS exposes them as the current route.
        var targets = headsets
        if let output = activeOutput, (devices + [.bluetoothA2DP, .headphones]).contains(output.kind) {
            targets.insert(output, at: 0)
        }
        for target in targets {
            let current = activeOutput == target
            for mic in inputs where mic.kind == .builtInMic || mic.kind == .usbAudio {
                result.append(.init(title: label(target, mic), headset: current ? nil : target.uid, mic: mic.uid))
            }
        }
        for usb in inputs where usb.kind == .usbAudio {
            result.append(.init(title: "Speaker + USB Mic", headset: nil, mic: usb.uid, useSpeaker: true))
        }
        var seen = Set<String>()
        return result.filter { seen.insert($0.title).inserted }
    }
}
