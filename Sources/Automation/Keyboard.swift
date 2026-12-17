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

    static func togglesBoard(_ key: Int, _ flags: CGEventFlags) -> Bool {
        key == 44 && modifiers(flags) == [.maskControl, .maskAlternate, .maskCommand]
    }

    /// ⌃V: Clipboard history.
    static func opensClipboard(_ key: Int, _ flags: CGEventFlags) -> Bool {
        key == 9 && modifiers(flags) == .maskControl
    }

    /// ⌃⇧V: paste the previous clip without opening anything.
    static func pastesPrevious(_ key: Int, _ flags: CGEventFlags) -> Bool {
        key == 9 && modifiers(flags) == [.maskControl, .maskShift]
    }

    static func startsRecording(_ key: Int, _ flags: CGEventFlags) -> Bool {
        key == 15 && modifiers(flags) == [.maskControl, .maskAlternate, .maskCommand]
    }

    static func stopsRecording(_ key: Int, _ flags: CGEventFlags) -> Bool {
        key == 1 && modifiers(flags) == [.maskControl, .maskAlternate, .maskCommand]
    }

    var toggleBoard: () -> Void = {}
    var openClipboard: () -> Void = {}
    var pastePrevious: () -> Void = {}
    /// True while Automation's own window has the keyboard. It is non-activating, so the app underneath
    /// still looks frontmost and would otherwise get snippets and app shortcuts typed into the window.
    var isUnifiedWindowKey: () -> Bool = { false }
    /// ⌘C or ⌘X anywhere: the clipboard is about to change.
    var onCopyKeystroke: () -> Void = {}
    /// ⌘V in another app: a Paste Stack moves to its next clip.
    var onPasteKeystroke: () -> Void = {}
    var startRecording: () -> Void = {}
    var stopRecording: () -> Void = {}
    let voiceKeys = VoiceKeys()
    private let expansion = Expansion()
    var tapFailed: (() -> Void)?
    private let appCommands = AppCommands()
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
        let events = [CGEventType.keyDown, .keyUp, .leftMouseDown, .rightMouseDown, .otherMouseDown, .otherMouseUp, .flagsChanged, .scrollWheel].reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
            options: .defaultTap, eventsOfInterest: CGEventMask(events), callback: { proxy, type, event, ptr in
                let keyboard = Unmanaged<Keyboard>.fromOpaque(ptr!).takeUnretainedValue()
                return keyboard.consume(type, event, proxy) ? nil : Unmanaged.passUnretained(event)
            }, userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return false }
        tap = port
        CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, port, 0), .commonModes)
        return true
    }

    private func consume(_ type: CGEventType, _ event: CGEvent, _ proxy: CGEventTapProxy) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            expansion.reset()
            held.removeAll()
            voiceKeys.reset()
            if !start() { DispatchQueue.main.async { [weak self] in self?.tapFailed?() } }
            return false
        }
        if type == .scrollWheel { return voiceKeys.consumeScroll(event) }
        if voiceKeys.consume(type, event) { expansion.reset(); return true }
        if type == .otherMouseUp || type == .flagsChanged { return false }
        let key = Int(event.getIntegerValueField(.keyboardEventKeycode))
        if type == .keyUp { return held.remove(key) != nil }
        guard type == .keyDown else { expansion.reset(); return false }
        let repeating = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        let globals: [((Int, CGEventFlags) -> Bool, () -> Void)] = [
            (Self.togglesBoard, toggleBoard), (Self.opensClipboard, openClipboard),
            (Self.pastesPrevious, pastePrevious), (Self.startsRecording, startRecording),
            (Self.stopsRecording, stopRecording),
        ]
        for (matches, action) in globals where matches(key, event.flags) {
            expansion.reset()
            if held.insert(key).inserted && !repeating {
                DispatchQueue.main.async(execute: action)
            }
            return true
        }
        let unifiedWindowKey = isUnifiedWindowKey()
        // Watch, never swallow: the app still gets its ⌘C, ⌘X and ⌘V.
        if Self.modifiers(event.flags) == .maskCommand && !repeating && (key == 8 || key == 7 || key == 9) {
            if key == 9 {
                if !unifiedWindowKey { DispatchQueue.main.async { [onPasteKeystroke] in onPasteKeystroke() } }
            } else {
                DispatchQueue.main.async { [onCopyKeystroke] in onCopyKeystroke() }
            }
            expansion.reset()
            return false
        }
        // Typing in Automation's window must not expand snippets or reach T3 Code underneath.
        if unifiedWindowKey {
            expansion.reset()
            return false
        }
        if expansion.handle(event, proxy: proxy) ||
            appCommands.handle(key: key, flags: event.flags, repeating: event.getIntegerValueField(.keyboardEventAutorepeat) != 0) {
            held.insert(key)
            return true
        }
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
