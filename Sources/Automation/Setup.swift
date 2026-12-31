import AVFoundation
import AppKit
import Contacts
import EventKit
import OSLog
import ServiceManagement
import SwiftUI

/// The unified window's state: which tab shows, what the search says, and the window itself.
///
/// The window is a non-activating panel. Opening it never activates Automation, so the app underneath
/// stays frontmost and a Clipboard paste lands straight back in it.
@MainActor
final class Setup: ObservableObject {
    static let microphoneChanged = Notification.Name("Automation.microphoneChanged")
    @Published var trusted = AXIsProcessTrusted()
    @Published var listening = false
    @Published var login = SMAppService.mainApp.status
    @Published var microphone = AVCaptureDevice.authorizationStatus(for: .audio)
    @Published var calendarsAccess = EKEventStore.authorizationStatus(for: .event)
    @Published var remindersAccess = EKEventStore.authorizationStatus(for: .reminder)
    @Published var contactsAccess = CNContactStore.authorizationStatus(for: .contacts)
    @Published var mcpStatus = "Starting…"
    @Published var error: String?
    @Published var keepAwake = false
    var onToggleKeepAwake: @MainActor (Bool) -> Void = { _ in }
    @Published private(set) var boardVisible = false
    @Published var topic = AtlasTopic.controls {
        didSet { topicChanged(from: oldValue) }
    }
    @Published var search = "" {
        didSet { if topic == .clipboard { clipboard?.setQuery(search) } }
    }
    /// Bumped to move keyboard focus into the search field.
    @Published private(set) var searchFocusRequest = 0
    @Published private(set) var clipboardMonitor: ClipboardMonitor?
    @Published private(set) var clipboard: ClipboardViewModel?
    private(set) var pasteStack: PasteStackController?
    let meetings: MeetingStore

    private var panel: AtlasPanel?
    private var panelMode = AtlasPanelMode.workspace
    private var observers: [NSObjectProtocol] = []
    private var pendingPasteTarget: VoiceTarget?
    /// Set when ⌃V opened the Clipboard: clicking anywhere else closes it, like a menu.
    private var dismissOnResign = false
    private var lastWorkspaceTopic = AtlasTopic.controls
    private var previousApp: NSRunningApplication?
    /// True while an open call switches tabs; it activates the Clipboard itself.
    private var presenting = false
    private let log = Logger(subsystem: "com.andreyvit.Automation", category: "Window")

    init(meetings: MeetingStore? = nil) {
        self.meetings = meetings ?? MeetingStore()
        warmUp()
    }

    /// Resolve app URLs and icons in the background so the first open never waits on LaunchServices.
    /// Safe to call again: passes coalesce.
    func warmUp() {
        AppLookupCache.shared.refresh()
    }

    func attachClipboard(store: ClipboardStore, monitor: ClipboardMonitor, pasteStack: PasteStackController) {
        let model = ClipboardViewModel(store: store, monitor: monitor)
        model.onPaste = { [weak self] text, hash in self?.dismissAndPaste(text, bumpHash: hash) }
        model.onStack = { [weak self] request in
            switch request {
            case .oldestSeq(let seq): self?.dismissAndStartStack(oldestSeq: seq)
            case .clips(let clips): self?.dismissAndStartStack(clips: clips)
            }
        }
        model.onCopy = { [weak self] text, hash in self?.copy(text, bumpHash: hash) }
        model.onClose = { [weak self] in self?.dismiss() }
        model.searchHasSelection = { [weak self] in
            guard let editor = self?.panel?.firstResponder as? NSTextView else { return false }
            return editor.selectedRange().length > 0
        }
        clipboardMonitor = monitor
        self.pasteStack = pasteStack
        clipboard = model
    }

    // MARK: Focus

    var isPanelKey: Bool { panel?.isKeyWindow == true }
    var clipboardModeActive: Bool { isPanelKey && topic == .clipboard }

    private func updateVisibility() {
        let visible = panel?.isVisible == true && panel?.occlusionState.contains(.visible) == true
        if boardVisible != visible { boardVisible = visible }
    }

    // MARK: Open and close

    /// ⌃V: Clipboard on its own, compact and centered. Closes it when it already has focus.
    func openClipboard() {
        if isPanelKey && topic == .clipboard {
            dismiss()
            return
        }
        presenting = true
        search = ""
        topic = .clipboard
        presenting = false
        present(quickPaste: true)
    }

