import AppKit
import Foundation
import SystemConfiguration

private enum LegacyVoicePair {
    private static let first = "[ElevenLabs]\n"
    private static let second = "\n\n[Function]\n"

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

struct VoiceRecord: Sendable {
    let raw: [String: String]
    let polished: [String: String]
    let primary: String
    let polishPrimary: String?

    private static let providers = ["Zoom", "ElevenLabs", "Function", "Aqua Voice"]

    // Keep ordinary prose unchanged. Escape lines that could be mistaken for
    // a timestamp, provider heading, or an existing escape.
    private static func escape(_ text: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false).map { line in
            line.hasPrefix("[") || line.hasPrefix("\\") || line == "---" ? "\\" + line : String(line)
        }.joined(separator: "\n")
    }

    var entry: String {
        var sections = [String]()
        for (kind, values, selected) in [("raw", raw, primary), ("polished", polished, polishPrimary)] {
            for name in Self.providers {
                guard let text = values[name], !text.isEmpty else { continue }
                let marker = name == selected ? " primary" : ""
                sections.append("[\(name) \(kind)\(marker)]\n" + Self.escape(text))
            }
        }
        return sections.joined(separator: "\n\n")
    }

    static func transcripts(_ text: String) -> [VoiceHistoryTranscript] {
        let headers = text.matches(of: #/(?:^|\n\n)\[(Zoom|ElevenLabs|Function|Aqua Voice) (raw|polished)( primary)?\]\n/#)
        guard headers.first?.range.lowerBound == text.startIndex else {
            var legacy = LegacyVoicePair.transcripts(text)
            if !legacy.isEmpty { legacy[0].primary = true }
            return legacy
        }
        var columns: [String: VoiceHistoryTranscript] = [:]
        var end = text.endIndex
        for header in headers.reversed() {
            let name = String(header.output.1)
            let body = text[header.range.upperBound..<end].split(separator: "\n", omittingEmptySubsequences: false)
                .map { $0.hasPrefix("\\") ? $0.dropFirst() : $0 }.joined(separator: "\n")
            end = header.range.lowerBound
            var column = columns[name] ?? VoiceHistoryTranscript(label: name, text: "")
            if header.output.2 == "raw" {
                column.text = body
                column.primary = header.output.3 != nil
            } else {
                column.polished = body
                column.polishPrimary = header.output.3 != nil
            }
            columns[name] = column
        }
        return providers.compactMap { columns[$0] }
    }
}

extension Notification.Name {
    static let voiceArchiveChanged = Notification.Name("Automation.VoiceArchiveChanged")
}

struct VoiceHistoryTranscript: Sendable {
    let label: String
    var text: String
    var polished: String? = nil
    var primary: Bool = false
    var polishPrimary: Bool = false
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

    func append(_ record: VoiceRecord, at date: Date) throws {
        let body = record.entry
        guard !body.isEmpty else { return }
        try append(body, at: date)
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
        formatter.dateFormat = "HH:mm"
        let entry = "---\n[\(formatter.string(from: date))]\n\(raw)\n\n"
        try handle.write(contentsOf: Data(entry.utf8))
        try handle.close()
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .voiceArchiveChanged, object: nil)
        }
    }

    func last() -> String? {
        guard let columns = recent(limit: 1).first?.transcripts else { return nil }
        return columns.first(where: { $0.primary })?.text ?? columns.first(where: { !$0.text.isEmpty })?.text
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
                let headers = log.matches(of: #/(?:^|\n\n)---\n\[(\d{2}:\d{2})\]\n/#)
                var end = log.endIndex
                for (index, header) in headers.enumerated().reversed() {
                    let body = log[header.range.upperBound..<end]
                    defer { end = header.range.lowerBound }
                    let final = index == headers.count - 1
                    if final && !body.hasSuffix("\n\n") { continue }
                    let text = String(body.dropLast(final ? 2 : 0))
                    entries.append(.init(id: "\(file):\(index)", timestamp: "\(year)-\(day.prefix(2))-\(day.suffix(2)) \(header.output.1)",
                                         transcripts: VoiceRecord.transcripts(text)))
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
    static func russianMessenger(bundleID: String, name: String) -> Bool {
        switch bundleID.lowercased() {
        case "com.apple.mobilesms", "com.apple.ichat", "com.tdesktop.telegram",
             "ru.keepcoder.telegram", "net.whatsapp.whatsapp", "org.whispersystems.signal-desktop":
            return true
        case "":
            return ["messages", "telegram", "telegram desktop", "whatsapp", "signal"].contains(name.lowercased())
        default:
            return false
        }
    }

    private static let polishedIDs: Set<String> = [
        "com.tinyspeck.slackmacgap", "com.hnc.discord", "com.microsoft.teams2", "us.zoom.xos",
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
        if russianMessenger(bundleID: id, name: name) || polishedIDs.contains(id) || id.hasPrefix("com.apple.safari.webapp.")
            || polishedNames.contains(name.lowercased()) || handlers.contains(id) { return true }
        return defaultPolish
    }
}
