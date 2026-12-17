import AVFoundation
import AppKit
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
    private let setup = Setup()
    private lazy var meetings = MainActor.assumeIsolated { MeetingCoordinator(store: setup.meetings) }
    private var statusBar: StatusBarController?
    private let keyboard = Keyboard()
    private let dictationKey = DictationKey()
    private let panels = Panels()
    private let pedals = Pedals()
    private let skills = SkillSync()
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
        keyboard.toggleBoard = { [weak self] in self?.setup.toggleBoard() }
        keyboard.startRecording = { [weak self] in
            MainActor.assumeIsolated { self?.meetings.startRecording(trigger: .manual) }
        }
        keyboard.stopRecording = { [weak self] in
            MainActor.assumeIsolated { self?.meetings.stopRecording() }
        }
        keyboard.send = { [weak self] in self?.send($0) }
        keyboard.tapFailed = { [weak self] in self?.refresh() }
        MainActor.assumeIsolated {
            statusBar = StatusBarController(setup: setup, meetings: setup.meetings)
            meetings.start { [weak self] in self?.setup.openRecordings() }
        }
        configuration.start()
        dictationKey.start()
        observeLifecycle()
        refresh()
        if !setup.trusted || !UserDefaults.standard.bool(forKey: "onboarded") {
            setup.show()
            UserDefaults.standard.set(true, forKey: "onboarded")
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
            }
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) { refresh() }

    private func refreshVoiceKeys() {
        keyboard.voiceKeys.refresh()
        dictationKey.refresh(enabled: setup.listening && keyboard.voiceKeys.available)
    }

    private func refresh() {
        let mic = AVCaptureDevice.authorizationStatus(for: .audio)
        if setup.microphone != mic { setup.microphone = mic }
        let trusted = AXIsProcessTrusted()
        if setup.trusted != trusted { setup.trusted = trusted }
        let listening = trusted && keyboard.start()
        if setup.listening != listening { setup.listening = listening }
        refreshVoiceKeys()
        let login = SMAppService.mainApp.status
        if login != setup.login { setup.login = login }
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
        setup.show()
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated { meetings.confirmTerminate(sender) }
    }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated { meetings.stop() }
        dictationKey.stop()
        panels.stop()
        deck.stop()
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
