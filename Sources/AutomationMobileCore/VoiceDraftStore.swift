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
        try loadDraft(bot).text
    }

    // Existing drafts are plain UTF-8. An invalid UTF-8 prefix keeps a question
    // and its answer atomic and unambiguous even when the user dictates JSON.
    func loadDraft(_ bot: BotProfile) throws -> (text: String, requestId: String?) {
        let data: Data
        do { data = try Data(contentsOf: file(bot)) }
        catch CocoaError.fileReadNoSuchFile { return ("", nil) }
        if data.first != 0xff {
            guard let text = String(data: data, encoding: .utf8) else { throw CocoaError(.fileReadCorruptFile) }
            return (text, nil)
        }
        let answer = try JSONDecoder().decode(BotQuestion.self, from: data.dropFirst())
        return (answer.text, answer.requestId)
    }

    func save(_ text: String, for bot: BotProfile, requestId: String? = nil) throws {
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
        let data = try requestId.map {
            try Data([0xff]) + JSONEncoder().encode(BotQuestion(requestId: $0, text: text))
        } ?? Data(text.utf8)
        try data.write(to: target, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}
