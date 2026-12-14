import AppKit

final class AppCommands {
    enum Action: Equatable {
        case music(MusicCommand)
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
        .init(37, "⌃⌥⌘L", "Favorite", .music(.favorite)),
        .init(2, "⌃⌥⌘D", "Dislike", .music(.dislike)),
        .init(45, "⌃⌥⌘N", "Neutral", .music(.neutral)),
        .init(35, "⌃⌥⌘P", "What’s playing", .music(.nowPlaying))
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
        case .music(let command):
            DispatchQueue.main.async { self.runMusic(command) }
        }
        return true
    }

    enum MusicCommand: CaseIterable {
        case favorite, dislike, neutral, nowPlaying

        var script: String {
            """
            if application id "com.apple.Music" is not running then return {}
            with timeout of 2 seconds
                tell application id "com.apple.Music"
                    try
                        set activeTrack to current track
                        if activeTrack is missing value then return {}
                        set trackName to name of activeTrack
                    on error number -1728
                        return {}
                    end try
                    \(trackAction)
                end tell
            end timeout
            """
        }

        var trackAction: String {
            let changed: String
            let unchanged: String
            switch self {
            case .nowPlaying:
                return "return {trackName, artist of activeTrack}"
            case .favorite:
                (changed, unchanged) = ("Added to favorites", "Already in favorites")
            case .dislike:
                (changed, unchanged) = ("Disliked", "Already disliked")
            case .neutral:
                (changed, unchanged) = ("Marked neutral", "Already neutral")
            }
            // Use Music's pLov code so the script also compiles with the older “loved” spelling.
            let favorite = self == .favorite
            let dislike = self == .dislike
            return """
            if («class pLov» of activeTrack is \(favorite)) and (disliked of activeTrack is \(dislike)) then
                return {"\(unchanged)", trackName}
            end if
            set «class pLov» of activeTrack to \(favorite)
            set disliked of activeTrack to \(dislike)
            return {"\(changed)", trackName}
            """
        }
    }

    private func runMusic(_ command: MusicCommand) {
        var error: NSDictionary?
        let result = NSAppleScript(source: command.script)?.executeAndReturnError(&error)
        if error?[NSAppleScript.errorNumber] as? Int == -1743 {
            show("Music access denied", "Check Privacy & Security → Automation")
        } else if error != nil || result == nil {
            show("Music command failed", error?[NSAppleScript.errorMessage] as? String ?? "Apple Music")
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