    /// ⌃⌥⌘/ and the menu bar bolt: the last workspace tab. Closes the window when it has focus.
    func toggleBoard() {
        if isPanelKey {
            dismiss()
            return
        }
        if topic == .clipboard {
            presenting = true
            search = ""
            topic = lastWorkspaceTopic
            presenting = false
        }
        present(quickPaste: false)
    }

    /// Open straight on Recordings, e.g. from the meeting status menu.
    func openRecordings() {
        presenting = true
        topic = .recordings
        presenting = false
        present(quickPaste: false)
    }

    /// Launch onboarding and app reopen.
    func show() {
        present(quickPaste: false)
    }

    func focusSearch() {
        searchFocusRequest += 1
    }

    private func present(quickPaste: Bool) {
        let start = DispatchTime.now()
        let created = panel == nil
        capturePasteTarget()
        let panel = self.panel ?? makePanel()
        dismissOnResign = quickPaste && topic == .clipboard
        let mode = AtlasPanelMode(topic)
        if !panel.isVisible || quickPaste || mode != panelMode {
            place(panel, mode: mode, screen: Self.activeScreen(), animate: false)
        }
        if topic == .clipboard {
            clipboardMonitor?.checkNow()
            clipboard?.activate(query: search)
        }
        // Never activate: the app underneath keeps focus for paste. The panel still takes the keyboard.
        panel.makeKeyAndOrderFront(nil)
        focusSearch()
        updateVisibility()
        // Pick up apps installed or removed while hidden. Posts a change only if something moved.
        AppLookupCache.shared.refresh()
        DispatchQueue.main.async { [log] in
            let ms = (DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000
            log.notice("Board shown in \(ms) ms (\(created ? "first open" : "reopen", privacy: .public))")
        }
    }

    func dismiss() {
        dismissOnResign = false
        clipboard?.deactivate()
        guard let panel, panel.isVisible else { return }
        panel.orderOut(nil)
        updateVisibility()
        // Something (a sheet, a system prompt) may have activated us; hand focus back.
        if NSApp.isActive, let previousApp, !previousApp.isTerminated {
            previousApp.activate()
        }
    }

    /// Remember where a Clipboard paste should land, before the panel takes the keyboard.
    private func capturePasteTarget() {
        if let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != getpid() {
            previousApp = front
        }
        // While the panel has the keyboard, the earlier target is still the right one.
        guard !isPanelKey else { return }
        pendingPasteTarget = VoiceTarget(manualPaste: true)
    }

    // MARK: Paste

    /// Hide, then paste into the app underneath. On success the clip moves to the top of history.
    func dismissAndPaste(_ text: String, bumpHash: Data?) {
        let target = pendingPasteTarget
        dismiss()
        // Give the window server one turn to return the keyboard to the target before checking it.
        DispatchQueue.main.async { [weak self] in
            let clipboard = PasteboardCoordinator.shared
            let bump = { if let bumpHash { self?.clipboardMonitor?.bumpToMostRecent(contentHash: bumpHash) } }
            let fallback = {
                // The target is gone: leave the text on ⌘V instead.
                if clipboard.copyPlainText(text, recordInHistory: false) { bump() }
            }
            guard let target, target.isStillCurrent() else { return fallback() }
            clipboard.pasteVerbatim(text, into: target) { pasted in
                if pasted { bump() } else { fallback() }
            }
        }
    }

    func dismissAndStartStack(oldestSeq: Int64) {
        let target = pendingPasteTarget
        dismiss()
        DispatchQueue.main.async { [weak self] in
            self?.pasteStack?.startStack(fromOldestSeq: oldestSeq, target: target)
        }
    }

    func dismissAndStartStack(clips: [ClipboardClip]) {
        let target = pendingPasteTarget
        dismiss()
        DispatchQueue.main.async { [weak self] in
            self?.pasteStack?.startStack(clips: clips, target: target)
        }
    }

    /// Copy without closing: the clip goes on ⌘V and to the top of history.
    func copy(_ text: String, bumpHash: Data) {
        if PasteboardCoordinator.shared.copyPlainText(text, recordInHistory: false) {
            clipboardMonitor?.bumpToMostRecent(contentHash: bumpHash)
        }
    }

    /// The banner button. Reading may raise a system prompt, which must not close a ⌃V window.
    func enableClipboardHistory() {
        dismissOnResign = false
        clipboardMonitor?.checkNow(forceRead: true)
    }

    // MARK: Tabs

    private func topicChanged(from old: AtlasTopic) {
        guard topic != old else { return }
        if topic != .clipboard {
            lastWorkspaceTopic = topic
            dismissOnResign = false
        }
        if (old == .clipboard) != (topic == .clipboard) {
            // Clips and shortcuts are different worlds; a query for one is noise in the other.
            if !search.isEmpty { search = "" }
        }
        guard !presenting, let panel, panel.isVisible else { return }
        if topic == .clipboard {
            clipboard?.activate(query: search)
        } else if old == .clipboard {
            clipboard?.deactivate()
        }
        let mode = AtlasPanelMode(topic)
        if mode != panelMode {
            // Resize after this SwiftUI update finishes.
            DispatchQueue.main.async { [weak self] in
                guard let self, let panel = self.panel, panel.isVisible, AtlasPanelMode(self.topic) == mode else { return }
                self.place(panel, mode: mode, screen: panel.screen ?? Self.activeScreen(), animate: true)
            }
        }
        focusSearch()
    }

    // MARK: Keys

    /// Window-level keys, seen before the search field. Returns true when handled.
    fileprivate func handleKey(_ event: NSEvent) -> Bool {
        guard isPanelKey else { return false }
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if mods == .command, let next = AtlasTopic(commandKeyCode: event.keyCode) {
            topic = next
            return true
        }
        if mods == .command {
            switch event.keyCode {
            case 13: dismiss(); return true // ⌘W
            case 12: NSApp.terminate(nil); return true // ⌘Q
            case 3: focusSearch(); return true // ⌘F
            default: break
            }
        }
        if topic == .clipboard, let clipboard,
           let command = ClipboardKeyCommand.from(keyCode: event.keyCode, flags: event.modifierFlags) {
            return clipboard.handle(command, isRepeat: event.isARepeat)
        }
        if event.keyCode == 53 && mods.isEmpty {
            // Esc clears the search first, then closes.
            if topic == .clipboard || search.isEmpty { dismiss() } else { search = "" }
            return true
        }
        return false
    }

    // MARK: Window

    private func makePanel() -> AtlasPanel {
        let host = NSHostingController(rootView: SetupView(state: self))
        host.sizingOptions = []
        host.safeAreaRegions = []
        let panel = AtlasPanel(contentRect: NSRect(origin: .zero, size: panelMode.defaultSize),
                               styleMask: [.titled, .fullSizeContentView, .resizable, .nonactivatingPanel],
                               backing: .buffered, defer: false)
        panel.contentViewController = host
        panel.title = "Automation"
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.titlebarSeparatorStyle = .none
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            panel.standardWindowButton(button)?.isHidden = true
        }
        panel.isMovableByWindowBackground = true
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = false
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.backgroundColor = NSColor(Atlas.canvas)
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .utilityWindow
        panel.keyHandler = { [weak self] event in self?.handleKey(event) ?? false }
        self.panel = panel

        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: panel,
                                            queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateVisibility() }
        })
        observers.append(center.addObserver(forName: NSWindow.didResignKeyNotification, object: panel,
                                            queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.dismissOnResign, self.topic == .clipboard else { return }
                // A context menu or the ⋯ menu takes the keyboard for a moment; only a real switch away counts.
                DispatchQueue.main.async {
                    guard self.dismissOnResign, self.panel?.isKeyWindow == false, self.panel?.attachedSheet == nil else { return }
                    self.dismiss()
                }
            }
        })
        observers.append(center.addObserver(forName: NSWindow.didEndLiveResizeNotification, object: panel,
                                            queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let panel = self.panel else { return }
                UserDefaults.standard.set(NSStringFromSize(panel.frame.size), forKey: self.panelMode.defaultsKey)
            }
        })
        return panel
    }

    private func place(_ panel: AtlasPanel, mode: AtlasPanelMode, screen: NSScreen?, animate: Bool) {
        panelMode = mode
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let size = mode.size(saved: UserDefaults.standard.string(forKey: mode.defaultsKey).map(NSSizeFromString),
                             visible: visible.size)
        panel.contentMinSize = NSSize(width: min(mode.minSize.width, visible.width),
                                      height: min(mode.minSize.height, visible.height))
        // Keep the window's own center when switching tabs, unless it is on another screen.
        let current = panel.frame
        let anchor = panel.isVisible && animate && visible.contains(NSPoint(x: current.midX, y: current.midY))
            ? NSPoint(x: current.midX, y: current.midY)
            : NSPoint(x: visible.midX, y: visible.midY)
        var frame = NSRect(x: (anchor.x - size.width / 2).rounded(), y: (anchor.y - size.height / 2).rounded(),
                           width: size.width, height: size.height)
        frame.origin.x = min(max(frame.minX, visible.minX), visible.maxX - frame.width)
        frame.origin.y = min(max(frame.minY, visible.minY), visible.maxY - frame.height)
        if animate {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.18
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                panel.animator().setFrame(frame, display: true)
            }
        } else {
            panel.setFrame(frame, display: true)
        }
    }

    /// The screen under the mouse, where the user is looking.
    private static func activeScreen() -> NSScreen? {
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main ?? NSScreen.screens.first
    }

    func setLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
            error = nil
        } catch { self.error = error.localizedDescription }
        login = SMAppService.mainApp.status
    }

    func requestMicrophone() {
        if microphone == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { _ in
                DispatchQueue.main.async { [weak self] in
                    self?.microphone = AVCaptureDevice.authorizationStatus(for: .audio)
                }
            }
        } else {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!)
        }
    }

    func requestAccessibility() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
        _ = AXIsProcessTrustedWithOptions(options as CFDictionary)
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    func refreshMCPPermissions() {
        let cal = EKEventStore.authorizationStatus(for: .event)
        if calendarsAccess != cal { calendarsAccess = cal }
        let rem = EKEventStore.authorizationStatus(for: .reminder)
        if remindersAccess != rem { remindersAccess = rem }
        let con = CNContactStore.authorizationStatus(for: .contacts)
        if contactsAccess != con { contactsAccess = con }
    }

    func requestCalendars() {
        if calendarsAccess == .notDetermined {
            Task {
                _ = try? await EKEventStore().requestFullAccessToEvents()
                refreshMCPPermissions()
            }
        } else {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars")!)
        }
    }

    func requestReminders() {
        if remindersAccess == .notDetermined {
            Task {
                _ = try? await EKEventStore().requestFullAccessToReminders()
                refreshMCPPermissions()
            }
        } else {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Reminders")!)
        }
    }

    func requestContacts() {
        if contactsAccess == .notDetermined {
            Task {
                _ = try? await CNContactStore().requestAccess(for: .contacts)
                refreshMCPPermissions()
            }
        } else {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Contacts")!)
        }
    }
}

