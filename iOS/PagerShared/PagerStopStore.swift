import Foundation

enum PagerStopStore {
    enum Status { case active, stopped, unknown }

    static var markers: Markers {
        Markers(directory: FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: "group.com.tarantsov.automation"))
    }

    static func status(_ id: String) -> Status { markers.status(id) }

    // Suppress sound on error. Only .stopped confirms a persisted stop.
    static func isStopped(_ id: String) -> Bool { markers.isStopped(id) }

    @discardableResult
    static func stop(_ id: String) -> Bool { markers.stop(id) }

    static func alarmID(_ id: String) -> UUID? {
        guard id.utf8.count == 32, id.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return nil }
        var text = id
        for offset in [20, 16, 12, 8] { text.insert("-", at: text.index(text.startIndex, offsetBy: offset)) }
        return UUID(uuidString: text)
    }

    static func isCanceled(_ id: String) -> Bool { markers.contains(.cancel, id) }

    @discardableResult
    static func stopAndAcknowledge(_ id: String) -> Bool { markers.write(.ack, id) }

    static func pendingIDs() -> [String] { markers.pendingIDs() }

    static func stoppedIDs() -> [String] { markers.stoppedIDs() }

    @discardableResult
    static func markDelivered(_ id: String) -> Bool { markers.write(.sent, id) }

    // A single immutable ack marker means both "silent" and "needs delivery".
    // A cancel never creates an ack. Keep old stop markers readable across upgrades.
    enum Kind: String, CaseIterable {
        case legacy = "pager-stop-", cancel = "pager-cancel-", ack = "pager-ack-", sent = "pager-sent-"
    }

    struct Markers {
        let directory: URL?
        private var backup: URL? { directory?.appendingPathComponent("PagerRecovery", isDirectory: true) }

        func isStopped(_ id: String) -> Bool { status(id) != .active }

        func status(_ id: String) -> Status {
            guard let directory, let backup, let uuid = alarmID(id) else { return .unknown }
            // Prepare the second directory before ever granting sound, so a later
            // failure to create files in the primary directory need not lose a stop.
            try? FileManager.default.createDirectory(at: backup, withIntermediateDirectories: false)
            var result = Status.active
            for root in [directory, backup] {
                let fd = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
                guard fd >= 0 else { result = .unknown; continue }
                defer { close(fd) }
                var info = stat()
                for kind in Kind.allCases {
                    if fstatat(fd, kind.rawValue + uuid.uuidString, &info, AT_SYMLINK_NOFOLLOW) == 0 {
                        return .stopped
                    }
                    if errno != ENOENT { result = .unknown }
                }
            }
            return result
        }

        func stop(_ id: String) -> Bool { write(.cancel, id) }

        // Serialize the final sound decision AND the system handoff with stop writes.
        // A busy or unavailable lock always gives the extension a silent answer.
        func handoff(_ id: String, deliver: (Bool) -> Void) {
            guard let directory else { deliver(false); return }
            let fd = open(directory.path, O_RDONLY | O_DIRECTORY)
            guard fd >= 0 else { deliver(false); return }
            defer { close(fd) }
            guard flock(fd, LOCK_SH | LOCK_NB) == 0 else { deliver(false); return }
            deliver(status(id) == .active)
        }

        func write(_ kind: Kind, _ id: String) -> Bool {
            guard let directory, let backup, let uuid = alarmID(id) else { return false }
            let fd = open(directory.path, O_RDONLY | O_DIRECTORY)
            guard fd >= 0 else { return false }
            defer { close(fd) }
            // Never wait indefinitely on a suspended extension. After a short
            // grace period still persist both markers, even if a handoff already
            // in progress can no longer be fenced.
            for _ in 0..<10 {
                if flock(fd, LOCK_EX | LOCK_NB) == 0 || errno != EWOULDBLOCK { break }
                usleep(1_000)
            }
            var persisted = false
            for root in [directory, backup] {
                if root == backup {
                    try? FileManager.default.createDirectory(at: backup, withIntermediateDirectories: false)
                }
                do {
                    try Data().write(to: root.appendingPathComponent(kind.rawValue + uuid.uuidString),
                                     options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                    persisted = true
                } catch { continue }
            }
            return persisted
        }

        func contains(_ kind: Kind, _ id: String) -> Bool {
            guard let uuid = alarmID(id) else { return false }
            return [directory, backup].compactMap { $0 }.contains { root in
                FileManager.default.fileExists(atPath: root.appendingPathComponent(kind.rawValue + uuid.uuidString).path)
            }
        }

        private func ids(_ kinds: [Kind]) -> Set<String> {
            var result = Set<String>()
            for root in [directory, backup].compactMap({ $0 }) {
                guard let files = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { continue }
                for name in files {
                    guard let kind = kinds.first(where: { name.hasPrefix($0.rawValue) }),
                          let uuid = UUID(uuidString: String(name.dropFirst(kind.rawValue.count))) else { continue }
                    result.insert(uuid.uuidString.replacingOccurrences(of: "-", with: "").lowercased())
                }
            }
            return result
        }

        func pendingIDs() -> [String] { ids([.ack]).subtracting(ids([.sent])).sorted() }
        func stoppedIDs() -> [String] { ids(Kind.allCases).sorted() }
    }
}
