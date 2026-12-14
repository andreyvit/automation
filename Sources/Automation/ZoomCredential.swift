import Foundation

/// Resolve once outside the input event path. Never persist the key or pass it on the command line.
final class ZoomCredential {
    static let shared = ZoomCredential()
    private let queue = DispatchQueue(label: "Automation.ZoomCredential", qos: .userInitiated)
    private var key: String?
    private var retry = Date.distantPast

    func warm() { queue.async { _ = self.resolve() } }

    // Only called by the socket queue. Capture can start while 1Password is loading.
    func get() -> String? { queue.sync { resolve() } }

    private func resolve() -> String? {
        if key == nil && Date() >= retry {
            key = Self.read()
            retry = Date().addingTimeInterval(30)
        }
        return key
    }

    static func read() -> String? {
        let tokenFile = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".config/1password-agent/token")
        guard let token = try? String(contentsOf: tokenFile, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty else { return nil }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/op")
        task.arguments = ["item", "get", "Zoom AI Services — Automation", "--vault", "AI Andrey",
                          "--fields", "credential", "--reveal"]
        task.environment = ["OP_SERVICE_ACCOUNT_TOKEN": token, "HOME": NSHomeDirectory(), "PATH": "/opt/homebrew/bin:/usr/bin:/bin"]
        let output = Pipe()
        task.standardOutput = output
        task.standardError = FileHandle.nullDevice
        task.standardInput = FileHandle.nullDevice
        do { try task.run() } catch { return nil }
        DispatchQueue.global().asyncAfter(deadline: .now() + 15) { if task.isRunning { task.terminate() } }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        let key = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return task.terminationStatus == 0 && !key.isEmpty ? key : nil
    }
}
