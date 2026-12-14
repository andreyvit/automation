import AppKit

final class AppCommands {
    enum Action: Equatable {
        case shortcut(String)
        case nowPlaying
        case keystroke(CGKeyCode, CGEventFlags)
    }

    private struct Binding {
        let key: Int
        let row: ShortcutRow
        let action: Action

        init(_ key: Int, _ keys: String, _ name: String, _ action: Action, _ detail: String = "") {
            self.key = key
            row = ShortcutRow(name: name, keys: keys, detail: detail)
            self.action = action
        }
    }

    private static let music: [Binding] = [
        .init(37, "⌃⌥⌘L", "Favorite", .shortcut("Apple Music Favorite")),
        .init(2, "⌃⌥⌘D", "Dislike", .shortcut("Apple Music Dislike")),
        .init(45, "⌃⌥⌘N", "Neutral", .shortcut("Apple Music Neutral")),
        .init(35, "⌃⌥⌘P", "What’s playing", .nowPlaying)
    ]

    // Arrow keys carry the numeric pad and function bits on macOS.
    private static let arrow: CGEventFlags = [.maskCommand, .maskNumericPad, .maskSecondaryFn]
    private static let workflowy: [Binding] = [
        .init(2, "⌃D", "Done", .keystroke(36, .maskCommand), "⌘↩"),
        .init(1, "⌃S", "Task", .keystroke(25, [.maskCommand, .maskAlternate]), "⌥⌘9"),
        .init(7, "⌃X", "Delete", .keystroke(51, [.maskCommand, .maskShift]), "⇧⌘⌫"),
        .init(14, "⌃E", "Expand", .keystroke(125, arrow), "⌘↓"),
        .init(8, "⌃C", "Collapse", .keystroke(126, arrow), "⌘↑")
    ]

    static var sections: [ShortcutSection] {
        [
            .init(title: "Apple Music", icon: "music.note", rows: music.map(\.row)),
            .init(title: "Workflowy", icon: "list.bullet", rows: workflowy.map(\.row))
        ]
    }

    static func action(key: Int, flags: CGEventFlags, bundle: @autoclosure () -> String?) -> Action? {
        let mods = Keyboard.modifiers(flags)
        if mods == [.maskControl, .maskAlternate, .maskCommand] {
            return music.first { $0.key == key }?.action
        }
        guard mods == .maskControl, let binding = workflowy.first(where: { $0.key == key }),
              bundle() == "com.workflowy.desktop" else { return nil }
        return binding.action
    }

    func handle(key: Int, flags: CGEventFlags, repeating: Bool) -> Bool {
        lazy var front = NSWorkspace.shared.frontmostApplication
        guard let action = Self.action(key: key, flags: flags, bundle: front?.bundleIdentifier) else { return false }
        if repeating { return true }
        switch action {
        case .keystroke(let code, let modifiers):
            guard let pid = front?.processIdentifier,
                  let down = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true),
                  let up = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false) else { return false }
            for event in [down, up] {
                event.flags = modifiers
                event.postToPid(pid)
            }
        case .shortcut(let name):
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/shortcuts")
                process.arguments = ["run", name]
                process.standardInput = FileHandle.nullDevice
                process.standardOutput = FileHandle.nullDevice
                do {
                    try process.run()
                    process.waitUntilExit()
                    if process.terminationStatus == 0 { return }
                } catch {
                    NSLog("Could not run %@: %@", name, error.localizedDescription)
                }
                DispatchQueue.main.async { self.show("Shortcut failed", name) }
            }
        case .nowPlaying:
            DispatchQueue.main.async { self.nowPlaying() }
        }
        return true
    }

    static let metadataScript = """
        if application id "com.apple.Music" is running then
            with timeout of 2 seconds
                tell application id "com.apple.Music"
                    set activeTrack to current track
                    return {name of activeTrack, artist of activeTrack}
                end tell
            end timeout
        end if
        """

    private func nowPlaying() {
        var error: NSDictionary?
        let result = NSAppleScript(source: Self.metadataScript)?.executeAndReturnError(&error)
        if error?[NSAppleScript.errorNumber] as? Int == -1743 {
            show("Music access denied", "Check Privacy & Security → Automation")
        } else if let title = result?.atIndex(1)?.stringValue, !title.isEmpty {
            show(title, result?.atIndex(2)?.stringValue ?? "")
        } else {
            show("Nothing playing", "Apple Music")
        }
    }

    private var hud: NSPanel?

    private func show(_ title: String, _ subtitle: String) {
        guard let screen = NSScreen.main else { return }
        hud?.orderOut(nil)
        let frame = screen.visibleFrame
        let width = min(420, frame.width - 32)
        let rect = NSRect(x: frame.midX - width / 2, y: frame.maxY - 110, width: width, height: 82)
        let panel = NSPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        let glass = NSVisualEffectView(frame: NSRect(origin: .zero, size: rect.size))
        glass.material = .hudWindow
        glass.state = .active
        glass.wantsLayer = true
        glass.layer?.cornerRadius = 18
        glass.layer?.masksToBounds = true
        panel.contentView = glass
        let icon = NSImageView(frame: NSRect(x: 19, y: 24, width: 34, height: 34))
        icon.image = NSImage(systemSymbolName: "music.note", accessibilityDescription: "Apple Music")
        icon.symbolConfiguration = .init(pointSize: 26, weight: .semibold)
        icon.contentTintColor = .systemPink
        glass.addSubview(icon)
        for (text, y, font) in [(title, 43.0, NSFont.systemFont(ofSize: 16, weight: .semibold)),
                                (subtitle, 20.0, NSFont.systemFont(ofSize: 13))] {
            let label = NSTextField(labelWithString: text)
            label.frame = NSRect(x: 64, y: y, width: width - 82, height: 21)
            label.font = font
            label.textColor = y == 43 ? .labelColor : .secondaryLabelColor
            label.lineBreakMode = .byTruncatingTail
            glass.addSubview(label)
        }
        hud = panel
        panel.orderFrontRegardless()
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self, weak panel] in
            guard let panel, self?.hud === panel else { return }
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.2
                panel.animator().alphaValue = 0
            } completionHandler: {
                panel.orderOut(nil)
                if self?.hud === panel { self?.hud = nil }
            }
        }
    }
}
