import AppKit

struct ShortcutSection {
    let title: String
    let icon: String
    let rows: [ShortcutRow]
}

struct ShortcutRow {
    let name: String
    let keys: String
    let detail: String
    var icon: NSImage? = nil
}

struct AppLookup: Equatable {
    let identifier: String?
    let url: URL?
    var installed: Bool { url != nil }
}

/// Resolve app bundle URLs and icons in one pass off the main thread.
/// Each LaunchServices lookup can take milliseconds, and the board used to run 2×26 of them while opening.
final class AppLookupCache {
    static let changed = Notification.Name("Automation.appLookupChanged")
    static let shared = AppLookupCache()

    struct Resolver {
        var identifier: (AppShortcut) -> String?
        var url: (String) -> URL?
        var icon: (URL) -> NSImage

        static let live = Resolver(
            identifier: { $0.identifier },
            url: { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) },
            icon: { NSWorkspace.shared.icon(forFile: $0.path) }
        )
    }

    private let apps: [AppShortcut]
    private let resolver: Resolver
    private let notify: () -> Void
    private let queue = DispatchQueue(label: "Automation.appLookup", qos: .userInitiated)
    private let lock = NSLock()
    private var lookups: [String: AppLookup] = [:]
    private var icons: [String: NSImage] = [:]
    private var loaded = false
    private var running = false
    private var again = false

    init(apps: [AppShortcut] = AppShortcut.all, resolver: Resolver = .live,
         notify: @escaping () -> Void = {
             DispatchQueue.main.async { NotificationCenter.default.post(name: AppLookupCache.changed, object: nil) }
         }) {
        self.apps = apps
        self.resolver = resolver
        self.notify = notify
    }

    var isLoaded: Bool { lock.withLock { loaded } }

    /// Nil until the first background pass finishes.
    func lookup(_ name: String) -> AppLookup? {
        lock.withLock { lookups[name] }
    }

    func icon(_ name: String) -> NSImage? {
        lock.withLock { lookups[name]?.url.flatMap { icons[$0.path] } }
    }

    /// Re-resolve in the background. Calls during a pass coalesce into one more pass.
    /// Posts `changed` only when an app was installed, moved or removed.
    func refresh() {
        let start = lock.withLock {
            if running { again = true; return false }
            running = true
            return true
        }
        if start { queue.async { self.resolve() } }
    }

    private func resolve() {
        while true {
            let known = lock.withLock {
                again = false
                return icons
            }
            var next: [String: AppLookup] = [:]
            var nextIcons: [String: NSImage] = [:]
            for app in apps {
                let id = resolver.identifier(app)
                let url = id.flatMap(resolver.url)
                next[app.name] = AppLookup(identifier: id, url: url)
                if let url {
                    nextIcons[url.path] = known[url.path] ?? nextIcons[url.path] ?? resolver.icon(url)
                }
            }
            let (changed, done) = lock.withLock {
                let changed = !loaded || lookups != next
                lookups = next
                icons = nextIcons
                loaded = true
                if !again { running = false }
                return (changed, !again)
            }
            if changed { notify() }
            if done { return }
        }
    }
}

enum ShortcutCatalog {
    private static let keyNames = [
        0:"A", 1:"S", 3:"F", 4:"H", 5:"G", 6:"Z", 7:"X", 9:"V", 11:"B", 12:"Q", 13:"W",
        14:"E", 15:"R", 31:"O", 32:"U", 34:"I", 35:"P", 37:"L", 38:"J", 40:"K",
        43:",", 44:"/", 45:"N", 46:"M", 47:".", 49:"Space"
    ]

    /// Apple's modifier order: ⌃⌥⇧⌘.
    static func chord(_ key: Int, _ flags: CGEventFlags) -> String {
        var result = ""
        if flags.contains(.maskControl) { result += "⌃" }
        if flags.contains(.maskAlternate) { result += "⌥" }
        if flags.contains(.maskShift) { result += "⇧" }
        if flags.contains(.maskCommand) { result += "⌘" }
        return result + (keyNames[key] ?? "?")
    }

    private static func ai(_ command: String, _ name: String, _ detail: String = "") -> ShortcutRow {
        let flags: CGEventFlags = command == "grok-alt" ? [.maskControl, .maskShift] : .maskControl
        let code = keyNames.keys.first { Keyboard.command($0, flags) == command }
        return ShortcutRow(name: name, keys: code.map { chord($0, flags) } ?? "?", detail: detail)
    }

    /// Derive the label from the live binding so the board never drifts from `Keyboard`.
    private static func binding(_ name: String, _ flags: CGEventFlags, _ matches: (Int, CGEventFlags) -> Bool,
                                detail: String = "") -> ShortcutRow {
        let code = keyNames.keys.first { matches($0, flags) }
        return ShortcutRow(name: name, keys: code.map { chord($0, flags) } ?? "?", detail: detail)
    }

