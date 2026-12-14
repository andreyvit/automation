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

    func refresh(enabled: Bool) {
        queue.async { self.apply(enabled) }
    }

    func stop() {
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
