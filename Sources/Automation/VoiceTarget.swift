import AppKit
import Carbon.HIToolbox

/// Capture on the main thread before recording. Never activate or refocus an app.
struct VoiceTarget {
    let bundleID: String
    let name: String
    private let terminal: Bool
    private let app: NSRunningApplication
    private let window: AXUIElement
    private let focus: AXUIElement?
    private static var pasting = false

    // Copies kept by the dictation session and the paste callback share one record.
    private final class History {
        var last: VoiceInsertion?
        var join = VoiceJoin()
        var protected = Set<String>()
    }
    private let history = History()

    // Electron may expose only the window until an accessibility client opts in.
    private static var preparedEditor: NSRunningApplication?

    static func prepareEditor(_ app: NSRunningApplication) {
        guard app.bundleIdentifier == "com.anysphere.sand", preparedEditor != app,
              AXIsProcessTrusted() else { return }
        preparedEditor = app
        DispatchQueue.global(qos: .userInitiated).async {
            guard !app.isTerminated else { return }
            let ax = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(ax, 0.1)
            if AXUIElementSetAttributeValue(ax, "AXManualAccessibility" as CFString, kCFBooleanTrue) != .success {
                DispatchQueue.main.async {
                    if preparedEditor == app { preparedEditor = nil }
                }
            }
        }
    }

    private let manualPaste: Bool

    static func acceptsFocus(role: String, editable: @autoclosure () throws -> Bool, terminal: Bool, manualPaste: Bool,
                             secure: Bool, enabled: Bool) rethrows -> Bool {
        guard !secure, enabled else { return false }
        if manualPaste { return true }
        switch role {
        case "AXTextField", "AXTextArea", "AXComboBox", "AXSearchField": return true
        case "AXGroup", "AXWindow", "AXUnknown", "AXScrollArea", "AXWebArea": return try terminal || editable()
        default: return false
        }
    }

    init?(manualPaste: Bool = false) {
        precondition(Thread.isMainThread)
        guard !IsSecureEventInputEnabled(), AXIsProcessTrusted(),
              let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != getpid(), let id = app.bundleIdentifier else { return nil }
        let ax = AXUIElementCreateApplication(app.processIdentifier)
        guard AXUIElementSetMessagingTimeout(ax, 0.03) == .success else { return nil }
        do {
            guard let window = try Self.element(ax, kAXFocusedWindowAttribute) else { return nil }
            let focus = try Self.element(ax, kAXFocusedUIElementAttribute)
            // Some terminal surfaces expose only a window or a custom view.
            let terminal = ["com.apple.Terminal", "com.googlecode.iterm2", "com.cmuxterm.app",
                            "com.mitchellh.ghostty", "net.kovidgoyal.kitty", "org.alacritty"].contains(id)
            if let focus {
                guard AXUIElementSetMessagingTimeout(focus, 0.03) == .success,
                      let role = try Self.attribute(focus, kAXRoleAttribute) as? String,
                      try Self.acceptsFocus(role: role, editable: Self.attribute(focus, "AXEditable") as? Bool == true,
                                            terminal: terminal, manualPaste: manualPaste,
                                            secure: Self.attribute(focus, kAXSubroleAttribute) as? String == kAXSecureTextFieldSubrole,
                                            enabled: Self.attribute(focus, kAXEnabledAttribute) as? Bool != false)
                else { return nil }
            } else if !terminal && !manualPaste { return nil }
            self.manualPaste = manualPaste
            guard !app.isTerminated, app == NSWorkspace.shared.frontmostApplication,
                  !IsSecureEventInputEnabled() else { return nil }
            self.terminal = terminal
            self.app = app
            bundleID = id
            name = app.localizedName ?? id
            self.window = window
            self.focus = focus
        } catch { return nil }
    }

    private enum Failure: Error { case inaccessible }

    // Missing optional attributes are normal. A timeout invalidates the whole snapshot.
    private static func attribute(_ node: AXUIElement, _ key: String) throws -> CFTypeRef? {
        var value: CFTypeRef?
        switch AXUIElementCopyAttributeValue(node, key as CFString, &value) {
        case .success: return value
        case .noValue, .attributeUnsupported: return nil
        default: throw Failure.inaccessible
        }
    }

    private static func element(_ node: AXUIElement, _ key: String) throws -> AXUIElement? {
        guard let value = try attribute(node, key) else { return nil }
        guard CFGetTypeID(value) == AXUIElementGetTypeID() else { throw Failure.inaccessible }
        return (value as! AXUIElement)
    }

