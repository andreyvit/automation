import AppKit
import Carbon.HIToolbox

enum VoiceKey: Equatable {
    case dictate, send, cancel, paste, useRaw, pasteRaw

    static func match(_ key: Int, _ flags: CGEventFlags) -> Self? {
        let mods = Keyboard.modifiers(flags).subtracting(.maskSecondaryFn)
        switch (key, mods) {
        case (96, []), (96, .maskShift): return .dictate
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
        case 3: .send
        case 4: .dictate
        default: nil
        }
    }
}

struct CommandHold {
    static let previewMS = 300
    static let minimumMS = 500
    enum Action { case begin, discard, finish, cancel }

    private func committed(at time: CGEventTimestamp) -> Bool {
        guard let down else { return false }
        return time >= down && time - down >= UInt64(Self.minimumMS) * 1_000_000
    }

    mutating func release(at time: CGEventTimestamp) -> Action? {
        guard down != nil else { return nil }
        defer { down = nil }
        return committed(at: time) ? .finish : .discard
    }
    private var down: CGEventTimestamp?

    mutating func update(_ type: CGEventType, key: Int, flags: CGEventFlags,
                         time: CGEventTimestamp, canStart: Bool) -> Action? {
        if type == .flagsChanged && key == kVK_RightCommand {
            // Device-specific flags distinguish right Command from the left key.
            if flags.rawValue & 0x10 != 0 {
                guard down == nil, canStart, flags.rawValue & 0x08 == 0,
                      Keyboard.modifiers(flags) == .maskCommand else { return nil }
                down = time
                return .begin
            }
            return release(at: time)
        }
        guard down != nil else { return nil }
        // Once accepted, keep recording through shortcuts, clicks and app switches.
        if committed(at: time) {
            if type == .keyDown && key == kVK_Escape {
                down = nil
                return .cancel
            }
            return nil
        }
        switch type {
        case .keyDown, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown:
            down = nil
            return .discard
        default: return nil
        }
    }
}

final class VoiceKeys {
    private var command = CommandHold()
    private let voice = Dictation()
    private var held = [Int: (action: VoiceKey, down: CGEventTimestamp)]()

    static func isTap(down: CGEventTimestamp, up: CGEventTimestamp) -> Bool {
        up >= down && up - down < 300_000_000
    }
    private(set) var available = false

    private var activation: NSObjectProtocol?

    deinit {
        if let activation { NSWorkspace.shared.notificationCenter.removeObserver(activation) }
    }

    func refresh(key: URL = VoiceProvider.function.keyURL()) {
        available = FileManager.default.isReadableFile(atPath: key.path)
        let workspace = NSWorkspace.shared
        if available, activation == nil {
            activation = workspace.notificationCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
            ) { note in
                if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication {
                    VoiceTarget.prepareEditor(app)
                }
            }
        } else if !available, let activation {
            workspace.notificationCenter.removeObserver(activation)
            self.activation = nil
        }
        if available, let app = workspace.frontmostApplication { VoiceTarget.prepareEditor(app) }
    }

    func reset() {
        held.removeAll()
        // A disabled event tap may lose the key-up. Finalize accepted speech.
        if let action = command.release(at: DispatchTime.now().uptimeNanoseconds) {
            voice.endCommand(discard: action == .discard)
        } else if voice.active {
            voice.finishInterruptedRecording()
        }
    }

    func consumeScroll(_ event: CGEvent) -> Bool { voice.consumeScroll(event) }

    func consume(_ type: CGEventType, _ event: CGEvent) -> Bool {
        let mouse = type == .otherMouseDown || type == .otherMouseUp
        let number = Int(event.getIntegerValueField(mouse ? .mouseEventButtonNumber : .keyboardEventKeycode))
        let gesture = command.update(type, key: number, flags: event.flags, time: event.timestamp,
                                    canStart: available && !voice.active)
        switch gesture {
        case .begin: voice.beginCommand()
        case .finish: voice.endCommand(discard: false, eventTime: event.timestamp)
        case .discard: voice.endCommand(discard: true)
        case .cancel:
            held[number] = (.cancel, event.timestamp)
            voice.perform(.cancel, eventTime: event.timestamp)
            return true
        case nil: break
        }
        if type == .flagsChanged { return false }
        let id = mouse ? 1000 + number : number
        if type == .keyUp || type == .otherMouseUp {
            guard let press = held.removeValue(forKey: id) else { return false }
            if press.action == .dictate { voice.release(tap: Self.isTap(down: press.down, up: event.timestamp), eventTime: event.timestamp) }
            return true
        }
        guard available || voice.active else { return false }
        guard type == .keyDown || type == .otherMouseDown else { return false }
        if held[id] != nil { return true }
        guard let action = mouse ? VoiceKey.mouse(number) : VoiceKey.match(number, event.flags),
              action != .cancel || voice.active,
              mouse || event.getIntegerValueField(.keyboardEventAutorepeat) == 0 else { return false }
        held[id] = (action, event.timestamp)
        voice.perform(action, eventTime: event.timestamp)
        return true
    }
}
