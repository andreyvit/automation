import AppKit
import Carbon.HIToolbox

/// Retain only viable trigger prefixes. No history of typed text.
struct TriggerMatcher {
    private var prefixes = Set<String>()
    private var complete: [String: Snippet] = [:]
    private var candidates: [(text: String, boundary: Bool)] = []
    private var boundary = true

    init(_ snippets: [Snippet]) {
        for item in snippets where !item.trigger.isEmpty {
            complete[item.trigger] = item
            for i in 1...item.trigger.count { prefixes.insert(String(item.trigger.prefix(i))) }
        }
    }

    mutating func reset() {
        candidates.removeAll(keepingCapacity: true)
        boundary = true
    }

    mutating func feed(_ character: Character) -> Snippet? {
        candidates.append(("", boundary))
        boundary = !character.isLetter && !character.isNumber && character != "_"
        var next: [(String, Bool)] = []
        for (prefix, start) in candidates {
            let text = prefix + String(character)
            guard prefixes.contains(text) else { continue }
            if let item = complete[text], !item.boundary || start {
                reset()
                return item
            }
            next.append((text, start))
        }
        candidates = next
        return nil
    }
}

final class Expansion {
    private var matcher = TriggerMatcher([])
    private var observer: NSObjectProtocol?

    init() {
        reload()
        observer = NotificationCenter.default.addObserver(forName: Snippets.changed, object: nil,
                                                           queue: .main) { [weak self] _ in self?.reload() }
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    private func reload() {
        matcher = TriggerMatcher(Snippets.dates + Snippets.commits + Snippets.symbols +
                                 Snippets.coding + Snippets.forms)
    }

    private var lastPID: pid_t?
    private var lastTime: CGEventTimestamp = 0
    private static let marker: Int64 = 0x4155544F534E4950

    func reset() { matcher.reset() }

    func handle(_ event: CGEvent, proxy: CGEventTapProxy) -> Bool {
        guard event.getIntegerValueField(.eventSourceUserData) != Self.marker else { return false }
        guard event.flags.intersection([.maskControl, .maskCommand, .maskAlternate, .maskSecondaryFn]).isEmpty,
              !IsSecureEventInputEnabled(),
              let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != getpid() else { reset(); return false }
        var chars = [UniChar](repeating: 0, count: 4)
        var count = 0
        event.keyboardGetUnicodeString(maxStringLength: chars.count, actualStringLength: &count, unicodeString: &chars)
        guard count == 1, (32...126).contains(chars[0]), let scalar = UnicodeScalar(chars[0]) else {
            reset()
            return false
        }
        let pid = app.processIdentifier
        if pid != lastPID || event.timestamp &- lastTime > 4_000_000_000 { reset() }
        lastTime = event.timestamp
        lastPID = pid
        guard let item = matcher.feed(Character(scalar)), let source = CGEventSource(stateID: .privateState) else {
            return false
        }
        // Suppress the last character and erase only the prefix that reached the app.
        for _ in item.trigger.dropLast() { Self.post(51, source: source, proxy: proxy) }
        let fields = item.expanded().components(separatedBy: "\t")
        Self.type(fields[0], source: source, proxy: proxy)
        for field in fields.dropFirst() {
            Self.post(48, source: source, proxy: proxy)
            let secret = Snippets.formLabels.contains { $0.0 == item.trigger }
            // Wait for the new field (or T3's slash command) to take focus.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
                      !secret || Self.passwordField(pid) else { return }
                Self.type(field, source: source, pid: pid)
            }
        }
        return true
    }

    private static func passwordField(_ pid: pid_t) -> Bool {
        var focus: CFTypeRef?
        var role: CFTypeRef?
        guard AXUIElementCopyAttributeValue(AXUIElementCreateApplication(pid), kAXFocusedUIElementAttribute as CFString, &focus) == .success,
              let focus, CFGetTypeID(focus) == AXUIElementGetTypeID(),
              AXUIElementCopyAttributeValue(focus as! AXUIElement, kAXSubroleAttribute as CFString, &role) == .success else { return false }
        return role as? String == kAXSecureTextFieldSubrole
    }

    private static func type(_ text: String, source: CGEventSource, proxy: CGEventTapProxy? = nil, pid: pid_t? = nil) {
        for character in text {
            post(0, source: source, proxy: proxy, pid: pid, text: String(character))
        }
    }

    private static func post(_ code: CGKeyCode, source: CGEventSource, proxy: CGEventTapProxy?,
                             pid: pid_t? = nil, text: String? = nil) {
        for down in [true, false] {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down) else { continue }
            event.flags = []
            event.setIntegerValueField(.eventSourceUserData, value: marker)
            if let text {
                let units = Array(text.utf16)
                event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            }
            if let proxy { event.tapPostEvent(proxy) }
            else if let pid { event.postToPid(pid) }
        }
    }
}