    private func current() -> Bool {
        guard !app.isTerminated, let now = VoiceTarget(manualPaste: manualPaste), now.app == app,
              CFEqual(window, now.window) else { return false }
        switch (focus, now.focus) {
        case (nil, nil): return true
        case let (a?, b?): return CFEqual(a, b)
        default: return false
        }
    }

    private static func range(_ value: CFTypeRef) -> NSRange? {
        guard CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(value as! AXValue, .cfRange, &range),
              range.location >= 0, range.length >= 0,
              range.location < NSNotFound - range.length else { return nil }
        return NSRange(location: range.location, length: range.length)
    }

    private static func axRange(_ range: NSRange) -> AXValue? {
        var value = CFRange(location: range.location, length: range.length)
        return AXValueCreate(.cfRange, &value)
    }

    private func selection() -> NSRange? {
        guard let focus, let value = try? Self.attribute(focus, kAXSelectedTextRangeAttribute),
              let range = Self.range(value) else { return nil }
        // A paste into a multi-cursor editor could replace more than one range.
        do {
            if let all = try Self.attribute(focus, kAXSelectedTextRangesAttribute) {
                guard let ranges = all as? [AnyObject], ranges.count == 1,
                      Self.range(ranges[0]) == range else { return nil }
            }
        } catch { return nil }
        return range
    }

    private func select(_ range: NSRange) -> Bool {
        guard let focus, let value = Self.axRange(range) else { return false }
        return AXUIElementSetAttributeValue(focus, kAXSelectedTextRangeAttribute as CFString, value) == .success
    }

    private func text(in range: NSRange, selected: Bool) -> String? {
        guard let focus, let parameter = Self.axRange(range) else { return nil }
        // Some web editors expose the selection but not arbitrary text ranges.
        if selected {
            do {
                if let text = try Self.attribute(focus, kAXSelectedTextAttribute) { return text as? String }
            } catch { return nil }
        }
        var value: CFTypeRef?
        switch AXUIElementCopyParameterizedAttributeValue(
            focus, kAXStringForRangeParameterizedAttribute as CFString, parameter, &value
        ) {
        case .success: return value as? String
        case .parameterizedAttributeUnsupported, .attributeUnsupported, .noValue, .notImplemented:
            guard let full = try? Self.attribute(focus, kAXValueAttribute) as? String else { return nil }
            return VoiceInsertion.substring(full, in: range)
        default: return nil
        }
    }

    private func post(_ code: Int, flags: CGEventFlags = []) -> Bool {
        guard let source = CGEventSource(stateID: .privateState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(code), keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(code), keyDown: false),
              !IsSecureEventInputEnabled(), !app.isTerminated,
              app == NSWorkspace.shared.frontmostApplication else { return false }
        for event in [down, up] {
            event.flags = flags
            event.postToPid(app.processIdentifier)
        }
        return true
    }

    func enter() {
        precondition(Thread.isMainThread)
        guard !manualPaste, !Self.pasting, current() else { return }
        _ = post(kVK_Return)
    }

    /// Success means the requested events were posted. macOS provides no insertion receipt.
    func paste(_ text: String, send: Bool, timing: VoiceTiming? = nil, protected: Set<String> = [], completion: @escaping (Bool) -> Void) {
        paste(text, send: send, replacing: nil, timing: timing, protected: protected, completion: completion)
    }

    func replacePrevious(_ polished: String, with raw: String, completion: @escaping (Bool) -> Void) {
        precondition(Thread.isMainThread)
        guard let last = history.last, last.matches(history.join.apply(polished, protected: history.protected)) else { return completion(false) }
        paste(raw, send: false, replacing: last, completion: completion)
    }

