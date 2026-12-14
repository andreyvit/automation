import AppKit

enum VoiceKey: Equatable {
    case dictate, lock, send, cancel, paste, useRaw, pasteRaw

    static func match(_ key: Int, _ flags: CGEventFlags) -> Self? {
        let mods = Keyboard.modifiers(flags).subtracting(.maskSecondaryFn)
        switch (key, mods) {
        case (96, []): return .dictate
        case (96, .maskShift): return .lock
        case (96, .maskCommand), (106, []): return .send
        case (9, [.maskControl, .maskCommand]): return .paste
        case (9, [.maskControl, .maskCommand, .maskShift]): return .useRaw
        case (9, [.maskControl, .maskCommand, .maskAlternate]): return .pasteRaw
        case (53, []): return .cancel
        default: return nil
        }
    }

    static func mouse(_ button: Int) -> Self? {
        switch button {
        case 2: .send
        case 3: .dictate
        case 4: .lock
        default: nil
        }
    }
}

final class VoiceKeys {
    private let voice = Dictation()
    private var held = [Int: (action: VoiceKey, down: CGEventTimestamp)]()

    static func isTap(down: CGEventTimestamp, up: CGEventTimestamp) -> Bool {
        up >= down && up - down < 300_000_000
    }
    private var chord = false
    private var available = false
    private(set) var aqua = false

    func refresh() {
        aqua = !NSRunningApplication.runningApplications(withBundleIdentifier: "com.electron.aqua-voice").isEmpty
        available = !aqua
            && FileManager.default.isReadableFile(atPath: Dictation.directory.appending(path: "Function.key").path)
    }

    func reset() {
        held.removeAll()
        chord = false
        if voice.active { voice.perform(.cancel) }
    }

    func consume(_ type: CGEventType, _ event: CGEvent) -> Bool {
        let mouse = type == .otherMouseDown || type == .otherMouseUp
        let number = Int(event.getIntegerValueField(mouse ? .mouseEventButtonNumber : .keyboardEventKeycode))
        let id = mouse ? 1000 + number : number
        if type == .keyUp || type == .otherMouseUp {
            guard let press = held.removeValue(forKey: id) else { return false }
            if press.action == .dictate { voice.release(tap: Self.isTap(down: press.down, up: event.timestamp)) }
            return true
        }
        guard available || voice.active else { return false }
        if type == .flagsChanged {
            // NX_DEVICERCMDKEYMASK + NX_DEVICERALTKEYMASK
            let both = event.flags.rawValue & 0x50 == 0x50
            if both && !chord { voice.perform(.lock) }
            chord = both
            return false
        }
        guard type == .keyDown || type == .otherMouseDown else { return false }
        if held[id] != nil { return true }
        guard let action = mouse ? VoiceKey.mouse(number) : VoiceKey.match(number, event.flags),
              action != .cancel || voice.active,
              mouse || event.getIntegerValueField(.keyboardEventAutorepeat) == 0 else { return false }
        held[id] = (action, event.timestamp)
        voice.perform(action)
        return true
    }
}
