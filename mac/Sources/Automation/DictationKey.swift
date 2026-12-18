import IOKit.hid
import OSLog

/// Map the microphone legend on Apple keyboards without switching the function row.
final class DictationKey {
    typealias Row = [String: UInt64]
    static let source = "HIDKeyboardModifierMappingSrc"
    static let mapping: Row = [source: 0xC000000CF, "HIDKeyboardModifierMappingDst": 0x70000003E]
    private let property = "UserKeyMapping" as CFString
    private let log = Logger(subsystem: "com.andreyvit.Automation", category: "DictationKey")
    private let queue = DispatchQueue(label: "Automation.DictationKey")
    private lazy var client = IOHIDEventSystemClientCreateSimpleClient(kCFAllocatorDefault)
    private var owned = Set<UInt64>()

    static func updated(_ rows: [Row], enable: Bool, owned: Bool) -> [Row]? {
        if enable {
            guard !rows.contains(where: { $0[source] == mapping[source] }) else { return nil }
            return rows + [mapping]
        }
        guard owned, rows.contains(mapping) else { return nil }
        return rows.filter { $0 != mapping }
    }

    private var enabled = false // main queue
    private var port: IONotificationPortRef?
    private var iterator: io_iterator_t = 0
    private var pending: DispatchWorkItem?

    func start() {
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else { return }
        self.port = port
        let status = IOServiceAddMatchingNotification(port, kIOFirstMatchNotification,
            IOServiceMatching("IOHIDEventService"), { context, iterator in
                let owner = Unmanaged<DictationKey>.fromOpaque(context!).takeUnretainedValue()
                owner.drain(iterator)
                owner.reconnect()
            }, Unmanaged.passUnretained(self).toOpaque(), &iterator)
        guard status == KERN_SUCCESS else {
            log.error("Cannot watch keyboard services")
            return
        }
        drain(iterator)
        IONotificationPortSetDispatchQueue(port, .main)
    }

    private func drain(_ iterator: io_iterator_t) {
        while case let service = IOIteratorNext(iterator), service != 0 { IOObjectRelease(service) }
    }

    func reconnect() {
        // Give newly matched services time to appear in the HID event client.
        pending?.cancel()
        guard enabled else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, enabled else { return }
            queue.async { self.apply(true) }
        }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    func refresh(enabled: Bool) {
        guard self.enabled != enabled else { return }
        self.enabled = enabled
        queue.async { self.apply(enabled) }
    }

    func stop() {
        enabled = false
        pending?.cancel()
        if let port { IONotificationPortDestroy(port); self.port = nil }
        if iterator != 0 { IOObjectRelease(iterator); iterator = 0 }
        queue.sync { apply(false) }
    }

    private func apply(_ enabled: Bool) {
        guard enabled || !owned.isEmpty,
              let services = IOHIDEventSystemClientCopyServices(client) as? [IOHIDServiceClient] else { return }
        var present = Set<UInt64>()
        for service in services {
            guard IOHIDServiceClientConformsTo(service, 1, 6) != 0,
                  let id = IOHIDServiceClientGetRegistryID(service) as? UInt64,
                  let product = IOHIDServiceClientCopyProperty(service, "Product" as CFString) as? String,
                  product == "Apple Internal Keyboard / Trackpad" || product.contains("Magic Keyboard") else { continue }
            present.insert(id)
            let original = IOHIDServiceClientCopyProperty(service, property)
            guard original == nil || original is [Row],
                  let rows = Self.updated(original as? [Row] ?? [], enable: enabled, owned: owned.contains(id)) else { continue }
            guard IOHIDServiceClientSetProperty(service, property, rows as CFArray),
                  IOHIDServiceClientCopyProperty(service, property) as? [Row] == rows else {
                log.error("Could not verify Dictation key mapping")
                continue
            }
            if enabled { owned.insert(id) } else { owned.remove(id) }
            log.notice("Verified microphone key → F5: \(enabled, privacy: .public)")
        }
        owned.formIntersection(present)
    }
}
