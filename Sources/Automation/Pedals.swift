import AppKit
import IOKit.hid
import OSLog

/// Watch the keyboard service itself. Bluetooth can connect before this service exists.
final class Pedals {
    private static let log = Logger(subsystem: "com.andreyvit.Automation", category: "Pedals")
    private static let product = "Bluetooth Music Pedal"
    private static let vendorID = 1256
    private static let productID = 28705
    private static let property = "UserKeyMapping" as CFString
    private static let queue = DispatchQueue(label: "Automation.Pedals")
    private var port: IONotificationPortRef?
    private var iterator: io_iterator_t = 0
    private var wake: NSObjectProtocol?

    static let mapping: [[String: UInt64]] = [
        ["HIDKeyboardModifierMappingSrc": 0x70000004b, "HIDKeyboardModifierMappingDst": 0x70000006b], // Page Up → F16
        ["HIDKeyboardModifierMappingSrc": 0x70000004e, "HIDKeyboardModifierMappingDst": 0x70000003e]  // Page Down → F5
    ]

    func start() {
        guard port == nil, let port = IONotificationPortCreate(kIOMainPortDefault) else { return }
        self.port = port
        let match = IOServiceMatching("IOHIDEventService") as NSMutableDictionary
        match[kIOPropertyMatchKey] = ["Product": Self.product, "VendorID": Self.vendorID,
                                     "ProductID": Self.productID] as NSDictionary
        let status = IOServiceAddMatchingNotification(port, kIOFirstMatchNotification, match, { _, iterator in
            Pedals.drain(iterator)
        }, nil, &iterator)
        guard status == KERN_SUCCESS else {
            Self.log.error("Could not register pedal notifications: \(status)")
            return
        }
        // Drain the initial matches to map an already connected pedal and arm notifications.
        Self.drain(iterator)
        IONotificationPortSetDispatchQueue(port, Self.queue)
        wake = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { _ in
            Self.queue.asyncAfter(deadline: .now() + 1) { Self.apply(registryID: nil) }
        }
    }

    deinit {
        if let wake { NSWorkspace.shared.notificationCenter.removeObserver(wake) }
        if iterator != 0 { IOObjectRelease(iterator) }
        if let port { IONotificationPortDestroy(port) }
    }

    private static func drain(_ iterator: io_iterator_t) {
        while true {
            let service = IOIteratorNext(iterator)
            guard service != 0 else { break }
            defer { IOObjectRelease(service) }
            var id: UInt64 = 0
            if IORegistryEntryGetRegistryEntryID(service, &id) == KERN_SUCCESS {
                queue.async { [id] in apply(registryID: id) }
            }
        }
    }

    static func matches(_ service: IOHIDServiceClient) -> Bool {
        func value(_ name: String) -> AnyObject? {
            IOHIDServiceClientCopyProperty(service, name as CFString)
        }
        return IOHIDServiceClientConformsTo(service, 1, 6) != 0 &&
            value("VendorID") as? Int == vendorID && value("ProductID") as? Int == productID &&
            value("Product") as? String == product && value("Transport") as? String == "Bluetooth"
    }

    private static func apply(registryID: UInt64?, attempt: Int = 0) {
        let client = IOHIDEventSystemClientCreateSimpleClient(kCFAllocatorDefault)
        let services = IOHIDEventSystemClientCopyServices(client) as? [IOHIDServiceClient] ?? []
        var found = false
        var failed = false
        for service in services {
            if let registryID, IOHIDServiceClientGetRegistryID(service) as? UInt64 != registryID { continue }
            guard matches(service) else { continue }
            found = true
            if IOHIDServiceClientSetProperty(service, property, mapping as CFArray),
               let actual = IOHIDServiceClientCopyProperty(service, property) as? [[String: UInt64]],
               actual == mapping {
                log.notice("Verified Bluetooth Music Pedal: left F16, right F5")
            } else {
                failed = true
            }
        }
        // The HID event server can lag behind IOKit registration.
        guard failed || (!found && registryID != nil) else { return }
        guard attempt < 5 else {
            log.error("Pedal disappeared or the mapping could not be verified.")
            return
        }
        queue.asyncAfter(deadline: .now() + 1) { apply(registryID: registryID, attempt: attempt + 1) }
    }
}