/// Clipboard is a compact overlay; the other tabs are a roomy workspace. Each remembers its own size.
enum AtlasPanelMode: Equatable {
    case clipboard, workspace

    init(_ topic: AtlasTopic) {
        self = topic == .clipboard ? .clipboard : .workspace
    }

    var defaultsKey: String { self == .clipboard ? "AtlasClipboardSize" : "AtlasWorkspaceSize" }
    var defaultSize: NSSize { self == .clipboard ? NSSize(width: 680, height: 640) : NSSize(width: 1140, height: 760) }
    var minSize: NSSize { self == .clipboard ? NSSize(width: 560, height: 440) : NSSize(width: 870, height: 500) }

    /// The remembered size, kept between the minimum and the screen. Clipboard never opens near full screen.
    func size(saved: NSSize?, visible: NSSize) -> NSSize {
        var size = saved.flatMap { $0.width > 0 && $0.height > 0 ? $0 : nil } ?? defaultSize
        if self == .clipboard {
            size.width = min(size.width, min(920, visible.width * 0.8))
            size.height = min(size.height, min(760, visible.height * 0.82))
        }
        size.width = min(max(size.width, minSize.width), visible.width)
        size.height = min(max(size.height, minSize.height), visible.height)
        return NSSize(width: size.width.rounded(), height: size.height.rounded())
    }
}

