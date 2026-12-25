import Foundation

/// Consumes only a change flag per 100 ms capture chunk. A single bit of
/// variation counts as signal, even when the speaker is silent.
public struct USBMicSignal: Sendable {
    public private(set) var deadline: TimeInterval?
    public private(set) var warned = false
    private var changingChunks = 0
    public enum Loss: Sendable { case flatSamples, noCallbacks }
    private var lossTime: TimeInterval?
    private var lastChunk: TimeInterval?

    // USB noise gates turn ordinary pauses into digital silence. Keep the
    // heuristic dormant. Any future warning needs its own tone, never the route cue.
    public let monitorsSignal: Bool

    public init() { monitorsSignal = false }

    init(monitorsSignal: Bool) { self.monitorsSignal = monitorsSignal }

    public static func varies(_ pcm16: Data) -> Bool {
        pcm16.withUnsafeBytes { bytes in
            guard bytes.count >= 4 else { return false }
            let first = bytes.loadUnaligned(as: Int16.self)
            for i in stride(from: 2, to: bytes.count - 1, by: 2) {
                if bytes.loadUnaligned(fromByteOffset: i, as: Int16.self) != first { return true }
            }
            return false
        }
    }

    /// Returns time from timeout to sustained recovery once per loss.
    @discardableResult
    public mutating func observe(changing: Bool, now: TimeInterval) -> TimeInterval? {
        guard monitorsSignal else { return nil }
        if let lastChunk, now - lastChunk > 0.3 { changingChunks = 0 }
        lastChunk = now
        guard changing else {
            changingChunks = 0
            return nil
        }
        changingChunks = min(10, changingChunks + 1)
        if changingChunks == 10 { warned = false }
        if !warned && (deadline != nil || changingChunks == 10) { deadline = now + 2 }
        guard !warned, let lossTime else { return nil }
        self.lossTime = nil
        return max(0, now - lossTime)
    }

    /// The same deadline covers a stream of constant samples and no callbacks.
    public mutating func check(now: TimeInterval) -> Bool {
        checkLoss(now: now) != nil
    }

    public mutating func checkLoss(now: TimeInterval) -> Loss? {
        guard let deadline, now >= deadline, disconnect() else { return nil }
        lossTime = now
        // Use the same callback gap as the consecutive-chunk test.
        if let lastChunk, now - lastChunk <= 0.3 { return .flatSamples }
        return .noCallbacks
    }

    public mutating func disconnect() -> Bool {
        deadline = nil
        changingChunks = 0
        guard !warned else { return false }
        warned = true
        return true
    }

    public mutating func rebuild() {
        deadline = nil
        changingChunks = 0
        lastChunk = nil
    }
}
