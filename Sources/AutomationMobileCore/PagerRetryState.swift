/// One monitor per nonempty outbox. A reconnect can race the last POST of a batch.
public struct PagerRetryState: Sendable {
    private var online: Bool?
    private var recovered = false
    private var delay = 5

    public init() {}

    public mutating func pathChanged(online newValue: Bool) -> Bool {
        defer { online = newValue }
        guard online == false && newValue else { return false }
        recovered = true
        delay = 5
        return true
    }

    public mutating func nextDelay(active: Bool) -> Int? {
        guard active, online != false else { return nil }
        if recovered {
            recovered = false
            return 0
        }
        defer { delay = min(60, delay * 2) }
        return delay
    }
}
