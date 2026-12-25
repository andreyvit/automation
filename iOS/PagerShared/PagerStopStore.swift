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

    // One immutable marker per page. Concurrent processes never rewrite a shared list.
    struct Markers {
        let directory: URL?

        private func name(_ id: String) -> String? {
            guard let uuid = alarmID(id) else { return nil }
            return "pager-stop-" + uuid.uuidString
        }

        func isStopped(_ id: String) -> Bool { status(id) != .active }

        func status(_ id: String) -> Status {
            guard let directory, let name = name(id) else { return .unknown }
            // Only a missing marker in a readable container permits sound.
            let fd = open(directory.path, O_RDONLY | O_DIRECTORY)
            guard fd >= 0 else { return .unknown }
            defer { close(fd) }
            var info = stat()
            if fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 { return .stopped }
            return errno == ENOENT ? .active : .unknown
        }

        func stop(_ id: String) -> Bool {
            guard let directory, let name = name(id) else { return false }
            do {
                try Data().write(to: directory.appendingPathComponent(name),
                                 options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                return true
            } catch {
                return false
            }
        }
    }
}
