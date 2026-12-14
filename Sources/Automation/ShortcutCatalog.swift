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
}

enum ShortcutCatalog {
    private static let keyNames = [
        0:"A", 1:"S", 3:"F", 4:"H", 5:"G", 6:"Z", 7:"X", 11:"B", 12:"Q", 13:"W",
        14:"E", 15:"R", 31:"O", 32:"U", 34:"I", 35:"P", 37:"L", 38:"J", 40:"K",
        43:",", 45:"N", 46:"M", 47:".", 49:"Space"
    ]

    static func chord(_ key: Int, _ flags: CGEventFlags) -> String {
        var result = ""
        if flags.contains(.maskControl) { result += "⌃" }
        if flags.contains(.maskAlternate) { result += "⌥" }
        if flags.contains(.maskShift) { result += "⇧" }
        return result + (keyNames[key] ?? "?")
    }

    private static func ai(_ command: String, _ name: String, _ detail: String = "") -> ShortcutRow {
        let flags: CGEventFlags = command == "grok-alt" ? [.maskControl, .maskShift] : .maskControl
        let code = keyNames.keys.first { Keyboard.command($0, flags) == command }
        return ShortcutRow(name: name, keys: code.map { chord($0, flags) } ?? "?", detail: detail)
    }

    static var sections: [ShortcutSection] {
        let apps = AppShortcut.all.map { app in
            let installed = app.identifier.flatMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) } != nil
            let action = app.switchBack ? "Switch back" : "Hide"
            return ShortcutRow(name: app.name, keys: chord(app.key, app.modifiers),
                               detail: installed ? action : "Not installed")
        }
        let models = ["astra", "sol", "fable", "opus", "neon", "grok", "grok-alt"].compactMap { command -> ShortcutRow? in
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
            .init(title: "Voice", icon: "waveform", rows: [
                .init(name: "Tap to toggle · hold to talk", keys: "F5", detail: "Mic · Mouse 4"),
                .init(name: "Tap to toggle · hold to talk", keys: "⇧F5", detail: ""),
                .init(name: "Hold to talk", keys: "Right ⌘", detail: "500 ms"),
                .init(name: "Hands-free", keys: "Mouse 5", detail: ""),
                .init(name: "Send", keys: "F16", detail: "Middle click · ⌘F5"),
                .init(name: "Cancel and keep", keys: "Esc", detail: ""),
                .init(name: "Paste last", keys: "⌃⌘V", detail: ""),
                .init(name: "Undo cleanup", keys: "⌃⇧⌘V", detail: "In place"),
                .init(name: "Paste last raw", keys: "⌃⌥⌘V", detail: "")
            ])
        ] + Snippets.sections(formKeys: Set(Snippets.forms.map(\.trigger)))
    }
}
