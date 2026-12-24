import Foundation
import CryptoKit

/// One private, atomic snapshot per installation, server and conversation.
public struct VoiceDraftStore: Sendable {
    private let directory: URL
    private let namespace: String

    public init(directory: URL = URL.applicationSupportDirectory.appendingPathComponent("VoiceDrafts"),
                server: String, installation: String) {
        self.directory = directory
        namespace = server + "\u{0}" + installation
    }

    private func file(_ bot: BotProfile) throws -> URL {
        let identity = try JSONEncoder().encode([namespace, bot.id, bot.environmentId, bot.threadId])
        let name = SHA256.hash(data: identity).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(name)
    }

    func load(_ bot: BotProfile) throws -> String {
        do { return try String(contentsOf: file(bot), encoding: .utf8) }
        catch CocoaError.fileReadNoSuchFile { return "" }
    }

    func save(_ text: String, for bot: BotProfile) throws {
        let target = try file(bot)
        if text.isEmpty {
            do { try FileManager.default.removeItem(at: target) }
            catch CocoaError.fileNoSuchFile {}
            return
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        var folder = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
        try Data(text.utf8).write(to: target, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}
