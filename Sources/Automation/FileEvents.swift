import CoreServices
import Foundation
import OSLog

/// Keep the callback alive until FSEvents has drained the last queued delivery.
final class FileEvents {
    typealias Handler = (String, FSEventStreamEventFlags) -> Void
    private final class Callback {
        let handle: Handler
        init(_ handle: @escaping Handler) { self.handle = handle }
    }
    private let stream: FSEventStreamRef

    init?(paths: [String], since: FSEventStreamEventId, queue: DispatchQueue, handler: @escaping Handler) {
        let callback = Callback(handler)
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(callback).toOpaque(),
            retain: { _ = Unmanaged<Callback>.fromOpaque($0!).retain(); return $0 },
            release: { Unmanaged<Callback>.fromOpaque($0!).release() }, copyDescription: nil)
        let flags = UInt32(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot)
        let next = withExtendedLifetime(callback) {
            FSEventStreamCreate(nil, { _, info, count, paths, flags, _ in
                let callback = Unmanaged<Callback>.fromOpaque(info!).takeUnretainedValue()
                let names = paths.assumingMemoryBound(to: UnsafePointer<CChar>.self)
                for i in 0..<count where flags[i] & UInt32(kFSEventStreamEventFlagHistoryDone) == 0 {
                    callback.handle(String(cString: names[i]), flags[i])
                }
            }, &context, paths as CFArray, since, 0.15, flags)
        }
        guard let next else { return nil }
        FSEventStreamSetDispatchQueue(next, queue)
        guard FSEventStreamStart(next) else {
            FSEventStreamInvalidate(next)
            FSEventStreamRelease(next)
            return nil
        }
        stream = next
    }

    deinit {
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }
}

/// Watch the parent so atomic replacements, pCloud sync and late setup all work.
final class ConfigurationEvents {
    private let root: URL
    private let onChange: (Bool, Bool) -> Void
    private var stream: FileEvents?
    private var snippets = false
    private var key = false

    init(root: URL = VoiceProvider.secrets, onChange: @escaping (Bool, Bool) -> Void) {
        self.root = root
        self.onChange = onChange
    }

    func start() {
        let since = FSEventsGetCurrentEventId()
        let exists = FileManager.default.fileExists(atPath: root.path)
        let parent = exists ? root : root.deletingLastPathComponent()
        guard let buffer = realpath(parent.path, nil) else { return }
        defer { free(buffer) }
        let path = String(cString: buffer)
        let base = exists ? path : path + "/" + root.lastPathComponent
        stream = FileEvents(paths: [path], since: since, queue: .main) { [weak self] file, flags in
            guard let self else { return }
            let reset = flags & UInt32(kFSEventStreamEventFlagRootChanged | kFSEventStreamEventFlagMustScanSubDirs) != 0
            if reset || file == base && exists != FileManager.default.fileExists(atPath: self.root.path) {
                self.start()
                return
            }
            guard file == base || file.hasPrefix(base + "/") else { return }
            let relative = String(file.dropFirst(base.count))
            self.enqueue(snippets: ["", "/Automation", "/Automation/Snippets",
                                     "/Automation/Snippets/Coding.json", "/Automation/Snippets/Forms.json"].contains(relative),
                         key: relative.isEmpty || relative == "/Function.key")
        }
        if stream == nil { Logger().error("Cannot watch Automation configuration") }
        enqueue(snippets: true, key: true)
    }

    private func enqueue(snippets: Bool, key: Bool) {
        let pending = self.snippets || self.key
        self.snippets = self.snippets || snippets
        self.key = self.key || key
        guard !pending, snippets || key else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            onChange(self.snippets, self.key)
            self.snippets = false
            self.key = false
        }
    }
}
