import AppKit
import IOKit.hid
import os

/// One AKP03E rev 2. Call on main. Images and USB traffic run on a serial queue.
final class Deck {
    private let io = DeckIO()
    var connectionChanged: ((Bool) -> Void)?
    private let onEvent: (DeckEvent) -> Void
    private var observers: [NSObjectProtocol] = []
    private var power = DeckPower()
    private var generation = 0

    init(onEvent: @escaping (DeckEvent) -> Void) {
        self.onEvent = onEvent
    }

    func start() {
        guard observers.isEmpty else { return }
        let center = NSWorkspace.shared.notificationCenter
        for name in DeckPower.notifications {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                guard let self, !self.observers.isEmpty, let awake = self.power.update(note.name) else { return }
                self.setAwake(awake)
            })
        }
        setAwake(true)
    }

    private func setAwake(_ awake: Bool) {
        generation += 1
        guard awake else {
            connectionChanged?(false)
            io.queue.async { [io] in io.close() }
            return
        }
        let deliver: (DeckEvent) -> Void = { [weak self, generation] event in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == generation else { return }
                self.onEvent(event)
            }
        }
        let connection: (Bool) -> Void = { [weak self, generation] connected in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == generation else { return }
                self.connectionChanged?(connected)
            }
        }
        io.queue.async { [io] in
            io.connection = connection
            io.onEvent = deliver
            io.connect()
        }
    }

    /// Pass upright artwork. The driver scales it to 60×60 and compensates for panel rotation.
    func setImage(_ image: CGImage, at index: Int) {
        guard (0..<DeckDisplay.keyCount).contains(index) else { return }
        io.queue.async { [io] in io.enqueue(image, at: index) }
    }

    func stop() {
        guard !observers.isEmpty else { return }
        let center = NSWorkspace.shared.notificationCenter
        observers.forEach { center.removeObserver($0) }
        observers.removeAll()
        power = DeckPower()
        generation += 1
        io.queue.sync { io.close() }
    }

    deinit { stop() }
}

// System and screen sleep can overlap. Resume once both are awake.
struct DeckPower {
    static let notifications = [NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification,
                                NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification]
    private var systemAsleep = false
    private var screensAsleep = false
    private var awake: Bool { !systemAsleep && !screensAsleep }

    mutating func update(_ name: Notification.Name) -> Bool? {
        let previous = awake
        switch name {
        case NSWorkspace.willSleepNotification: systemAsleep = true
        case NSWorkspace.didWakeNotification: systemAsleep = false
        case NSWorkspace.screensDidSleepNotification: screensAsleep = true
        case NSWorkspace.screensDidWakeNotification: screensAsleep = false
        default: return nil
        }
        return previous == awake ? nil : awake
    }
}

private final class DeckIO {
    let queue = DispatchQueue(label: "Automation.Deck", qos: .userInitiated)
    var onEvent: ((DeckEvent) -> Void)?
    var connection: ((Bool) -> Void)?
    private let log = Logger(subsystem: "com.andreyvit.Automation", category: "Deck")
    private var manager: IOHIDManager?
    private var device: IOHIDDevice?
    private var retry: DispatchWorkItem?
    private var keepAlive: DispatchSourceTimer?
    private var input = DeckInput()
    private var display = DeckDisplay()
    private var pending: [Int: CGImage] = [:]

    func enqueue(_ image: CGImage, at index: Int) {
        let schedule = pending.isEmpty
        pending[index] = image
        guard schedule else { return }
        // Collapse a burst of panel changes into one frame, including repeated edits to a key.
        queue.asyncAfter(deadline: .now() + .milliseconds(4)) { [self] in
            encodePending()
            guard device != nil else { return }
            do {
                var reports = 0
                try display.update { report in
                    try write(report)
                    reports += 1
                }
                if reports > 0 { log.notice("Updated display (\(reports) reports)") }
            }
            catch { failed(error) }
        }
    }

    private func encodePending() {
        for (index, image) in pending { display.set(image, at: index) }
        pending.removeAll(keepingCapacity: true)
    }