    private static func recording(_ name: String, _ matches: (Int, CGEventFlags) -> Bool) -> ShortcutRow {
        binding(name, [.maskControl, .maskAlternate, .maskCommand], matches)
    }

    static var clipboardKeys: String { binding("", .maskControl, Keyboard.opensClipboard).keys }
    static var pastePreviousKeys: String { binding("", [.maskControl, .maskShift], Keyboard.pastesPrevious).keys }
    static var toggleBoardKeys: String {
        binding("", [.maskControl, .maskAlternate, .maskCommand], Keyboard.togglesBoard).keys
    }

    static var startRecordingKeys: String { recording("", Keyboard.startsRecording).keys }
    static var stopRecordingKeys: String { recording("", Keyboard.stopsRecording).keys }

    static var sections: [ShortcutSection] { sections(apps: .shared) }

    static func sections(apps lookup: AppLookupCache) -> [ShortcutSection] {
        let apps = AppShortcut.all.map { app in
            let action = app.switchBack ? "Switch back" : "Hide"
            // Until the first background pass lands, assume installed rather than block the main thread.
            let installed = lookup.lookup(app.name)?.installed ?? true
            return ShortcutRow(name: app.name, keys: chord(app.key, app.modifiers),
                               detail: installed ? action : "Not installed", icon: lookup.icon(app.name))
        }
        let models = ["astra", "sol", "opus", "fable", "neon", "grok", "grok-alt"].compactMap { command -> ShortcutRow? in
            guard case .model(let model) = try? T3Command(command) else { return nil }
            return ai(command, model.name, command == "grok-alt" ? "Fast" : "")
        }
        let deck = PanelTile.allCases.enumerated().map { index, tile in
            ShortcutRow(name: tile.rawValue, keys: (index < 3 ? "Top " : "Bottom ") + ["left", "center", "right"][index % 3], detail: "")
        }
        return [
            .init(title: "App switching", icon: "macwindow.on.rectangle", rows: apps),
            .init(title: "AI model", icon: "cpu", rows: models),
            .init(title: "AI effort", icon: "dial.medium", rows: [
                ai("low", "Low"), ai("medium", "Medium"), ai("high", "High"), ai("xhigh", "Extra High"),
                ai("less", "Decrease effort"), ai("more", "Increase effort")
            ]),
            .init(title: "AI speed", icon: "speedometer", rows: [
                ai("standard", "Standard"), ai("fast", "Fast"), ai("ultrafast", "Ultrafast", "Where available"),
                ai("toggle", "Toggle speed", "Standard ↔ fastest available")
            ]),
            .init(title: "Foot pedals", icon: "shoeprints.fill", rows: [
                .init(name: "Left pedal", keys: "F16", detail: "Page Up · Send"),
                .init(name: "Right pedal", keys: "F5", detail: "Page Down · Dictate")
            ]),
            .init(title: "AJAZZ", icon: "square.grid.3x2", rows: deck + [
                .init(name: "Effort", keys: "Left knob", detail: "Press for Medium"),
                .init(name: "System volume", keys: "Large knob", detail: "Press to play or pause"),
                .init(name: "Speed", keys: "Right knob", detail: "Press to toggle speed"),
                .init(name: "Previous track", keys: "Left button", detail: ""),
                .init(name: "Mute", keys: "Center button", detail: ""),
                .init(name: "Next track", keys: "Right button", detail: "")
            ])
        ] + AppCommands.sections + [
            .init(title: "Clipboard", icon: "doc.on.clipboard", rows: [
                binding("Clipboard history", .maskControl, Keyboard.opensClipboard),
                binding("Paste previous item", [.maskControl, .maskShift], Keyboard.pastesPrevious),
                binding("Show or hide Automation", [.maskControl, .maskAlternate, .maskCommand], Keyboard.togglesBoard)
            ]),
            .init(title: "Dictation", icon: "waveform", rows: [
                .init(name: "Tap to toggle · hold to talk", keys: "F5", detail: "Mic · Mouse 5"),
                .init(name: "Tap to toggle · hold to talk", keys: "⇧F5", detail: ""),
                .init(name: "Hold to talk", keys: "Right ⌘", detail: "500 ms"),
                .init(name: "Send", keys: "F16", detail: "Mouse 4 · ⌘F5"),
                .init(name: "Cancel and keep", keys: "Esc", detail: ""),
                .init(name: "Paste last", keys: "⌃⌘V", detail: ""),
                .init(name: "Undo cleanup", keys: "⌃⇧⌘V", detail: "In place"),
                .init(name: "Paste last raw", keys: "⌃⌥⌘V", detail: "")
            ]),
            .init(title: "Recording", icon: "record.circle", rows: [
                recording("Start meeting recording", Keyboard.startsRecording),
                recording("Stop meeting recording", Keyboard.stopsRecording)
            ])
        ] + Snippets.sections(formKeys: Set(Snippets.forms.map(\.trigger)))
    }
}
