import AppKit
import Combine

enum MeetingMenuAction: Equatable {
    case startRecording
    case stopRecording
    case keepRecording
    case ignoreMeeting
    case openRecordings
    case retry(URL)
    case dismissFailure
    case connectT3

    var title: String {
        switch self {
        case .startRecording: "Start Recording"
        case .stopRecording: "Stop Recording"
        case .keepRecording: "Keep Recording"
        case .ignoreMeeting: "Ignore This Meeting"
        case .openRecordings: "Open Recordings"
        case .retry: "Retry"
        case .dismissFailure: "Dismiss"
        case .connectT3: "Connect to T3 Code…"
        }
    }

    /// Shown as a hint in the menu. The global shortcut in `Keyboard` does the real work.
    var keyEquivalent: String {
        switch self {
        case .startRecording: "r"
        case .stopRecording: "s"
        default: ""
        }
    }
}

enum MeetingMenuEntry: Equatable {
    case info(String)
    case warning(String)
    case action(MeetingMenuAction)
    case separator
}

enum MeetingBadge: Equatable {
    case hidden
    /// Orange pill.
    case notRecording
    /// Red dot and elapsed minutes.
    case recording(minutes: Int, warning: Bool)
    /// Orange pill with elapsed minutes.
    case proposeStop(minutes: Int)
    /// Grey waveform.
    case processing
    /// Orange warning triangle.
    case failed

    var text: String? {
        switch self {
        case .notRecording: "Not recording"
        case .recording(let minutes, let warning): "\(minutes)m" + (warning ? " ⚠︎" : "")
        case .proposeStop(let minutes): "Stop? \(minutes)m"
        case .hidden, .processing, .failed: nil
        }
    }
}

/// Everything the meeting status item shows, as plain values so tests can check it without AppKit.
struct MeetingStatusPresentation: Equatable {
    /// A track that is still silent this long after start gets a warning.
    static let silenceGrace: TimeInterval = 5

    var badge: MeetingBadge
    var entries: [MeetingMenuEntry]
    var tooltip: String

    var actions: [MeetingMenuAction] {
        entries.compactMap { if case .action(let action) = $0 { action } else { nil } }
    }

    static func minutes(since start: Date, now: Date) -> Int {
        max(0, Int(now.timeIntervalSince(start) / 60))
    }

    static func meetingLine(_ meeting: DetectedMeeting) -> String {
        guard let title = meeting.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty,
              title != meeting.appName else { return meeting.appName }
        return "\(meeting.appName) (\(title))"
    }

    static func trackLine(_ name: String, _ track: TrackHealth, elapsed: TimeInterval) -> MeetingMenuEntry {
        let late = elapsed >= silenceGrace
        if let warning = track.warning?.trimmingCharacters(in: .whitespacesAndNewlines), !warning.isEmpty {
            return .warning("⚠️ \(name): \(warning)")
        }
        if late && (!track.active || track.callbacks == 0) { return .warning("⚠️ \(name): not capturing") }
        if late && !track.hasNonZeroAudio { return .warning("⚠️ \(name): no sound yet") }
        if track.hasNonZeroAudio { return .info("\(name): OK") }
        return .info("\(name): starting…")
    }

    static func healthLines(_ health: RecordingHealth, elapsed: TimeInterval) -> [MeetingMenuEntry] {
        [trackLine("Microphone", health.mic, elapsed: elapsed),
         trackLine("Call audio", health.remote, elapsed: elapsed)]
    }

