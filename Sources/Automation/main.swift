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
    private let keyboard = Keyboard()
    private let dictationKey = DictationKey()
    private let panels = Panels()
    private let pedals = Pedals()
    private let skills = SkillSync()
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
        keyboard.send = { [weak self] in self?.send($0) }
        refresh()
        if !setup.trusted || !UserDefaults.standard.bool(forKey: "onboarded") {
            setup.show()
            UserDefaults.standard.set(true, forKey: "onboarded")
        }
        Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.refresh() }
        panels.start { [weak self] image, index in self?.deck.setImage(image, at: index) }
        deck.start()
        pedals.start()
        skills.start()
        log.notice("Started. Accessibility \(self.setup.trusted), keyboard \(self.setup.listening)")
    }

    private func refresh() {
        Snippets.refresh()
        keyboard.voiceKeys.refresh()
        let mic = AVCaptureDevice.authorizationStatus(for: .audio)
        if setup.microphone != mic { setup.microphone = mic }
        if setup.aqua != keyboard.voiceKeys.aqua { setup.aqua = keyboard.voiceKeys.aqua }
        let trusted = AXIsProcessTrusted()
        if setup.trusted != trusted { setup.trusted = trusted }
        let listening = trusted && keyboard.start()
        dictationKey.refresh(enabled: listening && keyboard.voiceKeys.available)
        if setup.listening != listening { setup.listening = listening }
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

    func applicationWillTerminate(_ notification: Notification) {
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
