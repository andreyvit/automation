import AppKit

final class Keyboard {
    static let bundle = "com.t3tools.t3code"
    static let commands: [Int: String] = [
        0: "astra", 1: "sol", 5: "grok", 11: "fable", 31: "opus", 14: "neon",
        37: "low", 46: "medium", 4: "high", 7: "xhigh", 43: "less", 47: "more",
        45: "standard", 38: "fast", 32: "ultrafast", 3: "toggle",
    ]

    static func modifiers(_ flags: CGEventFlags) -> CGEventFlags {
        flags.intersection([.maskControl, .maskAlternate, .maskCommand, .maskShift, .maskSecondaryFn])
    }

    static func command(_ key: Int, _ flags: CGEventFlags) -> String? {
        let mods = modifiers(flags)
        if mods == [.maskControl, .maskShift] && key == 5 { return "grok-alt" }
        return mods == .maskControl ? commands[key] : nil
    }

    private let switcher = AppSwitcher()
    private var tap: CFMachPort?
    private var held = Set<Int>()
    var pending = 0
    var send: (String) -> Void = { _ in }

    func start() -> Bool {
        if let tap {
            if !CGEvent.tapIsEnabled(tap: tap) { CGEvent.tapEnable(tap: tap, enable: true) }
            return CGEvent.tapIsEnabled(tap: tap)
        }
        let events = (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue)
        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
            options: .defaultTap, eventsOfInterest: CGEventMask(events), callback: { _, type, event, ptr in
                let keyboard = Unmanaged<Keyboard>.fromOpaque(ptr!).takeUnretainedValue()
                return keyboard.consume(type, event) ? nil : Unmanaged.passUnretained(event)
            }, userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return false }
        tap = port
        CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, port, 0), .commonModes)
        return true
    }

    private func consume(_ type: CGEventType, _ event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            held.removeAll()
            _ = start()
            return false
        }
        let key = Int(event.getIntegerValueField(.keyboardEventKeycode))
        if type == .keyUp { return held.remove(key) != nil }
        if let shortcut = AppShortcut.match(key, event.flags) {
            held.insert(key)
            if event.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
                DispatchQueue.main.async { [switcher] in switcher.perform(shortcut) }
            }
            return true
        }
        guard let command = Self.command(key, event.flags),
              let app = NSWorkspace.shared.frontmostApplication, app.bundleIdentifier == Self.bundle,
              pending > 0 || T3Controller.composerFocused(app.processIdentifier) else { return false }
        held.insert(key)
        if event.getIntegerValueField(.keyboardEventAutorepeat) == 0 { send(command) }
        return true
    }
}

enum Media: Int {
    case louder = 0, quieter = 1, mute = 7, play = 16, next = 17, previous = 18

    func send() {
        for state in [0xA00, 0xB00] {
            let event = NSEvent.otherEvent(with: .systemDefined, location: .zero,
                modifierFlags: NSEvent.ModifierFlags(rawValue: UInt(state)), timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: 0, context: nil, subtype: 8, data1: rawValue << 16 | state, data2: -1)
            event?.cgEvent?.post(tap: .cghidEventTap)
        }
    }
}