    static func make(state: MeetingStatusPillState, t3Status: T3ConnectionStatus = .connected,
                     speakers: [String] = [], processingJobs: Int = 0, now: Date = Date()) -> Self {
        let open = MeetingMenuEntry.action(.openRecordings)
        switch state {
        case .hidden:
            return Self(badge: .hidden, entries: [open], tooltip: "No meeting")

        case .meetingNotRecording(let meeting):
            return Self(badge: .notRecording, entries: [
                .info("Meeting detected: \(meetingLine(meeting))"),
                .separator,
                .action(.startRecording),
                .action(.ignoreMeeting),
                .separator,
                open,
            ], tooltip: "Meeting detected, not recording")

        case .recording(let startedAt, let meeting, let health):
            let minutes = minutes(since: startedAt, now: now)
            let health = healthLines(health, elapsed: now.timeIntervalSince(startedAt))
            var entries: [MeetingMenuEntry] = [.info("Recording · \(minutes)m")]
            if let meeting { entries.append(.info(meetingLine(meeting))) }
            let names = speakers.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            if !names.isEmpty { entries.append(.info("Speakers: " + names.joined(separator: ", "))) }
            entries += [.separator] + health + [.separator, .action(.stopRecording), .separator]
            if processingJobs > 0 {
                entries.append(.info("Processing \(processingJobs) earlier recording\(processingJobs == 1 ? "" : "s")"))
            }
            entries.append(open)
            let warning = health.contains { if case .warning = $0 { true } else { false } }
            return Self(badge: .recording(minutes: minutes, warning: warning), entries: entries,
                        tooltip: "Recording for \(minutes)m" + (warning ? " — check audio" : ""))

        case .proposeStop(let startedAt, let health):
            let minutes = minutes(since: startedAt, now: now)
            return Self(badge: .proposeStop(minutes: minutes), entries: [
                .info("Meeting appears to have ended"),
                .info("Recording · \(minutes)m"),
                .separator,
                .action(.stopRecording),
                .action(.keepRecording),
                .separator,
            ] + healthLines(health, elapsed: now.timeIntervalSince(startedAt)) + [
                .separator,
                open,
            ], tooltip: "Meeting ended? Still recording, \(minutes)m")

        case .processing(let job):
            var entries: [MeetingMenuEntry]
            if job.stage.isFailure {
                entries = [.warning("⚠️ \(job.stage.label)"), .info(job.folder.lastPathComponent), .separator,
                           .action(.retry(job.folder)), .action(.dismissFailure)]
            } else {
                entries = [.info(job.stage.label), .info(job.folder.lastPathComponent)]
            }
            if processingJobs > 1 { entries.append(.info("+\(processingJobs - 1) more queued")) }
            switch t3Status {
            case .needsAuthorization: entries += [.separator, .action(.connectT3)]
            case .unavailable(let reason): entries.append(.warning("⚠️ T3 unavailable: \(reason)"))
            case .connected: break
            }
            entries += [.separator, open]
            return Self(badge: job.stage.isFailure ? .failed : .processing, entries: entries,
                        tooltip: job.stage.isFailure ? "Meeting processing failed" : job.stage.label)
        }
    }
}

/// Two menu bar items:
/// - Automation (permanent): click shows or hides the main window; right-click opens a small menu.
/// - Meeting (only while a meeting, recording or processing job exists): click always opens a menu and never
///   starts or stops anything by itself.
@MainActor
final class StatusBarController: NSObject, NSMenuDelegate {
    private let setup: Setup
    private let meetings: MeetingStore
    private let main: NSStatusItem
    private let meeting: NSStatusItem
    private let meetingMenu = NSMenu()
    private var presentation: MeetingStatusPresentation?
    private var observation: AnyCancellable?
    private var tick: Timer?
    private var menuOpen = false

    init(setup: Setup, meetings: MeetingStore) {
        self.setup = setup
        self.meetings = meetings
        // Items created later sit further left, so the meeting pill appears just left of Automation.
        main = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        meeting = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()

        main.autosaveName = "com.andreyvit.Automation.Main"
        if let button = main.button {
            let config = NSImage.SymbolConfiguration(pointSize: 14, weight: .semibold)
            let image = NSImage(systemSymbolName: "bolt.fill", accessibilityDescription: "Automation")?
                .withSymbolConfiguration(config)
            image?.isTemplate = true
            button.image = image
            button.toolTip = "Automation — click to show or hide (⌃⌥⌘/) · Clipboard ⌃V"
            button.target = self
            button.action = #selector(mainClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }

        meeting.autosaveName = "com.andreyvit.Automation.Meeting"
        meeting.isVisible = false
        meetingMenu.autoenablesItems = false
        meetingMenu.delegate = self
        meeting.menu = meetingMenu
        meeting.button?.imagePosition = .imageLeading

        // objectWillChange fires before the store changes; hop once so we read the new values.
        observation = meetings.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.update() }
        update()
    }

