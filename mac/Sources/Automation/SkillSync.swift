import CoreServices
import Foundation
import OSLog

/// The lexical source path doubles as a durable ownership marker, even if the
/// collection link has gone away. Watch the physical paths independently.
final class SkillSync {
    private let home: URL
    private let fm = FileManager.default
    private let queue = DispatchQueue(label: "Automation.skills", qos: .utility)
    private let log = Logger(subsystem: "com.andreyvit.Automation", category: "Skills")
    private var stream: FileEvents?
    private var watched = Set<String>()
    private var interests = Set<String>()
    private var pending = false
    private var primary: URL { home.appending(path: "env/skills") }
    private var extras: URL { home.appending(path: "env/skills.d") }

    init(home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.home = home
    }

    func start() { queue.async { self.update() } }
    func stop() { queue.sync { stream = nil } }

    private func link(_ url: URL) -> String? {
        try? fm.destinationOfSymbolicLink(atPath: url.path)
    }

    private func directory(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return fm.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    // Track missing targets too. FSEvents can only attach to an existing ancestor.
    private func track(_ url: URL) {
        var target = url
        for _ in 0..<32 {
            interests.insert(target.path)
            guard let path = link(target) else { break }
            let base = target.deletingLastPathComponent().resolvingSymlinksInPath()
            target = URL(fileURLWithPath: path, relativeTo: base).absoluteURL
        }
        var parent = target
        while !directory(parent), parent.path != "/" { parent.deleteLastPathComponent() }
        guard let buffer = realpath(parent.path, nil) else { return }
        defer { free(buffer) }
        let real = String(cString: buffer)
        interests.insert(real + target.path.dropFirst(parent.path.count))
        watched.insert(real)
    }

    private func children(_ root: URL) throws -> [URL] {
        guard directory(root) else { return [] }
        return try fm.contentsOfDirectory(atPath: root.path).filter { !$0.hasPrefix(".") }
            .sorted().map { root.appending(path: $0) }
    }

    private func discover() throws -> [String: URL] {
        track(primary)
        track(extras)
        var roots = [primary]
        for collection in try children(extras) where link(collection) != nil {
            track(collection)
            roots.append(collection)
        }
        var skills = [String: URL]()
        for root in roots {
            for item in try children(root) {
                let name = item.lastPathComponent
                guard name != "synced" else { continue }
                if link(item) != nil { track(item) }
                guard directory(item), (try? item.appending(path: "SKILL.md").resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { continue }
                if let winner = skills[name] {
                    log.notice("Collision: \(name, privacy: .public) in \(root.lastPathComponent, privacy: .public), keeping \(winner.deletingLastPathComponent().lastPathComponent, privacy: .public)")
                } else {
                    skills[name] = item
                }
            }
        }
        return skills
    }

    private func managed(_ path: String, name: String) -> Bool {
        if path == primary.appending(path: name).path { return true }
        guard path.hasPrefix(extras.path + "/") else { return false }
        let parts = (path as NSString).pathComponents
        return parts.count == extras.pathComponents.count + 2 &&
            parts.starts(with: extras.pathComponents) && parts.last == name &&
            ![".", ".."].contains(parts[parts.count - 2])
    }

    private func apply(_ skills: [String: URL], to root: URL) throws {
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let existing = try children(root).map(\.lastPathComponent)
        for name in Set(existing).union(skills.keys) where name != "synced" {
            let dest = root.appending(path: name)
            let wanted = skills[name]
            if let path = link(dest) {
                if let wanted, dest.resolvingSymlinksInPath().path == wanted.resolvingSymlinksInPath().path { continue }
                guard managed(path, name: name) else {
                    if wanted != nil { log.notice("Preserved unrelated link: \(name, privacy: .public)") }
                    continue
                }
                // unlink never recursively removes a directory.
                guard link(dest) == path, unlink(dest.path) == 0 else { continue }
            }
            guard let wanted else { continue }
            do {
                try fm.createSymbolicLink(atPath: dest.path, withDestinationPath: wanted.path)
                log.info("Linked \(name, privacy: .public)")
            } catch {
                log.notice("Could not link \(name, privacy: .public), preserving existing entries")
            }
        }
    }

    private func update() {
        let since = FSEventsGetCurrentEventId()
        let old = watched
        let oldInterests = interests
        watched = []
        interests = []
        do {
            let skills = try discover()
            for folder in [".agents/skills", ".claude/skills"] {
                do { try apply(skills, to: home.appending(path: folder)) }
                catch { log.error("Cannot update \(folder, privacy: .public): \(error.localizedDescription)") }
            }
            log.notice("Reconciled \(skills.count) skills")
        } catch {
            watched.formUnion(old)
            interests.formUnion(oldInterests)
            log.error("Skill discovery failed: \(error.localizedDescription)")
        }
        if stream == nil || old != watched { watch(since: since) }
    }

    private func changed(_ path: String, flags: FSEventStreamEventFlags) {
        let reset = flags & UInt32(kFSEventStreamEventFlagRootChanged | kFSEventStreamEventFlagMustScanSubDirs) != 0
        guard !pending, reset || interests.contains(where: {
            path == $0 || path.hasPrefix($0 + "/") || $0.hasPrefix(path + "/")
        }) else { return }
        pending = true
        queue.async { [weak self] in
            guard let self, stream != nil else { return }
            pending = false
            update()
        }
    }

    private func watch(since: FSEventStreamEventId) {
        if let next = FileEvents(paths: Array(watched), since: since, queue: queue, handler: { [weak self] in
            self?.changed($0, flags: $1)
        }) {
            stream = next
        } else { log.error("Cannot start skill watcher") }
    }
}
