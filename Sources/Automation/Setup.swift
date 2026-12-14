import AVFoundation
import AppKit
import ServiceManagement
import SwiftUI

final class Setup: ObservableObject {
    @Published var trusted = AXIsProcessTrusted()
    @Published var listening = false
    @Published var login = SMAppService.mainApp.status
    @Published var microphone = AVCaptureDevice.authorizationStatus(for: .audio)
    @Published var aqua = false
    @Published var error: String?
    private var window: NSWindow?

    private var previousApp: NSRunningApplication?

    func toggleBoard() {
        if let window, window.isKeyWindow {
            window.orderOut(nil)
            if let previousApp, !previousApp.isTerminated { previousApp.activate() }
            self.previousApp = nil
        } else {
            show()
        }
    }

    func show() {
        if let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != getpid() {
            previousApp = front
        }
        if window?.isVisible != true {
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
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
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
    @AppStorage(VoiceProvider.preferenceKey) private var rawProvider = VoiceProvider.function.rawValue

    var body: some View {
        VStack(spacing: 0) {
            ShortcutView()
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

    private var footer: some View {
        HStack(spacing: 14) {
            HStack(spacing: 6) {
                Image(systemName: "waveform").foregroundStyle(Atlas.blue)
                Text("Raw dictation").foregroundStyle(Atlas.ink)
                Picker("Raw dictation", selection: $rawProvider) {
                    ForEach(VoiceProvider.allCases, id: \.rawValue) { provider in
                        Text(provider.rawValue).tag(provider.rawValue)
                    }
                }
                .labelsHidden().pickerStyle(.menu).controlSize(.small)
            }
            .fixedSize()
            .help("Applies to the next raw recording. Cleanup always uses Function.")
            ViewThatFits(in: .horizontal) {
                Label("Cleanup · Function", systemImage: "sparkles").fixedSize()
                Color.clear.frame(width: 0, height: 1)
            }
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
                        AVCaptureDevice.requestAccess(for: .audio) { _ in }
                    } else {
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!)
                    }
                }
                .buttonStyle(.plain).foregroundStyle(Atlas.blue)
            } else {
                Label(state.aqua ? "Aqua Voice active" : "Mic allowed", systemImage: "mic")
                    .help("Automation yields dictation keys while Aqua Voice is open.")
            }
            if state.trusted {
                HStack(spacing: 6) {
                    Circle().fill(state.listening ? Color.mint : .orange)
                        .frame(width: 6, height: 6)
                    Text(state.listening ? "Keyboard ready" : "Waiting for keyboard access…")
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