    // MARK: Automation item

    @objc private func mainClicked(_ sender: NSStatusBarButton) {
        let event = NSApp.currentEvent
        if event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true {
            let menu = NSMenu()
            menu.autoenablesItems = false
            menu.addItem(item(setup.boardVisible ? "Hide Automation" : "Show Automation", #selector(toggleBoard),
                              hint: ("/", [.control, .option, .command])))
            menu.addItem(item("Clipboard History", #selector(openClipboard), hint: ("v", .control)))
            menu.addItem(item(MeetingMenuAction.openRecordings.title, #selector(openRecordings)))
            menu.addItem(.separator())
            let keepAwake = item("Keep Awake", #selector(toggleKeepAwake))
            keepAwake.state = setup.keepAwake ? .on : .off
            menu.addItem(keepAwake)
            menu.addItem(item("Quit Automation", #selector(quit)))
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 4), in: sender)
        } else {
            setup.toggleBoard()
        }
    }

    /// `hint` only shows the global shortcut; `Keyboard` does the real work.
    private func item(_ title: String, _ action: Selector,
                      hint: (key: String, modifiers: NSEvent.ModifierFlags)? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: hint?.key ?? "")
        if let hint { item.keyEquivalentModifierMask = hint.modifiers }
        item.target = self
        return item
    }

    @objc private func toggleBoard() { setup.toggleBoard() }
    @objc private func openClipboard() { setup.openClipboard() }
    @objc private func openRecordings() { setup.openRecordings() }
    @objc private func toggleKeepAwake() { setup.onToggleKeepAwake(!setup.keepAwake) }
    @objc private func quit() { NSApp.terminate(nil) }

    // MARK: Meeting item

    private func update() {
        let state = meetings.pillState
        let next = MeetingStatusPresentation.make(state: state, t3Status: meetings.t3Status,
                                                  speakers: meetings.recordingSpeakers,
                                                  processingJobs: meetings.activeProcessing.count, now: Date())
        schedule(for: state)
        guard next != presentation else { return }
        presentation = next
        render(next)
        if menuOpen { rebuildMenu() }
    }

    /// Wake only when the label can change: at the silence grace point and at each whole minute.
    /// Runs only while recording; any other state cancels it.
    private func schedule(for state: MeetingStatusPillState) {
        let startedAt: Date
        switch state {
        case .recording(let start, _, _), .proposeStop(let start, _): startedAt = start
        default:
            tick?.invalidate()
            tick = nil
            return
        }
        let now = Date()
        let elapsed = max(0, now.timeIntervalSince(startedAt))
        var fire = startedAt.addingTimeInterval((floor(elapsed / 60) + 1) * 60)
        let grace = startedAt.addingTimeInterval(MeetingStatusPresentation.silenceGrace)
        if grace > now { fire = min(fire, grace) }
        if let tick, tick.isValid, abs(tick.fireDate.timeIntervalSince(fire)) < 0.5 { return }
        tick?.invalidate()
        let timer = Timer(fire: fire.addingTimeInterval(0.05), interval: 0, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.update() }
        }
        timer.tolerance = 0.5
        RunLoop.main.add(timer, forMode: .common)
        tick = timer
    }

    private func render(_ presentation: MeetingStatusPresentation) {
        meeting.isVisible = presentation.badge != .hidden
        guard let button = meeting.button else { return }
        button.toolTip = presentation.tooltip
        button.setAccessibilityLabel("Meeting: " + presentation.tooltip)
        button.contentTintColor = nil
        button.title = ""
        switch presentation.badge {
        case .hidden:
            button.image = nil
        case .notRecording, .proposeStop:
            button.image = Self.pill(presentation.badge.text ?? "", fill: .systemOrange)
        case .recording:
            button.image = Self.dot(.systemRed)
            button.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .medium)
            button.title = " " + (presentation.badge.text ?? "")
        case .processing:
            let image = NSImage(systemSymbolName: "waveform", accessibilityDescription: "Processing meeting")?
                .withSymbolConfiguration(.init(pointSize: 14, weight: .medium))
            image?.isTemplate = true
            button.image = image
            button.contentTintColor = .secondaryLabelColor
        case .failed:
            let image = NSImage(systemSymbolName: "exclamationmark.triangle.fill",
                                accessibilityDescription: "Meeting processing failed")?
                .withSymbolConfiguration(.init(pointSize: 13, weight: .semibold)
                    .applying(.init(paletteColors: [.black, .systemOrange])))
            image?.isTemplate = false
            button.image = image
        }
    }

    /// Self-contained colored pill: dark text on orange reads well on light and dark menu bars.
    static func pill(_ text: String, fill: NSColor) -> NSImage {
        let font = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        let label = NSAttributedString(string: text, attributes: [
            .font: font, .foregroundColor: NSColor(white: 0.08, alpha: 1),
        ])
        let textSize = label.size()
        let size = NSSize(width: ceil(textSize.width) + 14, height: 17)
        let image = NSImage(size: size, flipped: false) { rect in
            fill.setFill()
            NSBezierPath(roundedRect: rect, xRadius: rect.height / 2, yRadius: rect.height / 2).fill()
            label.draw(at: NSPoint(x: (rect.width - textSize.width) / 2,
                                   y: (rect.height - textSize.height) / 2 + 0.5))
            return true
        }
        image.isTemplate = false
        image.accessibilityDescription = text
        return image
    }

    static func dot(_ color: NSColor) -> NSImage {
        let image = NSImage(size: NSSize(width: 10, height: 16), flipped: false) { rect in
            color.setFill()
            NSBezierPath(ovalIn: NSRect(x: 1, y: (rect.height - 8) / 2, width: 8, height: 8)).fill()
            return true
        }
        image.isTemplate = false
        image.accessibilityDescription = "Recording"
        return image
    }

    // MARK: Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        update()
        rebuildMenu()
    }

    func menuWillOpen(_ menu: NSMenu) { menuOpen = true }
    func menuDidClose(_ menu: NSMenu) { menuOpen = false }

    private func rebuildMenu() {
        meetingMenu.removeAllItems()
        for entry in presentation?.entries ?? [] {
            switch entry {
            case .separator:
                meetingMenu.addItem(.separator())
            case .info(let text), .warning(let text):
                let item = NSMenuItem(title: text, action: nil, keyEquivalent: "")
                item.isEnabled = false
                meetingMenu.addItem(item)
            case .action(let action):
                let item = NSMenuItem(title: action.title, action: #selector(performMenuAction(_:)),
                                      keyEquivalent: action.keyEquivalent)
                if !action.keyEquivalent.isEmpty { item.keyEquivalentModifierMask = [.control, .option, .command] }
                item.target = self
                item.representedObject = MenuActionBox(action)
                meetingMenu.addItem(item)
            }
        }
    }

    @objc private func performMenuAction(_ sender: NSMenuItem) {
        guard let action = (sender.representedObject as? MenuActionBox)?.action else { return }
        switch action {
        case .startRecording: meetings.onStartRecording()
        case .stopRecording: meetings.onStopRecording()
        case .keepRecording: meetings.onKeepRecording()
        case .ignoreMeeting: meetings.onIgnoreMeeting()
        case .openRecordings: setup.openRecordings()
        case .retry(let folder): meetings.onRetryProcessing(folder)
        case .dismissFailure: meetings.lastProcessingFailure = nil
        case .connectT3: meetings.onConnectT3()
        }
    }
}

private final class MenuActionBox: NSObject {
    let action: MeetingMenuAction
    init(_ action: MeetingMenuAction) { self.action = action }
}
