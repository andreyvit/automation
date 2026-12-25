import Foundation

extension AudioPortDescriptor {
    public var isWirelessHeadset: Bool {
        [.bluetoothHFP, .bluetoothA2DP, .bluetoothLE].contains(kind)
            && AudioRouteClassifier.classifyPort(self) != .car
    }

    // iOS gives the playback and hands-free profiles different UIDs.
    public func matchesOutput(_ other: Self) -> Bool {
        if uid == other.uid || (kind == .builtInSpeaker && other.kind == .builtInSpeaker) { return true }
        if [.headsetMic, .headphones].contains(kind), [.headsetMic, .headphones].contains(other.kind) {
            return true
        }
        return kind != other.kind && !name.isEmpty && name == other.name &&
            [.bluetoothHFP, .bluetoothA2DP, .bluetoothLE].contains(kind) &&
            [.bluetoothHFP, .bluetoothA2DP, .bluetoothLE].contains(other.kind)
    }

    fileprivate var micRank: Int {
        switch kind {
        case .usbAudio: 4
        case .headsetMic: 3
        case .builtInMic: 2
        default: 1
        }
    }

    fileprivate var outputRank: Int {
        switch kind {
        case .headphones, .headsetMic, .usbAudio: 3
        case .bluetoothA2DP, .bluetoothLE, .bluetoothHFP, .carAudio: 2
        case .builtInSpeaker: 1
        default: 0
        }
    }
}

/// An output can be represented by the input of a duplex headset.
/// A USB input alone never implies a playback device.
public struct AudioRouteChoice: Equatable, Sendable {
    public static let speaker = AudioPortDescriptor(uid: "speaker", name: "Speaker", kind: .builtInSpeaker)
    public var mic: AudioPortDescriptor?
    public var output: AudioPortDescriptor

    public init(mic: AudioPortDescriptor?, output: AudioPortDescriptor) {
        self.mic = mic
        self.output = output
    }

    public var useA2DP: Bool {
        output.isWirelessHeadset && mic?.isWirelessHeadset != true
    }

    public func matches(_ other: Self) -> Bool {
        mic?.uid == other.mic?.uid && output.matchesOutput(other.output)
    }
}

public struct AudioRouting: Sendable {
    public private(set) var active = false
    public private(set) var choice: AudioRouteChoice?
    public private(set) var manualSpeaker = false
    private var stopped: Date?
    private var inputs: [AudioPortDescriptor] = []
    private var outputs: [AudioPortDescriptor] = []

    public init() {}

    public mutating func setActive(_ value: Bool, now: Date = Date()) {
        guard active != value else { return }
        if value, let stopped, now.timeIntervalSince(stopped) >= 600 {
            choice = nil
            manualSpeaker = false
        }
        active = value
        stopped = value ? nil : now
    }

    public mutating func select(_ value: AudioRouteChoice) {
        choice = value
        manualSpeaker = value.output.kind == .builtInSpeaker
    }

    public mutating func selectManually(_ value: AudioRouteChoice, privacy: inout AudioOutputPrivacy) {
        select(value)
        // Silent Play checks privacy before it can apply the next route.
        if manualSpeaker { privacy.select(value.output) }
    }

    public var bestMic: AudioPortDescriptor? { inputs.max { $0.micRank < $1.micRank } }

    /// Call only for discovery, wake, or hardware changes. Picker changes are selections.
    @discardableResult
    public mutating func update(inputs newInputs: [AudioPortDescriptor],
                                output: AudioPortDescriptor?) -> AudioRouteChoice {
        let oldInputs = inputs
        let oldOutputs = outputs
        inputs = newInputs
        outputs = newInputs.filter { $0.outputRank > 1 && $0.kind != .usbAudio } + [AudioRouteChoice.speaker]
        if let output, output.kind != .builtInReceiver {
            outputs.insert(output, at: 0)
        }
        let bestOutput = outputs.max { $0.outputRank < $1.outputRank } ?? AudioRouteChoice.speaker
        var next = choice ?? AudioRouteChoice(mic: bestMic, output: bestOutput)
        if choice == nil, let output, AudioRouteClassifier.classifyPort(output) == .car {
            next.output = output
            next.mic = inputs.first(where: { $0.matchesOutput(output) }) ?? bestMic
        }
        if !inputs.contains(where: { $0.uid == next.mic?.uid }) {
            next.mic = bestMic
        } else if choice != nil {
            for mic in inputs where !oldInputs.contains(where: { $0.uid == mic.uid }) {
                if mic.micRank > (next.mic?.micRank ?? 0) { next.mic = mic }
            }
        }
        if !outputs.contains(where: { $0.matchesOutput(next.output) }) {
            next.output = bestOutput
        } else if choice != nil {
            for port in outputs where !oldOutputs.contains(where: { $0.matchesOutput(port) }) {
                if port.outputRank > next.output.outputRank { next.output = port }
            }
        }
        if next.output.kind != .builtInSpeaker { manualSpeaker = false }
        choice = next
        return next
    }
}

/// A category change can briefly move playback to the speaker. Only a user
/// selection or a new session may release the previous privacy expectation.
public struct AudioOutputPrivacy: Sendable {
    private var requiresPrivateOutput = false
    public init() {}

    public mutating func select(_ output: AudioPortDescriptor?) {
        requiresPrivateOutput = false
        observe(output)
    }

    public mutating func observe(_ output: AudioPortDescriptor?) {
        if let output, Self.isPrivate(output) { requiresPrivateOutput = true }
    }

    public func allows(_ output: AudioPortDescriptor?) -> Bool {
        !requiresPrivateOutput || output.map(Self.isPrivate) == true
    }

    private static func isPrivate(_ output: AudioPortDescriptor) -> Bool {
        output.isWirelessHeadset || [.headphones, .headsetMic, .usbAudio].contains(output.kind)
    }
}
