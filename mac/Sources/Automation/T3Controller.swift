import AppKit
import ApplicationServices

final class T3Controller {
    // Called only for matching keys. Keep the event tap responsive if T3 stalls.
    static func composerFocused(_ pid: pid_t) -> Bool {
        let ax = T3Node(element: AXUIElementCreateApplication(pid))
        AXUIElementSetMessagingTimeout(ax.element, 0.025)
        guard let focus = ax.node("AXFocusedUIElement") else { return false }
        return focus.isComposer
    }

    func perform(_ command: String) throws {
        let request = try T3Command(command)
        guard AXIsProcessTrusted() else { throw T3Error("T3 shortcuts need Accessibility access.") }
        guard let app = NSWorkspace.shared.frontmostApplication, app.bundleIdentifier == "com.t3tools.t3code" else {
            throw T3Error("T3 is not active.")
        }
        try T3Picker(app).perform(request)
        // Grok Build folded the 4.7 Fast favorite into a speed option.
        if command == "grok-alt" {
            try T3Picker(app).perform(.option(.speed, "fast"))
        }
    }
}

private struct T3Node: Equatable {
    let element: AXUIElement

    static func == (lhs: Self, rhs: Self) -> Bool { CFEqual(lhs.element, rhs.element) }

    func value(_ name: String) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &result) == .success else { return nil }
        return result
    }

    func node(_ name: String) -> Self? {
        guard let item = value(name), CFGetTypeID(item) == AXUIElementGetTypeID() else { return nil }
        return Self(element: item as! AXUIElement)
    }

    func string(_ name: String) -> String { value(name) as? String ?? "" }
    func flag(_ name: String) -> Bool? { (value(name) as? NSNumber)?.boolValue }
    var role: String { string("AXRole") }
    var title: String {
        let title = string("AXTitle")
        return title.isEmpty ? string("AXDescription") : title
    }
    var children: [Self] { (value("AXChildren") as? [AXUIElement] ?? []).map(Self.init) }
    var isComposer: Bool { role == "AXTextArea" && title.hasPrefix("Message") }
    var isSearch: Bool { string("AXPlaceholderValue") == "Search models..." }

    func focus() { AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue) }
    func press() { AXUIElementPerformAction(element, kAXPressAction as CFString) }

    func ancestor(_ test: (Self) -> Bool) -> Self? {
        var current: Self? = self
        for _ in 0..<9 {
            guard let node = current, node.role != "AXWebArea" else { break }
            if test(node) { return node }
            current = node.node("AXParent")
        }
        return nil
    }

    func find(_ depth: Int, _ test: (Self) -> Bool) -> Self? {
        if test(self) { return self }
        guard depth > 0, role != "AXTextArea" else { return nil }
        for child in children {
            if let result = child.find(depth - 1, test) { return result }
        }
        return nil
    }
}

// Keep references for one command only. Changing providers can replace the
// entire picker. Never scan the conversation or read the composer's AXValue.
private final class T3Picker {
    let app: NSRunningApplication
    let ax, window, composer, controls: T3Node
    var trigger: T3Node

    init(_ app: NSRunningApplication) throws {
        self.app = app
        let ax = T3Node(element: AXUIElementCreateApplication(app.processIdentifier))
        self.ax = ax
        AXUIElementSetMessagingTimeout(ax.element, 0.25)
        guard let window = ax.node("AXFocusedWindow"), let focus = ax.node("AXFocusedUIElement"),
              let composer = focus.ancestor({ $0.isComposer }) else {
            throw T3Error("Focus the T3 message box first.")
        }
        self.window = window
        self.composer = composer
        var button: T3Node?
        guard let controls = composer.ancestor({ node in
            button = Self.modelButton(in: node)
            return button != nil
        }), let button, button.flag("AXEnabled") != false, button.flag("AXExpanded") == false else {
            throw T3Error("T3 model picker is unavailable.")
        }
        self.controls = controls
        trigger = button
    }

    private static func modelButton(in root: T3Node) -> T3Node? {
        root.find(5) {
            guard $0.role == "AXPopUpButton" else { return false }
            let name = $0.title
            return name.contains(", ") || ["GPT-", "Claude ", "Gemini ", "Grok "].contains(where: name.hasPrefix)
        }
    }

