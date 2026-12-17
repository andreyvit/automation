import AVFoundation
import AppKit
import OSLog
import ServiceManagement
import SwiftUI

final class Setup: ObservableObject {
    static let microphoneChanged = Notification.Name("Automation.microphoneChanged")
    @Published var trusted = AXIsProcessTrusted()
    @Published var listening = false
    @Published var login = SMAppService.mainApp.status
    @Published var microphone = AVCaptureDevice.authorizationStatus(for: .audio)
    @Published var error: String?
    @Published private(set) var boardVisible = false
    @Published var topic = AtlasTopic.all
    let meetings: MeetingStore
    private var visibilityObserver: NSObjectProtocol?
    private var window: NSWindow?
    private let log = Logger(subsystem: "com.andreyvit.Automation", category: "Window")

    /// Setup is created on the main thread at launch.
    init(meetings: MeetingStore? = nil) {
        self.meetings = meetings ?? MainActor.assumeIsolated { MeetingStore() }
        warmUp()
    }

    /// Resolve app URLs and icons in the background so the first open never waits on LaunchServices.
    /// Safe to call again: passes coalesce.
    func warmUp() {
        AppLookupCache.shared.refresh()
    }

    private func updateVisibility() {
        boardVisible = window?.isVisible == true && window?.occlusionState.contains(.visible) == true
    }

    private var previousApp: NSRunningApplication?

    func toggleBoard() {
        if let window, window.isKeyWindow {
            window.orderOut(nil)
            updateVisibility()
            if let previousApp, !previousApp.isTerminated { previousApp.activate() }
            self.previousApp = nil
        } else {
            show()
        }
    }

    /// Open the main window straight on the Recordings tab, e.g. from the meeting status menu.
    func openRecordings() {
        topic = .recordings
        show()
    }

    func show() {
        let start = DispatchTime.now()
        let created = window == nil
        if let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != getpid() {
            previousApp = front
        }
        if window == nil {
            let host = NSHostingController(rootView: SetupView(state: self))
            host.sizingOptions = []
            host.safeAreaRegions = []
            let panel = AtlasWindow(contentViewController: host)
            panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
            panel.title = "Automation"
            panel.styleMask = [.titled, .closable, .resizable, .fullSizeContentView]
            panel.appearance = NSAppearance(named: .darkAqua)
            panel.titleVisibility = .hidden
            panel.titlebarAppearsTransparent = true
            panel.titlebarSeparatorStyle = .none
            panel.isMovableByWindowBackground = true
            panel.backgroundColor = NSColor(Atlas.canvas)
            panel.contentMinSize = NSSize(width: 870, height: 480)
            let screen = panel.screen?.visibleFrame.size ?? NSSize(width: 1220, height: 810)
            panel.setContentSize(NSSize(width: min(1220, screen.width), height: min(810, screen.height)))
            panel.isReleasedWhenClosed = false
            panel.center()
            window = panel
            visibilityObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification, object: panel, queue: .main
            ) { [weak self] _ in self?.updateVisibility() }
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        updateVisibility()
        // Pick up apps installed or removed while hidden. Posts a change only if something moved.
        AppLookupCache.shared.refresh()
        // The first SwiftUI layout lands at the end of this run loop turn.
        DispatchQueue.main.async { [log] in
            let ms = (DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000
            log.notice("Board shown in \(ms) ms (\(created ? "first open" : "reopen", privacy: .public))")
        }
    }

    func setLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
            error = nil
        } catch { self.error = error.localizedDescription }
        login = SMAppService.mainApp.status
    }
}

// An accessory app has no main menu to dispatch standard editing shortcuts.
private final class AtlasWindow: NSWindow {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command {
            if event.charactersIgnoringModifiers == "w" {
                performClose(nil)
                return true
            }
            if let editor = firstResponder as? NSTextView {
                switch event.charactersIgnoringModifiers {
                case "a": editor.selectAll(nil)
                case "c": editor.copy(nil)
                case "v": editor.paste(nil)
                case "x": editor.cut(nil)
                case "z": editor.undoManager?.undo()
                default: return super.performKeyEquivalent(with: event)
                }
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }
}

private struct SetupView: View {
    @ObservedObject var state: Setup
    @AppStorage("RawProvider") private var rawProvider = "Function"
    @AppStorage("TranscriptMode") private var transcriptMode = TranscriptMode.selected()
    @AppStorage("PolishProvider") private var polishProvider = PolishProvider.function
    @AppStorage("ComparePolish") private var comparePolish = false
    @AppStorage("CompareMessengerRaw") private var compareMessengerRaw = false
    @AppStorage("CompareRaw") private var compareRaw = false

