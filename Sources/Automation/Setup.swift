import AppKit
import ServiceManagement
import SwiftUI

final class Setup: ObservableObject {
    @Published var trusted = AXIsProcessTrusted()
    @Published var listening = false
    @Published var login = SMAppService.mainApp.status
    @Published var error: String?
    private var window: NSWindow?

    func show() {
        if window?.isVisible != true {
            let panel = NSWindow(contentViewController: NSHostingController(rootView: SetupView(state: self)))
            panel.title = "Automation"
            panel.styleMask = [.titled, .closable, .resizable]
            panel.setContentSize(NSSize(width: 620, height: 640))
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

private struct SetupView: View {
    @ObservedObject var state: Setup

    var body: some View {
        VStack(spacing: 0) {
            if !state.trusted {
                HStack(spacing: 12) {
                    Image(systemName: "lock.fill").font(.title2).foregroundStyle(.orange)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Accessibility required").font(.headline)
                        Text("Turn on Automation in System Settings to enable shortcuts and media keys.")
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    Button("Open Accessibility Settings…") {
                        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
                        _ = AXIsProcessTrustedWithOptions(options as CFDictionary)
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
                    }
                    .buttonStyle(.borderedProminent)
                }
                .padding(16)
                .background(.orange.opacity(0.08))
                Divider()
            }

            ShortcutView()

            Divider()
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Toggle("Open at Login", isOn: Binding(get: {
                        state.login == .enabled || state.login == .requiresApproval
                    }, set: state.setLogin))
                    if state.login == .requiresApproval {
                        Button("Approve in Login Items…") { SMAppService.openSystemSettingsLoginItems() }
                    }
                    Spacer()
                    if state.trusted {
                        if state.listening {
                            Label("Accessibility allowed", systemImage: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                        } else {
                            Text("Waiting for keyboard access…").foregroundStyle(.secondary)
                        }
                    }
                }
                if let error = state.error { Text(error).foregroundStyle(.red) }
                HStack {
                    Button("Quit Automation") { NSApp.terminate(nil) }
                    Spacer()
                    Button("Done") { NSApp.keyWindow?.close() }.keyboardShortcut(.defaultAction)
                }
            }
            .padding(16)
        }
        .frame(minWidth: 540, minHeight: 440)
    }
}
