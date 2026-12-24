import AppKit
import OSLog

struct AppShortcut {
    let key: Int
    let modifiers: CGEventFlags
    let name: String
    let bundle: String
    let switchBack: Bool
    let reopen: Bool
    let allWindows: Bool

    init(_ key: Int, _ modifiers: CGEventFlags, _ name: String, _ bundle: String,
         switchBack: Bool = false, reopen: Bool = false, allWindows: Bool = false) {
        self.key = key
        self.modifiers = modifiers
        self.name = name
        self.bundle = bundle
        self.switchBack = switchBack
        self.reopen = reopen
        self.allWindows = allWindows
    }

    static let all: [AppShortcut] = {
        let option = CGEventFlags.maskAlternate
        let shift: CGEventFlags = [.maskAlternate, .maskShift]
        return [
            .init(35, option, "1Password", "com.1password.1password", reopen: true, allWindows: true),
            .init(37, option, "Calendar", "com.apple.iCal"),
            .init(38, [.maskControl, .maskAlternate], "ChatGPT", "com.openai.codex"),
            .init(38, shift, "Claude", "com.anthropic.claudefordesktop"),
            .init(49, option, "cmux", "com.cmuxterm.app", switchBack: true, allWindows: true),
            .init(3, option, "Finder", "com.apple.finder"),
            .init(12, option, "Google Chrome", "com.google.Chrome"),
            .init(11, option, "Grok Bot", "com.anysphere.sand"),
            .init(47, option, "Heynote", "com.heynote.app"),
            .init(4, option, "Mail", "com.apple.mail"),
            .init(46, shift, "Messages", "com.apple.MobileSMS"),
            .init(34, option, "Music", "com.apple.Music"),
            .init(45, shift, "Notes", "com.apple.Notes"),
            .init(35, shift, "Paw", "com.luckymarmot.Paw-setapp"),
            .init(0, option, "Safari", "com.apple.Safari", switchBack: true),
            .init(40, option, "Slack", "com.tinyspeck.slackmacgap"),
            .init(5, option, "Sublime Merge", "com.sublimemerge"),
            .init(14, option, "Sublime Text", "com.sublimetext.4"),
            .init(38, option, "T3 Code", "com.t3tools.t3code"),
            .init(6, option, "Telegram Desktop", "com.tdesktop.Telegram"),
            .init(32, option, "Ulysses", "com.soulmen.ulysses-setapp"),
            .init(15, option, "Unforgetful", "app.unforgetful.unforgetful", reopen: true),
            .init(13, option, "WorkFlowy", "com.workflowy.desktop", reopen: true, allWindows: true),
            .init(7, option, "X", ""),
            .init(1, option, "Zed", "dev.zed.Zed"),
            .init(6, shift, "Zoom", "us.zoom.xos"),
        ]
    }()

    // Safari web apps have a different identifier on each Mac.
    var identifier: String? {
        if !bundle.isEmpty { return bundle }
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/X.app")
        guard let id = Bundle(url: url)?.bundleIdentifier, id.hasPrefix("com.apple.Safari.WebApp.") else { return nil }
        return id
    }

    static func match(_ key: Int, _ flags: CGEventFlags) -> AppShortcut? {
        guard flags.contains(.maskAlternate) else { return nil }
        let mods = Keyboard.modifiers(flags)
        return all.first { $0.key == key && $0.modifiers == mods }
    }
}

final class AppSwitcher {
    private let workspace = NSWorkspace.shared
    private let log = Logger(subsystem: "com.andreyvit.Automation", category: "Switcher")
    private var history: [NSRunningApplication] = []
    private var activation: NSObjectProtocol?

    init() {
        if let current = workspace.frontmostApplication { remember(current) }
        activation = workspace.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication {
                self?.remember(app)
            }
        }
    }

    deinit {
        if let activation { workspace.notificationCenter.removeObserver(activation) }
    }

    private func remember(_ app: NSRunningApplication) {
        guard app.activationPolicy == .regular else { return }
        history.removeAll { $0.isTerminated || $0 == app }
        history.insert(app, at: 0)
    }

    func perform(_ shortcut: AppShortcut) {
        guard let id = shortcut.identifier else { return }
        if let front = workspace.frontmostApplication {
            remember(front)
            if front.bundleIdentifier == id {
                if shortcut.switchBack {
                    if let last = history.first(where: { $0.bundleIdentifier != id && !$0.isHidden }) {
                        last.activate()
                    }
                } else {
                    front.hide()
                }
                return
            }
        }
        let options: NSApplication.ActivationOptions = shortcut.allWindows ? [.activateAllWindows] : []
        if !shortcut.reopen, let running = NSRunningApplication.runningApplications(withBundleIdentifier: id)
            .first(where: { !$0.isTerminated && $0.activationPolicy == .regular }) {
            running.activate(options: options)
            return
        }
        guard let url = workspace.urlForApplication(withBundleIdentifier: id) else {
            log.error("Application unavailable: \(shortcut.name, privacy: .public)")
            return
        }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        workspace.openApplication(at: url, configuration: config) { [log] app, error in
            if let error {
                log.error("Could not open \(shortcut.name, privacy: .public): \(error.localizedDescription)")
            } else if shortcut.allWindows {
                app?.activate(options: options)
            }
        }
    }
}
