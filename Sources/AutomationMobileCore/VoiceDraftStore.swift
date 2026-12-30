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

    struct Snapshot: Codable {
        var text = ""
        var requestId: String?
        var outbox: [VoiceOutboxItem] = []
        var draftRouteId: String?

        struct Draft: Codable {
            let text: String
            let requestId: String?
        }
        private(set) var parked: [String: Draft]?
        private(set) var unassigned: [Draft]?
        var hasRecovery: Bool { parked?.isEmpty == false || unassigned?.isEmpty == false }
        var hadRoute: Bool?

        var recoveryDrafts: [(routeID: String, text: String)] {
            let previous = (parked ?? [:]).sorted { $0.key < $1.key }.map { ($0.key, $0.value.text) }
            return previous + (unassigned ?? []).map { ("", $0.text) }
        }

        mutating func parkActive() throws {
            let draft = Draft(text: text, requestId: requestId)
            if let previous = draftRouteId, !previous.isEmpty {
                guard parked?[previous] == nil else { throw CocoaError(.fileReadCorruptFile) }
                if parked == nil { parked = [:] }
                parked?[previous] = draft
            } else {
                if unassigned == nil { unassigned = [] }
                unassigned?.append(draft)
            }
            draftRouteId = nil
        }

        // Missing routing information never detaches a draft from its chat.
        // Return true when ownership must persist the new selection, so that a
        // later missing route cannot pick up the previous chat's draft.
        @discardableResult
        mutating func select(_ route: String) throws -> Bool {
            guard !route.isEmpty else { return false }
            guard draftRouteId != route else { return false }
            guard !text.isEmpty || parked?[route] != nil else { return false }
            if !text.isEmpty {
                // Legacy drafts (nil) include answers already tied to a question.
                // Newly unbound answers ("") must never follow a different question.
                let legacy = draftRouteId == nil
                if legacy || (draftRouteId == "" && requestId == nil),
                   hadRoute != true, outbox.isEmpty, !hasRecovery {
                    draftRouteId = route
                    return true
                }
                try parkActive()
            }
            let draft = parked?.removeValue(forKey: route)
            text = draft?.text ?? ""
            requestId = draft?.requestId
            draftRouteId = draft == nil ? nil : route
            return true
        }
    }

    // Engine replacement can briefly leave two writers. Serialize read/modify/write
    // across instances, and reject writes based on a superseded snapshot.
    private static let lock = NSLock()
    private static let writers = NSMapTable<NSURL, Versions>.strongToWeakObjects()
    private final class Versions: @unchecked Sendable {
        // Access only under VoiceDraftStore.lock.
        var retired = Set<URL>()
        var knownRoutes = Set<URL>()
        var seen: [URL: SHA256.Digest] = [:]
    }
    private let versions = Versions()

    private enum Failure: Error { case staleSnapshot, conflictingSend }

    private func read(_ target: URL) throws -> (Snapshot, SHA256.Digest) {
        let data: Data
        do { data = try Data(contentsOf: target) }
        catch CocoaError.fileReadNoSuchFile { return (Snapshot(), SHA256.hash(data: Data())) }
        let snapshot: Snapshot
        // Both markers are invalid UTF-8, so dictated JSON stays plain text.
        switch data.first {
        case 0xfe:
            snapshot = try JSONDecoder().decode(Snapshot.self, from: data.dropFirst())
            guard Set(snapshot.outbox.map(\.messageId)).count == snapshot.outbox.count,
                  Set(snapshot.outbox.map(\.commandId)).count == snapshot.outbox.count
            else { throw CocoaError(.fileReadCorruptFile) }
        case 0xff:
            let answer = try JSONDecoder().decode(BotQuestion.self, from: data.dropFirst())
            snapshot = Snapshot(text: answer.text, requestId: answer.requestId)
        default:
            guard let text = String(data: data, encoding: .utf8) else { throw CocoaError(.fileReadCorruptFile) }
            snapshot = Snapshot(text: text)
        }
        return (snapshot, SHA256.hash(data: data))
    }

    /// Engine startup takes over writing from the previous engine. Read-only
    /// callers use loadDraft/loadOutbox so inspection cannot retire a writer.
    func loadSnapshot(_ bot: BotProfile) throws -> Snapshot {
        try readSnapshot(bot, takeOwnership: true)
    }

    private func readSnapshot(_ bot: BotProfile, takeOwnership: Bool = false) throws -> Snapshot {
        try Self.lock.withLock {
            let target = try file(bot)
            var (snapshot, version) = try read(target)
            let route = bot.routeId ?? ""
            let changed = try snapshot.select(route)
            if takeOwnership {
                guard !versions.retired.contains(target) else { throw Failure.staleSnapshot }
                if changed {
                    version = SHA256.hash(data: try write(snapshot, to: target))
                }
                if let previous = Self.writers.object(forKey: target as NSURL), previous !== versions {
                    if previous.knownRoutes.contains(target) { versions.knownRoutes.insert(target) }
                    previous.retired.insert(target)
                }
                if !route.isEmpty { versions.knownRoutes.insert(target) }
                Self.writers.setObject(versions, forKey: target as NSURL)
            }
            versions.seen[target] = version
            return snapshot
        }
    }

    func loadDraft(_ bot: BotProfile) throws -> (text: String, requestId: String?) {
        let snapshot = try readSnapshot(bot)
        return (snapshot.text, snapshot.requestId)
    }

    func loadOutbox(_ bot: BotProfile) throws -> [VoiceOutboxItem] {
        try readSnapshot(bot).outbox
    }

    func save(_ text: String, for bot: BotProfile, requestId: String? = nil) throws {
        try update(bot) { snapshot in
            if bot.routeId?.isEmpty != false, !text.isEmpty, !snapshot.text.isEmpty,
               requestId != snapshot.requestId {
                try snapshot.parkActive()
            }
            snapshot.text = text
            snapshot.requestId = text.isEmpty ? nil : requestId
            snapshot.draftRouteId = text.isEmpty ? nil : (snapshot.draftRouteId ?? bot.routeId ?? "")
        }
    }

    func saveOutbox(_ items: [VoiceOutboxItem], for bot: BotProfile, clearingDraft: Bool = false) throws {
        try update(bot) { snapshot in
            var commands = [String: VoiceOutboxItem](), messages = Set<String>()
            for item in items {
                guard commands.updateValue(item, forKey: item.commandId) == nil, messages.insert(item.messageId).inserted
                else { throw Failure.conflictingSend }
            }
            for saved in snapshot.outbox {
                if let item = commands[saved.commandId] {
                    guard item.sameSubmission(as: saved) else { throw Failure.conflictingSend }
                } else if messages.contains(saved.messageId) {
                    throw Failure.conflictingSend
                }
            }
            snapshot.outbox = items
            if clearingDraft {
                snapshot.text = ""
                snapshot.requestId = nil
                snapshot.draftRouteId = nil
            }
        }
    }

    private func update(_ bot: BotProfile, change: (inout Snapshot) throws -> Void) throws {
        try Self.lock.withLock {
            let target = try file(bot)
            guard !versions.retired.contains(target) else { throw Failure.staleSnapshot }
            if let owner = Self.writers.object(forKey: target as NSURL), owner !== versions {
                throw Failure.staleSnapshot
            }
            let (current, version) = try read(target)
            var snapshot = current
            if let seen = versions.seen[target], seen != version { throw Failure.staleSnapshot }
            try snapshot.select(bot.routeId ?? "")
            if bot.routeId?.isEmpty == false { versions.knownRoutes.insert(target) }
            if versions.knownRoutes.contains(target) { snapshot.hadRoute = true }
            try change(&snapshot)
            let data = try write(snapshot, to: target)
            versions.seen[target] = SHA256.hash(data: data)
        }
    }

    private func write(_ snapshot: Snapshot, to target: URL) throws -> Data {
        if snapshot.text.isEmpty && snapshot.outbox.isEmpty && !snapshot.hasRecovery {
            do { try FileManager.default.removeItem(at: target) }
            catch CocoaError.fileNoSuchFile {}
            return Data()
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        var folder = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
        let data = try Data([0xfe]) + JSONEncoder().encode(snapshot)
        try data.write(to: target, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        return data
    }
}