    private func paste(_ originalText: String, send: Bool, replacing previous: VoiceInsertion?, timing: VoiceTiming? = nil,
                       protected: Set<String> = [],
                       completion: @escaping (Bool) -> Void) {
        precondition(Thread.isMainThread)
        timing?.mark("checking focus")
        guard !(manualPaste && send), !Self.pasting, !originalText.isEmpty, current() else { return completion(false) }
        Self.pasting = true
        func finish(_ success: Bool) {
            Self.pasting = false
            completion(success)
        }

        timing?.mark("snapshot clipboard")
        let board = NSPasteboard.general
        let original = board.changeCount
        guard let saved = Self.snapshot(board) else { return finish(false) }
        timing?.mark("clipboard saved")
        let cursor = previous == nil ? selection() : nil
        let start = send ? nil : cursor?.location
        var join = previous == nil ? VoiceJoin() : history.join
        if !terminal, let cursor, cursor.length == 0, cursor.location > 0 {
            let count = min(cursor.location, 32)
            let range = NSRange(location: cursor.location - count, length: count)
            if let before = text(in: range, selected: false), before.utf16.count == count {
                join = VoiceJoin(before: before)
            }
        }
        let text = join.apply(originalText, protected: previous == nil ? protected : history.protected)
        timing?.mark(text == originalText ? "join unchanged" : "join adjusted")
        guard current(), board.changeCount == original else { return finish(false) }
        let transient = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
        let owned = board.declareTypes([.string, transient], owner: nil)
        func restore() {
            guard board.changeCount == owned else { return }
            board.clearContents()
            if !saved.isEmpty { board.writeObjects(saved) }
        }
        func postPaste() -> Bool {
            board.changeCount == owned && post(kVK_ANSI_V, flags: .maskCommand)
        }
        guard board.setData(Data(), forType: transient), board.setString(text, forType: .string),
              board.changeCount == owned else {
            restore()
            return finish(false)
        }
        let posted = previous?.replace(current: current, selection: selection, read: self.text(in:selected:),
                                       select: select, paste: postPaste) ?? postPaste()
        guard posted else {
            restore()
            return finish(false)
        }
        timing?.mark("paste posted")
        if let timing, let start, let focus {
            let expected = start + text.utf16.count
            // A moved caret is a proxy for insertion, not a screen repaint timestamp.
            func checkCaret(_ attempt: Int) {
                guard let value = try? Self.attribute(focus, kAXSelectedTextRangeAttribute),
                      let range = Self.range(value) else { return }
                if range.location == expected && range.length == 0 {
                    timing.mark("caret advanced")
                } else if attempt < 3 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(30 << attempt)) {
                        checkCaret(attempt + 1)
                    }
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(20)) { checkCaret(0) }
        }
        history.join = join
        history.protected = protected
        history.last = start.flatMap { VoiceInsertion(text, at: $0) }
        // Give Electron and terminal event loops time to read the pasteboard.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            let success = !send || (current() && board.changeCount == owned && post(kVK_Return))
            restore()
            finish(success)
        }
    }

    // Materialize lazy representations while their original owner still serves them.
    private static func snapshot(_ board: NSPasteboard) -> [NSPasteboardItem]? {
        guard let items = board.pasteboardItems else { return board.types?.isEmpty == true ? [] : nil }
        var copies: [NSPasteboardItem] = []
        for item in items {
            let copy = NSPasteboardItem()
            guard !item.types.isEmpty else { return nil }
            for type in item.types {
                guard let data = item.data(forType: type), copy.setData(data, forType: type) else { return nil }
            }
            copies.append(copy)
        }
        return copies
    }
}

/// AX offsets and lengths count UTF-16 code units. Swift String equality also
/// accepts canonically equivalent spellings, which is too loose for replacement.
struct VoiceInsertion {
    let range: NSRange
    private let text: String

    init?(_ text: String, at start: Int) {
        let length = text.utf16.count
        guard length > 0, start >= 0, start < NSNotFound - length else { return nil }
        self.text = text
        range = NSRange(location: start, length: length)
    }

    func matches(_ candidate: String?) -> Bool {
        guard let candidate else { return false }
        return candidate.utf16.elementsEqual(text.utf16)
    }

    static func substring(_ value: String, in range: NSRange) -> String? {
        // Range(_:in:) can yield an index halfway through a surrogate pair.
        guard let indices = Range(range, in: value),
              indices.lowerBound.samePosition(in: value) != nil,
              indices.upperBound.samePosition(in: value) != nil else { return nil }
        return String(value[indices])
    }

    func replace(current: () -> Bool, selection: () -> NSRange?, read: (NSRange, Bool) -> String?,
                 select: (NSRange) -> Bool, paste: () -> Bool) -> Bool {
        let caret = NSRange(location: NSMaxRange(range), length: 0)
        guard let original = selection(), original == caret || original == range,
              matches(read(range, original == range)), current(), selection() == original else { return false }

        guard original == range || select(range), selection() == range, current(),
              matches(read(range, true)), selection() == range, paste() else {
            // Don't undo a new user selection or touch a field that lost focus.
            if original == caret, current(), selection() == range { _ = select(caret) }
            return false
        }
        return true
    }
}
