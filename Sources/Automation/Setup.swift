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
        if window == nil {
            let panel = NSWindow(contentViewController: NSHostingController(rootView: SetupView(state: self)))
            panel.title = "Automation"
            panel.styleMask = [.titled, .closable]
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
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 14) {
                Image(systemName: "dial.medium.fill").font(.system(size: 36)).foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Automation").font(.title.bold())
                    Text("T3 Code shortcuts and AJAZZ controls").foregroundStyle(.secondary)
                }
            }
            Divider()
            Label(state.trusted ? "Accessibility allowed" : "Accessibility required",
                  systemImage: state.trusted ? "checkmark.circle.fill" : "lock.fill")
                .foregroundStyle(state.trusted ? Color.green : Color.orange)
            if !state.trusted {
                Text("Allow Automation in System Settings to control T3 Code and send media keys.")
                Button("Open Accessibility Settings…") {
                    let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
                    _ = AXIsProcessTrustedWithOptions(options as CFDictionary)
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
                }.buttonStyle(.borderedProminent)
            } else if !state.listening {
                Text("Waiting for keyboard access…").foregroundStyle(.secondary)
            }
            Toggle("Open at Login", isOn: Binding(get: {
                state.login == .enabled || state.login == .requiresApproval
            }, set: state.setLogin))
            if state.login == .requiresApproval {
                Button("Approve in Login Items…") { SMAppService.openSystemSettingsLoginItems() }
            }
            if let error = state.error { Text(error).foregroundStyle(.red) }
            Divider()
            HStack {
                Button("Quit Automation") { NSApp.terminate(nil) }
                Spacer()
                Button("Done") { NSApp.keyWindow?.close() }.keyboardShortcut(.defaultAction)
            }
        }.padding(24).frame(width: 390).fixedSize(horizontal: false, vertical: true)
    }
}