    private var active: Bool {
        app.isActive && ax.node("AXFocusedWindow") == window
    }

    private var expanded: Bool? {
        if let state = trigger.flag("AXExpanded") { return state }
        guard let replacement = Self.modelButton(in: controls) else { return nil }
        trigger = replacement
        return replacement.flag("AXExpanded")
    }

    private func wait<T>(_ seconds: Double = 0.55, _ read: () -> T?) -> T? {
        let end = ProcessInfo.processInfo.systemUptime + seconds
        repeat {
            guard active else { return nil }
            if let result = read() { return result }
            Thread.sleep(forTimeInterval: 0.009)
        } while ProcessInfo.processInfo.systemUptime < end
        return nil
    }

    // Only Cmd-Shift-M and the displayed Cmd-digit shortcuts. Escape can
    // stop a running turn, and Return can submit the draft.
    private func shortcut(_ key: CGKeyCode, shift: Bool = false) throws {
        guard active, let down = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: false) else {
            throw T3Error("T3 lost focus.")
        }
        for event in [down, up] {
            event.flags = shift ? [.maskCommand, .maskShift] : .maskCommand
            event.postToPid(app.processIdentifier)
        }
    }

    private func searchBox() -> T3Node? {
        guard expanded == true else { return nil }
        if let search = ax.node("AXFocusedUIElement")?.ancestor({ $0.isSearch }) { return search }
        return trigger.node("AXParent")?.find(11) { $0.isSearch }
    }

    func perform(_ request: T3Command) throws {
        guard active, ax.node("AXFocusedUIElement")?.ancestor({ $0 == composer }) != nil else {
            throw T3Error("T3 composer lost focus.")
        }
        // T3 removes a leading "Ultrathink:" when changing Claude effort.
        if case .option(.effort, _) = request, trigger.title.localizedCaseInsensitiveContains("ultrathink") {
            throw T3Error("The draft controls Ultrathink. Leave its text intact.")
        }
        try shortcut(46, shift: true)
        do {
            guard let search = wait(0.75, searchBox) else { throw T3Error("T3 model picker did not open.") }
            switch request {
            case .model(let model): try select(model, from: search)
            case .option(let group, let command): try select(command, in: group, from: search)
            }
        } catch {
            try close()
            throw error
        }
        try close()
    }

    private func close() throws {
        guard active else { throw T3Error("T3 lost focus.") }
        if expanded == true {
            try shortcut(46, shift: true)
            if wait(0.32, { expanded == false ? true : nil }) == nil, active, expanded == true {
                trigger.press()
                guard wait(0.32, { expanded == false ? true : nil }) != nil else {
                    throw T3Error("T3 picker stayed open.")
                }
            }
        }
        guard active, expanded == false else { throw T3Error("Could not verify T3 picker dismissal.") }
        if ax.node("AXFocusedUIElement") != composer { composer.focus() }
        guard wait(0.3, { ax.node("AXFocusedUIElement") == composer ? true : nil }) != nil else {
            throw T3Error("Could not restore T3 composer focus.")
        }
    }

    private func select(_ model: T3Command.Model, from search: T3Node) throws {
        guard let container = search.ancestor({ node in
            node.children.contains { $0.role == "AXToolbar" && $0.title == "Providers" }
        }), let toolbar = container.children.first(where: { $0.role == "AXToolbar" }) else {
            throw T3Error("T3 provider list unavailable.")
        }
        func jump() -> CGKeyCode? {
            let keys: [CGKeyCode] = [18, 19, 20, 21, 23, 22, 26, 28, 25]
            guard let list = container.find(4, { $0.role == "AXList" }),
                  let row = list.find(6, { $0.role == "AXStaticText" && model.matchesRow($0.string("AXValue")) }),
                  let key = row.children.map({ $0.string("AXValue") }).first(where: { $0.hasPrefix("⌘") }),
                  let number = Int(key.dropFirst()), (1...9).contains(number) else { return nil }
            return keys[number - 1]
        }
        // Only the first nine rows have shortcuts. Narrow the list to the
        // provider when a favorite is offscreen or has no jump key.
        var key = jump()
        if key == nil, let provider = toolbar.find(5, { $0.role == "AXCheckBox" && $0.title == model.provider }),
           active, expanded == true {
            provider.press()
            key = wait(0.4, jump)
        }
        guard let key, active, expanded == true, searchBox() != nil else {
            throw T3Error("T3 favorite \(model.name) (\(model.provider)) unavailable.")
        }
        try shortcut(key)
        guard wait(0.65, {
            _ = expanded
            return model.matchesTrigger(trigger.title) ? true : nil
        }) != nil else { throw T3Error("T3 did not select \(model.name).") }
    }

    private func select(_ command: String, in group: T3Command.Group, from search: T3Node) throws {
        var buttons: [T3Node] = []
        var names: [String] = []
        guard let region = search.ancestor({ node in
            node.children.contains { $0.role == "AXToolbar" && $0.title == "Providers" }
        })?.node("AXParent") else { throw T3Error("T3 options not found.") }
        for node in region.children where node.role == "AXGroup" || node.role == "AXRadioGroup" {
            // Newer versions wrap reasoning controls in an extra group.
            if node.children.contains(where: { $0.role == "AXToolbar" }) { continue }
            if node.find(3, { item in
                guard item.role == "AXRadioGroup" else { return false }
                let options = item.children.filter { $0.role == "AXRadioButton" && $0.flag("AXEnabled") != false }
                let labels = options.map { T3Command.optionName($0.title) }
                guard group.matches(item.title, options: labels) else { return false }
                buttons = options
                names = labels
                return true
            }) != nil { break }
        }
        func selection() -> Int? {
            buttons.firstIndex(where: { $0.flag("AXValue") == true })
                ?? T3Command.displayedOption(group, trigger: trigger.title, choices: names)
        }
        guard let current = selection() else {
            throw T3Error("No selected \(group) option in the T3 picker.")
        }
        let target = try T3Command.destination(command, choices: names, current: current)
        guard current != target else { return }
        let button = buttons[target]
        guard active, expanded == true, button.flag("AXEnabled") == true else {
            throw T3Error("T3 option unavailable.")
        }
        button.press()
        if wait(0.12, { selection() == target ? true : nil }) != nil { return }
        // Chromium can acknowledge AXPress on a custom radio without changing it.
        try clickRadio(button)
        if wait(0.3, { selection() == target ? true : nil }) != nil { return }
        throw T3Error("T3 did not apply \(names[target]).")
    }

    private func clickRadio(_ button: T3Node) throws {
        // No pointer warping or global clicks. A held Control key must not
        // turn this into a context menu. Reject stale or covered targets.
        guard active, expanded == true, button.role == "AXRadioButton", button.flag("AXEnabled") == true else {
            throw T3Error("T3 radio button disappeared.")
        }
        AXUIElementPerformAction(button.element, "AXScrollToVisible" as CFString)
        guard let point = wait(0.13, { () -> CGPoint? in
            var origin = CGPoint.zero
            var size = CGSize.zero
            guard let position = button.value("AXPosition"), let dimensions = button.value("AXSize"),
                  CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(dimensions) == AXValueGetTypeID(),
                  AXValueGetValue(position as! AXValue, .cgPoint, &origin),
                  AXValueGetValue(dimensions as! AXValue, .cgSize, &size),
                  size.width > 0, size.height > 0 else { return nil }
            let center = CGPoint(x: origin.x + size.width / 2, y: origin.y + size.height / 2)
            var hit: AXUIElement?
            guard AXUIElementCopyElementAtPosition(ax.element, Float(center.x), Float(center.y), &hit) == .success,
                  let hit, T3Node(element: hit).ancestor({ $0 == button }) != nil else { return nil }
            return center
        }), active, expanded == true, let source = CGEventSource(stateID: .privateState),
            let down = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left),
            let up = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left)
        else { throw T3Error("Could not verify the T3 radio button under the click.") }
        for event in [down, up] {
            event.flags = []
            event.setIntegerValueField(.mouseEventClickState, value: 1)
            event.postToPid(app.processIdentifier)
        }
    }
}
