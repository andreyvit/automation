import Foundation

/// Consumes only a change flag per 100 ms capture chunk. A single bit of
/// variation counts as signal, even when the speaker is silent.
public struct USBMicSignal: Sendable {
    public private(set) var deadline: TimeInterval?
    public private(set) var warned = false
    private var changingChunks = 0
    private var lastChunk: TimeInterval?

    public init() {}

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

    public mutating func observe(changing: Bool, now: TimeInterval) {
        if let lastChunk, now - lastChunk > 0.3 { changingChunks = 0 }
        lastChunk = now
        guard changing else {
            changingChunks = 0
            return
        }
        changingChunks = min(10, changingChunks + 1)
        if changingChunks == 10 { warned = false }
        if !warned && (deadline != nil || changingChunks == 10) { deadline = now + 2 }
    }

    /// The same deadline covers a stream of constant samples and no callbacks.
    public mutating func check(now: TimeInterval) -> Bool {
        guard let deadline, now >= deadline else { return false }
        return disconnect()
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