    var body: some View {
        VStack(spacing: 0) {
            ShortcutView(boardVisible: state.boardVisible, meetings: state.meetings, topic: $state.topic)
                .onReceive(NotificationCenter.default.publisher(for: Setup.microphoneChanged)) { _ in
                    state.microphone = AVCaptureDevice.authorizationStatus(for: .audio)
                }
            if !state.trusted {
                HStack(spacing: 10) {
                    Image(systemName: "lock.fill").foregroundStyle(.orange)
                    Text("Allow Automation in Accessibility to enable shortcuts and media keys.")
                    Spacer()
                    Button("Open Accessibility Settings…") {
                        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
                        _ = AXIsProcessTrustedWithOptions(options as CFDictionary)
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
                    }
                    .buttonStyle(.borderedProminent)
                }
                .padding(12)
                .background(.orange.opacity(0.10))
            }
            if let error = state.error {
                Text(error).foregroundStyle(.red).padding(8).textSelection(.enabled)
            }
            Divider()
            footer
        }
        .foregroundStyle(Atlas.ink)
        .background(Atlas.canvas)
        .tint(Atlas.blue)
        .preferredColorScheme(.dark)
    }

    private var selectedModel: String {
        (VoiceProvider(rawValue: rawProvider) ?? .elevenLabs).modelName
    }

    private var footer: some View {
        HStack(spacing: 12) {
            Menu {
                Picker("Insert raw text from", selection: $rawProvider) {
                    ForEach(VoiceProvider.allCases, id: \.rawValue) { provider in
                        Text(provider.modelName).tag(provider.rawValue)
                    }
                }.pickerStyle(.inline)
                Divider()
                Toggle("Run all for comparison", isOn: $compareRaw)
                Divider()
                Toggle("Compare Function and Aqua in Russian-enabled chats", isOn: $compareMessengerRaw)
            } label: {
                Label("Raw · " + selectedModel + (compareRaw ? " + all" : ""), systemImage: "waveform")
            }
            .menuStyle(.borderlessButton).fixedSize()
            .help("Insert " + selectedModel + (compareRaw ? " and compare all raw providers" : " only"))
            Menu {
                Picker("Transcript", selection: $transcriptMode) {
                    ForEach(TranscriptMode.allCases, id: \.self) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }.pickerStyle(.inline)
            } label: {
                Label(transcriptMode.rawValue, systemImage: "captions.bubble")
            }
            .menuStyle(.borderlessButton).fixedSize()
            .help("Live transcript when Zoom is the primary provider")
            Menu {
                Picker("Insert polished text from", selection: $polishProvider) {
                    ForEach(PolishProvider.allCases, id: \.self) { provider in
                        Text(provider.rawValue).tag(provider)
                    }
                }.pickerStyle(.inline)
                Divider()
                Toggle("Run all for comparison", isOn: $comparePolish)
            } label: {
                Label("Polished · " + polishProvider.rawValue + (comparePolish ? " + all" : ""), systemImage: "sparkles")
            }
            .menuStyle(.borderlessButton).fixedSize()
            .help("Insert " + polishProvider.rawValue + (comparePolish ? " and compare both in Dictation history" : "") + ". Function keeps the raw transcript.")
            Spacer(minLength: 4)
            Button(action: state.toggleBoard) {
                Label("⌃⌥⌘/", systemImage: "rectangle.on.rectangle")
            }
            .buttonStyle(.plain)
            .help("Show or hide Automation from any app")
            Divider().frame(height: 14)
            if state.microphone != .authorized {
                Button("Allow microphone", systemImage: "mic") {
                    if state.microphone == .notDetermined {
                        AVCaptureDevice.requestAccess(for: .audio) { _ in
                            DispatchQueue.main.async { state.microphone = AVCaptureDevice.authorizationStatus(for: .audio) }
                        }
                    } else {
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!)
                    }
                }
                .buttonStyle(.plain).foregroundStyle(Atlas.blue)
            } else {
                ViewThatFits {
                    Label("Mic allowed", systemImage: "mic").fixedSize()
                    Image(systemName: "mic")
                }
            }
            if state.trusted {
                HStack(spacing: 6) {
                    Circle().fill(state.listening ? Color.mint : .orange)
                        .frame(width: 6, height: 6)
                    ViewThatFits {
                        Text(state.listening ? "Keyboard ready" : "Waiting for keyboard access…").fixedSize()
                        Image(systemName: "keyboard")
                    }
                }
                .help("Accessibility allowed")
            }
            Divider().frame(height: 14)
            Toggle("Open at Login", isOn: Binding(get: {
                state.login == .enabled || state.login == .requiresApproval
            }, set: state.setLogin))
            .toggleStyle(.switch)
            .controlSize(.mini)
            if state.login == .requiresApproval {
                Button("Approve in Login Items…") { SMAppService.openSystemSettingsLoginItems() }
            }
            Divider().frame(height: 14)
            Button("Quit Automation") { NSApp.terminate(nil) }
                .keyboardShortcut("q")
                .buttonStyle(.plain)
        }
        .font(.system(size: 11.5, weight: .medium))
        .foregroundStyle(Atlas.secondary)
        .padding(.horizontal, 18)
        .frame(height: 39)
    }
}
