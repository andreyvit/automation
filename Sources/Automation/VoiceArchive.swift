import AppKit
import Foundation
import SystemConfiguration

/// nil means pending. An empty string means the provider finished without text.
struct VoicePair {
    var eleven: String?
    var function: String?

    var insertion: String? {
        guard let eleven else { return nil }
        return eleven.isEmpty ? function : eleven
    }

    private static let first = "[ElevenLabs]\n"
    private static let second = "\n\n[Function]\n"

    var entry: String? {
        guard let eleven, let function, !eleven.isEmpty || !function.isEmpty else { return nil }
        return Self.first + eleven + Self.second + function
    }

    static func transcripts(_ text: String) -> [VoiceHistoryTranscript] {
        guard text.hasPrefix(first), let boundary = text.range(of: second) else {
            return [.init(label: "Raw", text: text)]
        }
        let primary = text[..<boundary.lowerBound].dropFirst(first.count)
        return [
            VoiceHistoryTranscript(label: "ElevenLabs", text: String(primary)),
            VoiceHistoryTranscript(label: "Function", text: String(text[boundary.upperBound...]))
        ].filter { !$0.text.isEmpty }
    }
}

extension Notification.Name {
    static let voiceArchiveChanged = Notification.Name("Automation.VoiceArchiveChanged")
}

struct VoiceHistoryTranscript: Sendable {
    let label: String
    let text: String
}

struct VoiceHistoryEntry: Identifiable, Sendable {
    let id: String
    let timestamp: String
    let transcripts: [VoiceHistoryTranscript]
}

struct VoiceArchive: Sendable {
    var folder: URL { root }
    private let root: URL
    private let host: String

    init() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let hostname = SCDynamicStoreCopyLocalHostName(nil) as String?
        self.init(root: home.appending(path: "Personal/Dictation"),
                  host: hostname ?? String(ProcessInfo.processInfo.hostName.prefix { $0 != "." }))
    }

    init(root: URL, host: String) {
        self.root = root
        self.host = host
    }

    func append(_ raw: String, at date: Date) throws {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyyMMdd"
        let day = formatter.string(from: date)
        let directory = root.appending(path: String(day.prefix(4)))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let file = directory.appending(path: "\(host)-\(day).txt")
        let fd = open(file.path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        // Existing files may have been created with a more permissive umask.
        guard fchmod(fd, 0o600) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        formatter.dateFormat = "yyyy-MM-dd HH:mm EEE"
        let entry = "---\n[\(formatter.string(from: date))]\n\(raw)\n\n"
        try handle.write(contentsOf: Data(entry.utf8))
        try handle.close()
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .voiceArchiveChanged, object: nil)
        }
    }

    func last() -> String? {
        recent(limit: 1).first?.transcripts.first?.text
    }

    func recent(limit: Int) -> [VoiceHistoryEntry] {
        guard limit > 0 else { return [] }
        var entries = [VoiceHistoryEntry]()
        let fm = FileManager.default
        guard let years = try? fm.contentsOfDirectory(atPath: root.path) else { return [] }
        for year in years.sorted(by: >) where year.count == 4 && year.allSatisfy(\.isNumber) {
            let directory = root.appending(path: year)
            guard let files = try? fm.contentsOfDirectory(atPath: directory.path) else { continue }
            let prefix = "\(host)-\(year)"
            for file in files.sorted(by: >) where file.hasPrefix(prefix) && file.hasSuffix(".txt") {
                let day = file.dropFirst(prefix.count).dropLast(4)
                guard day.count == 4, day.allSatisfy(\.isNumber),
                      let log = try? String(contentsOf: directory.appending(path: file), encoding: .utf8) else { continue }
                let headers = log.matches(of: #/(?:^|\n\n)---\n\[(\d{4}-\d{2}-\d{2} \d{2}:\d{2} [A-Za-z]{3})\]\n/#)
                var end = log.endIndex
                for (index, header) in headers.enumerated().reversed() {
                    let body = log[header.range.upperBound..<end]
                    defer { end = header.range.lowerBound }
                    let final = index == headers.count - 1
                    if final && !body.hasSuffix("\n\n") { continue }
                    let text = String(body.dropLast(final ? 2 : 0))
                    entries.append(.init(id: "\(file):\(index)", timestamp: String(header.output.1),
                                         transcripts: VoicePair.transcripts(text)))
                    if entries.count == limit { return entries }
                }
            }
        }
        return entries
    }
}

enum VoiceRules {
    private static let defaultPolish = false
    private static let rawIDs: Set<String> = [
        "com.t3tools.t3code", "com.openai.codex", "com.openai.chat", "com.anthropic.claudefordesktop",
        "com.heynote.app", "com.apple.terminal", "com.googlecode.iterm2", "com.cmuxterm.app",
        "com.mitchellh.ghostty", "org.alacritty", "net.kovidgoyal.kitty", "dev.warp.warp-stable"
    ]
    // Include installed browsers and mail clients alongside explicit messaging apps.
    static let handlers: Set<String> = Set(["https://example.org", "mailto:person@example.org"].flatMap { address in
        NSWorkspace.shared.urlsForApplications(toOpen: URL(string: address)!)
            .compactMap { Bundle(url: $0)?.bundleIdentifier?.lowercased() }
    })

    // Edit these lists to opt apps into polishing. Agents, terminals, Heynote
    // and all other unlisted apps get the raw transcript.
    private static let polishedIDs: Set<String> = [
        "com.tinyspeck.slackmacgap", "com.apple.mobilesms", "com.apple.ichat",
        "com.tdesktop.telegram", "ru.keepcoder.telegram", "net.whatsapp.whatsapp",
        "org.whispersystems.signal-desktop", "com.hnc.discord", "com.microsoft.teams2", "us.zoom.xos",
        "com.apple.mail", "com.microsoft.outlook", "org.mozilla.thunderbird",
        "com.apple.safari", "com.apple.safaritechnologypreview", "com.google.chrome",
        "org.mozilla.firefox", "com.microsoft.edgemac", "com.brave.browser", "company.thebrowser.browser",
    ]
    private static let polishedNames: Set<String> = [
        "slack", "messages", "telegram", "telegram desktop", "whatsapp", "signal", "discord",
        "microsoft teams", "zoom workplace", "mail", "outlook", "microsoft outlook", "thunderbird",
        "spark", "fastmail", "gmail", "safari", "google chrome", "chromium", "firefox",
        "microsoft edge", "brave browser", "arc", "vivaldi", "opera", "orion", "zen",
    ]

    static func polish(bundleID: String, name: String) -> Bool {
        let id = bundleID.lowercased()
        if rawIDs.contains(id) { return false }
        if polishedIDs.contains(id) || id.hasPrefix("com.apple.safari.webapp.")
            || polishedNames.contains(name.lowercased()) || handlers.contains(id) { return true }
        return defaultPolish
    }
}
