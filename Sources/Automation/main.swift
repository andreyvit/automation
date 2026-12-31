import AVFoundation
import AppKit
import Contacts
import EventKit
import OSLog
import ServiceManagement

enum Action: Equatable {
    case media(Media)
    case t3(String)

    init?(_ event: DeckEvent) {
        switch event {
        case .key(let index):
            guard PanelTile.allCases.indices.contains(index) else { return nil }
            self = .t3(PanelTile.allCases[index].rawValue.lowercased())
        case .effort(let delta): self = .t3(delta > 0 ? "more" : "less")
        case .speed(let delta): self = .t3(delta > 0 ? "faster" : "slower")
        case .volume(let delta): self = .media(delta > 0 ? .louder : .quieter)
        case .effortPress: self = .t3("medium")
        case .speedPress: self = .t3("toggle")
        case .volumePress: self = .media(.play)
        case .small(let index):
            let buttons: [Media] = [.previous, .mute, .next]
            guard buttons.indices.contains(index) else { return nil }
            self = .media(buttons[index])
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let setup = MainActor.assumeIsolated { Setup() }
    private lazy var meetings = MainActor.assumeIsolated { MeetingCoordinator(store: setup.meetings) }
    private var statusBar: StatusBarController?
    @MainActor private lazy var keepAwake = KeepAwake()
    private var keepAwakeError: String?
    private let keyboard = Keyboard()
    private let dictationKey = DictationKey()
    private let panels = Panels()
    private let pedals = Pedals()
    private let skills = SkillSync()
    private var clipboardMonitor: ClipboardMonitor?
    private var pasteStack: PasteStackController?
    private var mcpServer: MCPHTTPServer?
    private lazy var configuration = ConfigurationEvents { [weak self] snippets, key in
        if snippets { Snippets.refresh() }
        if key { self?.refreshVoiceKeys() }
    }
    private let t3 = T3Controller()
    private let queue = DispatchQueue(label: "Automation.T3", qos: .userInitiated)
    private let log = Logger(subsystem: "com.andreyvit.Automation", category: "Commands")
    private lazy var deck = Deck { [weak self] event in
        guard let action = Action(event) else { return }
        self?.log.notice("AJAZZ \(String(describing: event), privacy: .public)")
        switch action {
        case .media(let key): key.send()
        case .t3(let command): self?.send(command)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        _ = VoiceRules.handlers
        keyboard.toggleBoard = { [weak self] in MainActor.assumeIsolated { self?.setup.toggleBoard() } }
        // The event tap runs on the main run loop.
        keyboard.isUnifiedWindowKey = { [weak self] in MainActor.assumeIsolated { self?.setup.isPanelKey == true } }
        keyboard.startRecording = { [weak self] in
            MainActor.assumeIsolated { self?.meetings.startRecording(trigger: .manual) }
        }
        keyboard.stopRecording = { [weak self] in
            MainActor.assumeIsolated { self?.meetings.stopRecording() }
        }
        keyboard.send = { [weak self] in self?.send($0) }
        keyboard.tapFailed = { [weak self] in self?.refresh() }
        MainActor.assumeIsolated {
            startClipboard()
            setup.onToggleKeepAwake = { [weak self] enabled in
                guard let self else { return }
                updateKeepAwake(keepAwake.setEnabled(enabled))
            }
            updateKeepAwake(keepAwake.start())
            statusBar = StatusBarController(setup: setup, meetings: setup.meetings)
            meetings.start { [weak self] in MainActor.assumeIsolated { self?.setup.openRecordings() } }
            startMCPServer()
        }
        configuration.start()
        dictationKey.start()
        observeLifecycle()
        refresh()
        MainActor.assumeIsolated {
            if !setup.trusted || !UserDefaults.standard.bool(forKey: "onboarded") {
                setup.show()
                UserDefaults.standard.set(true, forKey: "onboarded")
            }
        }
        deck.connectionChanged = { [weak self] connected in
            guard let self else { return }
            if connected {
                panels.start { [weak self] image, index in self?.deck.setImage(image, at: index) }
            } else { panels.stop() }
        }
        deck.start()
        pedals.start()
        skills.start()
        log.notice("Started. Accessibility \(self.setup.trusted), keyboard \(self.setup.listening), voice shortcuts \(self.keyboard.voiceKeys.available)")
    }

    @MainActor private func updateKeepAwake(_ result: Result<Bool, KeepAwakeError>) {
        switch result {
        case .success(let enabled):
            setup.keepAwake = enabled
            if let keepAwakeError, setup.error == keepAwakeError { setup.error = nil }
            keepAwakeError = nil
        case .failure(let error):
            setup.keepAwake = keepAwake.isEnabled
            keepAwakeError = error.localizedDescription
            setup.error = keepAwakeError
        }
    }

    /// Clipboard history is optional: if its database cannot open, everything else still runs.
    @MainActor private func startClipboard() {
        let store: ClipboardStore
        do {
            store = try ClipboardStore()
        } catch {
            log.error("Clipboard history off: \(String(describing: error), privacy: .public)")
            setup.error = "Clipboard history is off: \(error)"
            return
        }
        let monitor = ClipboardMonitor(store: store)
        let stack = PasteStackController(store: store, monitor: monitor)
        monitor.onExternalCopyCaptured = { [weak stack] _ in stack?.handleExternalCopy() }
        monitor.onClipDeleted = { [weak stack] hash in stack?.handleClipDeleted(hash) }
        PasteboardCoordinator.shared.isPickerBlockingAutoPaste = { [weak setup] in setup?.isPanelKey == true }
        setup.attachClipboard(store: store, monitor: monitor, pasteStack: stack)
        keyboard.openClipboard = { [weak self] in MainActor.assumeIsolated { self?.setup.openClipboard() } }
        keyboard.pastePrevious = { [weak stack] in MainActor.assumeIsolated { stack?.pastePreviousItem() } }
        keyboard.onCopyKeystroke = { [weak monitor] in MainActor.assumeIsolated { monitor?.handleCopyKeystroke() } }
        keyboard.onPasteKeystroke = { [weak stack] in MainActor.assumeIsolated { stack?.observeUserPasteKeystroke() } }
        monitor.start()
        clipboardMonitor = monitor
        pasteStack = stack
    }

    @MainActor private func startMCPServer() {
        do {
            let config = try MCPServerConfig.load()
            let machineName = config.machine.name
            let meetingsCoordinator = self.meetings
            let meetingProvider = MCPMeetingProvider {
                await MainActor.run {
                    meetingsCoordinator.meetingStatusSnapshot(machine: machineName)
                }
            }
            let router = MCPRouter(providers: [
                MCPEventKitProvider(),
                MCPContactsProvider(),
                meetingProvider,
            ])
            let server = MCPHTTPServer(config: config, router: router)
            try server.start()
            mcpServer = server
            let endpoints = server.boundEndpoints.map { "\($0.address):\($0.port)" }.joined(separator: ", ")
            setup.mcpStatus = "Listening on \(endpoints) (\(config.machine.name))"
        } catch {
            log.error("MCP server off: \(String(describing: error), privacy: .public)")
            setup.mcpStatus = "Off: \(error.localizedDescription)"
        }
    }

    private func observeLifecycle() {
        let workspace = NSWorkspace.shared.notificationCenter
        for event in [NSWorkspace.didWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification,
                      NSWorkspace.didDeactivateApplicationNotification] {
            workspace.addObserver(forName: event, object: nil, queue: .main) { [weak self] note in
                if event == NSWorkspace.didDeactivateApplicationNotification {
                    let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                    guard app?.bundleIdentifier == "com.apple.systempreferences" else { return }
                }
                self?.refresh()
                if event == NSWorkspace.didWakeNotification { self?.dictationKey.reconnect() }
                MainActor.assumeIsolated { self?.clipboardMonitor?.refreshAccessStatus() }
            }
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        refresh()
        MainActor.assumeIsolated { clipboardMonitor?.refreshAccessStatus() }
    }

    private func refreshVoiceKeys() {
        keyboard.voiceKeys.refresh()
        let listening = MainActor.assumeIsolated { setup.listening }
        dictationKey.refresh(enabled: listening && keyboard.voiceKeys.available)
    }

    private func refresh() {
        MainActor.assumeIsolated { refreshSetup() }
    }

    @MainActor private func refreshSetup() {
        let mic = AVCaptureDevice.authorizationStatus(for: .audio)
        if setup.microphone != mic { setup.microphone = mic }
        let trusted = AXIsProcessTrusted()
        if setup.trusted != trusted { setup.trusted = trusted }
        let listening = trusted && keyboard.start()
        if setup.listening != listening { setup.listening = listening }
        refreshVoiceKeys()
        let login = SMAppService.mainApp.status
        if login != setup.login { setup.login = login }
        setup.refreshMCPPermissions()
    }

    private func send(_ command: String) {
        guard NSWorkspace.shared.frontmostApplication?.bundleIdentifier == Keyboard.bundle else { return }
        let start = DispatchTime.now()
        keyboard.pending += 1
        queue.async { [t3, log, keyboard] in
            defer { DispatchQueue.main.async { keyboard.pending -= 1 } }
            guard DispatchTime.now() < start + 1.5 else { return }
            do {
                try t3.perform(command)
                let ms = (DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000
                log.notice("\(command, privacy: .public) in \(ms) ms")
            } catch {
                log.error("\(command, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        MainActor.assumeIsolated { setup.show() }
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated { meetings.confirmTerminate(sender) }
    }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated {
            keepAwake.stop()
            meetings.stop()
            clipboardMonitor?.stop()
            pasteStack?.dismiss()
        }
        mcpServer?.stop()
        dictationKey.stop()
        panels.stop()
        deck.stop()
    }
}

MCPStdioBridge.runIfRequested()
VoiceprintCLI.runIfRequested()

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