/// Borderless-looking panel: native rounded corners, shadow, drag and resize, without a title bar.
/// An accessory app has no main menu, so the panel dispatches standard editing shortcuts itself.
final class AtlasPanel: NSPanel {
    var keyHandler: ((NSEvent) -> Bool)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func sendEvent(_ event: NSEvent) {
        // Arrows, Return and Tab must reach the Clipboard before the search field swallows them.
        if event.type == .keyDown, keyHandler?(event) == true { return }
        super.sendEvent(event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown else { return super.performKeyEquivalent(with: event) }
        if keyHandler?(event) == true { return true }
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if let editor = firstResponder as? NSTextView {
            // Key codes, not characters, so shortcuts also work on the Russian layout.
            switch (mods, event.keyCode) {
            case (.command, 0): editor.selectAll(nil)
            case (.command, 8): editor.copy(nil)
            case (.command, 9): editor.paste(nil)
            case (.command, 7): editor.cut(nil)
            case (.command, 6): editor.undoManager?.undo()
            case ([.command, .shift], 6): editor.undoManager?.redo()
            case (.command, 51): editor.deleteToBeginningOfLine(nil)
            default: return super.performKeyEquivalent(with: event)
            }
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func cancelOperation(_ sender: Any?) {
        // NSPanel would close itself on Esc; Setup decides instead.
    }
}

private struct SetupView: View {
    @ObservedObject var state: Setup

    var body: some View {
        VStack(spacing: 0) {
            ShortcutView(state: state)
                .onReceive(NotificationCenter.default.publisher(for: Setup.microphoneChanged)) { _ in
                    state.microphone = AVCaptureDevice.authorizationStatus(for: .audio)
                }
            Rectangle().fill(.white.opacity(0.07)).frame(height: 1)
            AtlasBottomBar(state: state)
        }
        .foregroundStyle(Atlas.ink)
        .background(Atlas.canvas)
        .tint(Atlas.blue)
        .preferredColorScheme(.dark)
    }
}

// MARK: - Bottom bar

private struct AtlasBottomBar: View {
    @ObservedObject var state: Setup

    var body: some View {
        HStack(spacing: 10) {
            if state.topic == .clipboard, let model = state.clipboard {
                ClipboardHints(model: model)
            } else if let monitor = state.clipboardMonitor {
                ClipboardMonitorReader(monitor: monitor) { AtlasWarnings(state: state, clipboardStatus: $0.accessStatus) }
            } else {
                AtlasWarnings(state: state, clipboardStatus: nil)
            }
            Spacer(minLength: 8)
            if let error = state.error {
                Button {
                    state.error = nil
                } label: {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: 320)
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color(red: 1, green: 0.45, blue: 0.43))
                .help(error + "\nClick to dismiss")
            }
            keepAwakeToggle
            Text("⌃⌥⌘/")
                .foregroundStyle(Atlas.secondary.opacity(0.7))
                .help("Show or hide Automation from any app")
            AtlasMoreMenu(state: state)
        }
        .font(.system(size: 11.5, weight: .medium))
        .foregroundStyle(Atlas.secondary)
        .padding(.horizontal, 14)
        .frame(height: 32)
    }

    private var keepAwakeToggle: some View {
        Button {
            state.onToggleKeepAwake(!state.keepAwake)
        } label: {
            HStack(spacing: 6) {
                Text("Keep Awake")
                    .foregroundStyle(state.keepAwake ? Atlas.ink : Atlas.secondary)
                Capsule()
                    .fill(state.keepAwake ? Atlas.blue : Color(white: 0.42))
                    .frame(width: 22, height: 13)
                    .overlay(alignment: state.keepAwake ? .trailing : .leading) {
                        Circle().fill(.white).frame(width: 10, height: 10).padding(1.5)
                    }
            }
            .fixedSize()
            .frame(height: 24)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .accessibilityRepresentation {
            Toggle("Keep Awake", isOn: Binding(get: { state.keepAwake }, set: { state.onToggleKeepAwake($0) }))
                .toggleStyle(.switch)
        }
        .help("Keeps the screen on so this Mac doesn't sleep or lock by itself. Works on battery too.")
    }
}

/// Lets a view observe the optional clipboard monitor.
private struct ClipboardMonitorReader<Content: View>: View {
    @ObservedObject var monitor: ClipboardMonitor
    @ViewBuilder let content: (ClipboardMonitor) -> Content

    var body: some View { content(monitor) }
}

/// Amber pills, only when something needs attention.
private struct AtlasWarnings: View {
    @ObservedObject var state: Setup
    let clipboardStatus: ClipboardMonitor.AccessStatus?

    var body: some View {
        HStack(spacing: 6) {
            if !state.trusted {
                pill("Allow Accessibility", "lock.fill", action: state.requestAccessibility)
                    .help("Shortcuts, media keys and paste need Accessibility access")
            } else if !state.listening {
                pill("Waiting for keyboard access…", "keyboard", action: state.requestAccessibility)
            }
            if state.microphone != .authorized {
                pill("Allow Microphone", "mic.slash", action: state.requestMicrophone)
            }
            if let clipboardStatus, clipboardStatus != .ready {
                pill(clipboardStatus == .needsConsent ? "Clipboard history off" : "Clipboard access blocked",
                     "doc.on.clipboard") {
                    state.topic = .clipboard
                }
            }
        }
    }

    private func pill(_ title: String, _ icon: String, action: @escaping @MainActor () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .font(.system(size: 11, weight: .semibold))
                .padding(.horizontal, 8)
                .frame(height: 20)
                .background(Color.orange.opacity(0.14), in: Capsule())
        }
        .buttonStyle(.plain)
        .foregroundStyle(Color.orange)
    }
}

private struct AtlasMoreMenu: View {
    @ObservedObject var state: Setup

    var body: some View {
        Menu {
            Section("Permissions") {
                if state.trusted {
                    Text(state.listening ? "Accessibility: allowed · keyboard ready" : "Accessibility: allowed · waiting for keyboard")
                } else {
                    Button("Accessibility: not allowed — Open Settings…", action: state.requestAccessibility)
                }
                if state.microphone == .authorized {
                    Text("Microphone: allowed")
                } else {
                    Button("Microphone: not allowed — Open Settings…", action: state.requestMicrophone)
                }
            }
            Section("Clipboard") {
                if let monitor = state.clipboardMonitor, let model = state.clipboard {
                    ClipboardMenuItems(state: state, monitor: monitor, model: model)
                } else {
                    Text("Clipboard history unavailable")
                }
            }
            Section("MCP Server") {
                Text(state.mcpStatus)
                if state.calendarsAccess == .fullAccess {
                    Text("Calendars: full access")
                } else {
                    Button("Calendars: \(MCPEventKitProvider.statusDescription(state.calendarsAccess)) — Allow…",
                           action: state.requestCalendars)
                }
                if state.remindersAccess == .fullAccess {
                    Text("Reminders: full access")
                } else {
                    Button("Reminders: \(MCPEventKitProvider.statusDescription(state.remindersAccess)) — Allow…",
                           action: state.requestReminders)
                }
                if state.contactsAccess == .authorized {
                    Text("Contacts: allowed")
                } else {
                    Button("Contacts: \(MCPContactsProvider.statusDescription(state.contactsAccess)) — Allow…",
                           action: state.requestContacts)
                }
            }
            Divider()
            Toggle("Open at Login", isOn: Binding(get: {
                state.login == .enabled || state.login == .requiresApproval
            }, set: { state.setLogin($0) }))
            if state.login == .requiresApproval {
                Button("Approve in Login Items…") { SMAppService.openSystemSettingsLoginItems() }
            }
            Divider()
            Button("Quit Automation") { NSApp.terminate(nil) }
                .keyboardShortcut("q")
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 13, weight: .semibold))
                .frame(width: 22, height: 20)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Permissions, Open at Login, Quit")
    }
}

private struct ClipboardMenuItems: View {
    let state: Setup
    @ObservedObject var monitor: ClipboardMonitor
    @ObservedObject var model: ClipboardViewModel

    var body: some View {
        switch monitor.accessStatus {
        case .ready:
            Text(model.clipCount.map { "\($0.formatted()) \($0 == 1 ? "clip" : "clips") stored" } ?? "Capturing copies")
        case .needsConsent:
            Button("Enable Clipboard History") {
                state.topic = .clipboard
                state.enableClipboardHistory()
            }
        case .askEveryTime:
            Text("Paused: macOS asks before every read")
        case .denied:
            Text("Paused: clipboard access denied")
        }
    }
}