    func connect() {
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, 0)
        self.manager = manager
        // The same VID/PID also exposes a boot keyboard. Leave that interface alone.
        IOHIDManagerSetDeviceMatching(manager, [
            kIOHIDVendorIDKey: 0x0300, kIOHIDProductIDKey: 0x3002,
            kIOHIDPrimaryUsagePageKey: 0xFFA0,
        ] as CFDictionary)
        IOHIDManagerSetDispatchQueue(manager, queue)
        let context = Unmanaged.passUnretained(self).toOpaque()
        // Keep both the manager and C callback context alive until IOKit drains the queue.
        IOHIDManagerSetCancelHandler(manager) { [self, manager] in
            withExtendedLifetime((self, manager)) {}
        }
        IOHIDManagerRegisterDeviceMatchingCallback(manager, { context, result, sender, device in
            let io = Unmanaged<DeckIO>.fromOpaque(context!).takeUnretainedValue()
            guard let current = io.manager, sender == Unmanaged.passUnretained(current).toOpaque(),
                  io.device == nil, io.retry == nil else { return }
            guard result == kIOReturnSuccess else { return io.failed(HIDError(result)) }
            io.attached(device)
        }, context)
        IOHIDManagerRegisterDeviceRemovalCallback(manager, { context, _, _, device in
            let io = Unmanaged<DeckIO>.fromOpaque(context!).takeUnretainedValue()
            if io.device === device { io.detached() }
        }, context)
        IOHIDManagerRegisterInputReportCallback(manager, { context, result, sender, _, _, bytes, count in
            let io = Unmanaged<DeckIO>.fromOpaque(context!).takeUnretainedValue()
            guard let device = io.device, let manager = io.manager,
                  sender == Unmanaged.passUnretained(device).toOpaque() ||
                  sender == Unmanaged.passUnretained(manager).toOpaque() else { return }
            guard result == kIOReturnSuccess else { return io.failed(HIDError(result)) }
            guard count >= 10 else { return }
            if let event = io.input.receive(UnsafeBufferPointer(start: bytes, count: count)) {
                io.onEvent?(event)
            }
        }, context)
        let result = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeSeizeDevice))
        if result != kIOReturnSuccess { failed(HIDError(result)) }
        IOHIDManagerActivate(manager)
    }

    private func attached(_ device: IOHIDDevice) {
        self.device = device
        encodePending()
        do { try display.initialize(write: write) }
        catch { return failed(error) }
        log.notice("AKP03E initialized")
        connection?(true)

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 30, repeating: 30, leeway: .seconds(1))
        timer.setEventHandler { [weak self] in
            guard let self, self.device != nil else { return }
            do { try self.write(DeckReport.keepAlive) }
            catch { self.failed(error) }
        }
        keepAlive = timer
        timer.resume()
    }

    private func detached() {
        if device != nil { connection?(false) }
        keepAlive?.cancel()
        keepAlive = nil
        device = nil
        input = DeckInput()
    }

    func close() {
        retry?.cancel()
        retry = nil
        if device != nil { try? write(DeckReport.sleep) }
        detached()
        if let manager {
            self.manager = nil
            IOHIDManagerClose(manager, 0)
            IOHIDManagerCancel(manager)
        }
    }

    private func failed(_ error: Error) {
        guard retry == nil else { return }
        log.error("AKP03E I/O failed (\(String(describing: error), privacy: .public)). Retrying in two seconds.")
        detached()
        // Activation can invoke the match callback inline. Tear down after it returns.
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.retry = nil
            self.close()
            self.connect()
        }
        retry = work
        queue.asyncAfter(deadline: .now() + 2, execute: work)
    }

    private struct HIDError: Error {
        let result: IOReturn
        init(_ result: IOReturn) { self.result = result }
    }

    private func write(_ report: Data) throws {
        guard let device else { throw HIDError(kIOReturnNoDevice) }
        let result = report.withUnsafeBytes { bytes in
            IOHIDDeviceSetReport(device, kIOHIDReportTypeOutput, 0,
                                 bytes.bindMemory(to: UInt8.self).baseAddress!, bytes.count)
        }
        guard result == kIOReturnSuccess else { throw HIDError(result) }
    }
}
