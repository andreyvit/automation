import AppKit
import ApplicationServices
import Foundation
import OSLog

// MARK: - Pure Zoom Name Filter & Window Classifier

enum ZoomNameFilter {
    private static let blockedExactTitles: Set<String> = [
        "mute",
        "unmute",
        "mute audio",
        "unmute audio",
        "start video",
        "stop video",
        "audio",
        "video",
        "audio settings",
        "video settings",
        "join audio",
        "leave audio",
        "participants",
        "participants list",
        "chat",
        "meeting chat",
        "team chat",
        "share",
        "share screen",
        "stop share",
        "pause share",
        "new share",
        "annotate",
        "remote control",
        "record",
        "recording",
        "recording...",
        "pause recording",
        "stop recording",
        "reactions",
        "security",
        "apps",
        "whiteboards",
        "notes",
        "more",
        "leave",
        "leave meeting",
        "end",
        "end meeting",
        "end meeting for all",
        "view",
        "view options",
        "speaker",
        "speaker view",
        "gallery",
        "gallery view",
        "multi-speaker",
        "immersive",
        "zoom",
        "zoom meeting",
        "zoom webinar",
        "zoom workplace",
        "captions",
        "show captions",
        "hide captions",
        "closed caption",
        "live transcript",
        "transcript",
        "ai companion",
        "zoom ai companion",
        "host tools",
        "breakout rooms",
        "polls",
        "polls/quizzes",
        "q&a",
        "raise hand",
        "lower hand",
        "invite",
        "mute all",
        "unmute all",
        "ask all to unmute",
        "search",
        "find a participant",
        "close",
        "minimize",
        "maximize",
        "full screen",
        "enter full screen",
        "exit full screen",
        "hide self view",
        "show self view",
        "hide non-video participants",
        "pin",
        "unpin",
        "spotlight",
        "rename",
        "meeting info",
        "meeting information",
        "encryption",
        "encrypted",
        "original sound",
        "original sound for musicians: off",
        "original sound for musicians: on",
        "hd",
        "live",
        "connecting",
        "connecting...",
        "reconnecting...",
        "waiting for host",
        "waiting room",
        "in the meeting",
        "settings",
        "preferences",
        "help",
        "feedback",
        "notifications",
        "copy link",
        "copy invite link",
        "passcode",
        "meeting id",
        "host",
        "co-host",
        "cohost",
        "me",
        "you",
        "guest",
        "talking",
        "speaking",
        "active speaker",
        "pop out",
        "merge to meeting window",
    ]

    private static let blockedPrefixes: [String] = [
        "participants (",
        "chat (",
        "reactions (",
        "meeting id:",
        "passcode:",
        "you are ",
        "press ",
        "click ",
        "double-click ",
        "select ",
        "switch to ",
        "open ",
        "show ",
        "hide ",
        "toggle ",
        "turn on ",
        "turn off ",
        "enable ",
        "disable ",
        "mute ",
        "unmute ",
        "start ",
        "stop ",
        "leave ",
        "end ",
        "share ",
        "record ",
        "zoom ",
    ]

    private static let leadingSpeakerPrefixes: [String] = [
        "active speaker:",
        "speaking:",
        "talking:",
    ]

    private static let parentheticalStatusTokens: Set<String> = [
        "host",
        "co-host",
        "cohost",
        "me",
        "you",
        "guest",
        "external",
        "muted",
        "unmuted",
        "audio",
        "video",
        "presenter",
        "panelist",
        "interpreter",
        "organizer",
        "phone",
        "dial-in",
        "verified",
        "original sound",
    ]

    private static let trailingCommaClauses: [String] = [
        "computer audio muted",
        "computer audio unmuted",
        "computer audio on",
        "computer audio off",
        "computer audio",
        "phone audio muted",
        "phone audio unmuted",
        "phone audio",
        "dial-in audio muted",
        "dial-in audio unmuted",
        "no audio connected",
        "no audio",
        "connecting to audio",
        "connecting audio",
        "audio muted",
        "audio unmuted",
        "audio on",
        "audio off",
        "video muted",
        "video unmuted",
        "video on",
        "video off",
        "camera on",
        "camera off",
        "mic on",
        "mic off",
        "microphone muted",
        "microphone unmuted",
        "microphone on",
        "microphone off",
        "screen sharing",
        "sharing screen",
        "sharing",
        "hand raised",
        "raised hand",
        "raising hand",
        "not muted",
        "unmuted",
        "muted",
        "audio",
        "video",
        "active speaker",
        "currently speaking",
        "speaking",
        "talking",
        "spotlighted",
        "pinned",
        "recording",
        "co-host",
        "cohost",
        "host",
        "me",
        "you",
    ]

    private static let trailingDashClauses: [String] = [
        "unmuted",
        "muted",
        "audio off",
        "audio on",
        "video off",
        "video on",
        "host",
        "co-host",
        "me",
        "you",
    ]

    private static let nonCallZoomWindowExact: Set<String> = [
        "zoom",
        "zoom workplace",
        "zoom.us",
        "zoom cloud meetings",
        "zoom share statusbar window",
        "zoom client healthcheck",
        "chat",
        "team chat",
        "zoom chat",
        "settings",
        "preferences",
        "notifications",
        "sign in",
        "log in",
        "home",
        "mail",
        "calendar",
        "phone",
        "clips",
        "notes",
        "whiteboards",
        "docs",
        "scheduler",
        "apps",
        "about zoom",
        "about zoom workplace",
        "check for updates",
    ]

    private static let nonCallZoomWindowPrefixes: [String] = [
        "zoom workplace -",
        "zoom workplace –",
        "zoom workplace —",
        "zoom chat",
        "team chat",
        "zoom mail",
        "zoom calendar",
        "zoom phone",
        "zoom clips",
        "zoom notes",
        "zoom whiteboards",
        "zoom docs",
        "zoom settings",
        "zoom preferences",
        "zoom share statusbar",
    ]

    /// Classifies whether a Zoom window title belongs to an active meeting/webinar/participants window
    /// (as opposed to Zoom Workplace hub, chat, or settings windows).
    static func isZoomMeetingWindow(title: String) -> Bool {
        let normalized = collapseWhitespace(title)
        guard !normalized.isEmpty else { return false }
        let lower = normalized.lowercased()

        // Privacy & scope: never traverse chat, message, settings, or Zoom Workplace hub windows.
        if containsPrivacyWord(lower) { return false }
        if lower.contains("settings") || lower.contains("preferences") { return false }
        if nonCallZoomWindowExact.contains(lower) { return false }
        if nonCallZoomWindowPrefixes.contains(where: { lower.hasPrefix($0) }) { return false }

        return true
    }

    /// Higher priority for explicit Zoom meeting/webinar/participants window titles.
    static func isExplicitZoomMeetingWindow(title: String) -> Bool {
        let lower = collapseWhitespace(title).lowercased()
        guard isZoomMeetingWindow(title: lower) else { return false }
        return lower.contains("zoom meeting")
            || lower.contains("zoom webinar")
            || lower.contains("personal meeting room")
            || lower.contains("breakout room")
            || lower.hasPrefix("participants")
    }

    /// Privacy filter for AX subtree pruning: returns true if an element should be completely skipped
    /// so chat/message text or editable fields are never read or dumped.
    static func shouldPruneAXElement(
        role: String?,
        subrole: String?,
        title: String?,
        description: String?,
        identifier: String?
    ) -> Bool {
        if let role {
            switch role {
            case "AXTextField", "AXTextArea", "AXWebArea", "AXSearchField", "AXComboBox":
                return true
            default:
                break
            }
        }
        if subrole == "AXSecureTextField" { return true }

        for candidate in [title, description, identifier].compactMap({ $0 }) {
            let lower = candidate.lowercased()
            if lower.contains("chat") || lower.contains("message") {
                return true
            }
        }
        return false
    }

    /// Sanitizes a raw AX label into a clean participant/speaker name, or returns `nil` if it is
    /// UI chrome, chat text, a timestamp, a pure number, too short, or too long.
    static func sanitize(_ raw: String) -> String? {
        var text = collapseWhitespace(raw)
        guard !text.isEmpty else { return nil }

        // Reject excessively long raw labels early (e.g. paragraphs/tooltips),
        // while allowing slightly over 60 chars before status-suffix stripping.
        guard text.count <= 140 else { return nil }

        // Strip leading speaker indicator ("Speaking: Name", "Talking: Name").
        let lowerInitial = text.lowercased()
        for prefix in leadingSpeakerPrefixes {
            if lowerInitial.hasPrefix(prefix) {
                text = String(text.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                break
            }
        }

        // Iteratively strip trailing Zoom status/role suffixes:
        // e.g. "Alice (Host, me), audio muted, video off" -> "Alice"
        var changed = true
        while changed {
            changed = false

            if let stripped = stripTrailingCommaStatus(text) {
                text = stripped
                changed = true
                continue
            }

            if let stripped = stripTrailingParentheticalStatus(text) {
                text = stripped
                changed = true
                continue
            }

            if let stripped = stripTrailingDashStatus(text) {
                text = stripped
                changed = true
                continue
            }
        }

        text = text.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",;:|•·")))
        guard text.count >= 2, text.count <= 60 else { return nil }

        let lower = text.lowercased()

        // Must contain at least one letter (supports Latin, Cyrillic, CJK, accented characters, etc.).
        guard text.contains(where: \.isLetter) else { return nil }

        // Reject URLs and obvious technical strings.
        if lower.contains("http://") || lower.contains("https://") || lower.contains("www.") || lower.contains("zoom.us/") {
            return nil
        }

        // Reject timestamps and pure numbers/counts.
        if isTimestamp(lower) || isNumericOrCount(lower) {
            return nil
        }

        // Reject chat/message labels (word-level so surnames like "Chatterjee" remain valid).
        if containsPrivacyWord(lower) {
            return nil
        }

        // Reject Zoom UI chrome.
        if blockedExactTitles.contains(lower) { return nil }
        if blockedPrefixes.contains(where: { lower.hasPrefix($0) }) { return nil }

        // Reject sentence-like tooltips (too many words or terminal sentence punctuation).
        let words = text.split(separator: " ")
        if words.count > 6 { return nil }
        if text.hasSuffix("?") || text.hasSuffix("!") { return nil }

        return text
    }

    static func isGenericMeetingTitle(_ title: String?) -> Bool {
        guard let title else { return true }
        let lower = collapseWhitespace(title).lowercased()
        return lower.isEmpty
            || lower == "zoom"
            || lower == "zoom meeting"
            || lower == "zoom webinar"
            || lower == "zoom workplace"
            || lower == "zoom share statusbar window"
            || lower.contains("share statusbar")
            || lower == "meeting"
    }

    static func deduplicate(_ rawNames: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for raw in rawNames {
            guard let clean = sanitize(raw) else { continue }
            let key = clean.lowercased()
            if seen.insert(key).inserted {
                result.append(clean)
            }
        }
        return result
    }

    /// Pure participant and meeting-title extractor over captured Zoom AX nodes.
    static func extractFromNodes(_ nodes: [ZoomAXNode], fallbackTitle: String? = nil) -> (names: [String], title: String?) {
        var rawCandidates: [String] = []
        var topBarTitle: String?

        for node in nodes {
            if node.identifier == "MeetingTopBarInfoButton" {
                let candidateTitle = collapseWhitespace(node.description ?? node.title ?? "")
                if !isGenericMeetingTitle(candidateTitle) && !containsPrivacyWord(candidateTitle.lowercased()) {
                    topBarTitle = candidateTitle
                }
                continue
            }

            let isStaticText = node.role == "AXStaticText"
            if node.inParticipantContainer {
                if isStaticText, let value = node.value { rawCandidates.append(value) }
                if let title = node.title { rawCandidates.append(title) }
                if let desc = node.description { rawCandidates.append(desc) }
                continue
            }

            guard node.depth >= 1 else { continue }
            let role = node.role ?? ""
            let isCandidateRole = role == "AXTabGroup"
                || role == "AXGroup"
                || role == "AXCell"
                || role == "AXLayoutItem"
                || role == "AXButton"
                || isStaticText
            guard isCandidateRole else { continue }

            let idLower = (node.identifier ?? "").lowercased()
            let looksLikeTile = idLower.contains("video")
                || idLower.contains("gallery")
                || idLower.contains("participant")
                || idLower.contains("attendee")
                || idLower.contains("speaker")
                || idLower.contains("avatar")
                || idLower.contains("tile")
            let combinedLower = "\(node.title ?? "") \(node.description ?? "") \(node.value ?? "")".lowercased()
            let hasParticipantCue = combinedLower.contains("(host")
                || combinedLower.contains("(me)")
                || combinedLower.contains("(co-host")
                || combinedLower.contains("(guest)")
                || combinedLower.contains("(external)")
                || combinedLower.contains(", computer audio")
                || combinedLower.contains(", phone audio")
                || combinedLower.contains(", no audio")
                || combinedLower.contains(", connecting to audio")
                || combinedLower.contains(", muted")
                || combinedLower.contains(", unmuted")
                || combinedLower.contains(", audio")
                || combinedLower.contains(", video")
            if looksLikeTile || hasParticipantCue {
                if isStaticText, let value = node.value { rawCandidates.append(value) }
                if let title = node.title { rawCandidates.append(title) }
                if let desc = node.description { rawCandidates.append(desc) }
            }
        }

        return (deduplicate(rawCandidates), topBarTitle ?? fallbackTitle)
    }

    // MARK: - Helpers

    private static func collapseWhitespace(_ input: String) -> String {
        input
            .replacingOccurrences(of: "\u{00A0}", with: " ")
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private static func stripTrailingCommaStatus(_ text: String) -> String? {
        guard let commaIdx = text.lastIndex(of: ",") else { return nil }
        let suffix = text[text.index(after: commaIdx)...]
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard trailingCommaClauses.contains(suffix) else { return nil }
        let head = text[..<commaIdx].trimmingCharacters(in: .whitespacesAndNewlines)
        return head.isEmpty ? nil : head
    }

    private static func stripTrailingParentheticalStatus(_ text: String) -> String? {
        guard text.hasSuffix(")"), let openIdx = text.lastIndex(of: "(") else { return nil }
        let inside = text[text.index(after: openIdx) ..< text.index(before: text.endIndex)]
        let parts = inside
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
        guard !parts.isEmpty, parts.allSatisfy({ parentheticalStatusTokens.contains($0) }) else {
            return nil
        }
        let head = text[..<openIdx].trimmingCharacters(in: .whitespacesAndNewlines)
        return head.isEmpty ? nil : head
    }

    private static func stripTrailingDashStatus(_ text: String) -> String? {
        for separator in [" - ", " – ", " — ", " · "] {
            if let range = text.range(of: separator, options: .backwards) {
                let suffix = text[range.upperBound...]
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
                if trailingDashClauses.contains(suffix) {
                    let head = text[..<range.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
                    return head.isEmpty ? nil : head
                }
            }
        }
        return nil
    }

    private static func isTimestamp(_ lower: String) -> Bool {
        // Matches "00:12", "1:23:45", "12:05 pm", "9:30 am", "01:02:03"
        let trimmed = lower.trimmingCharacters(in: .whitespaces)
        var core = trimmed
        for meridiem in [" am", " pm", "am", "pm"] {
            if core.hasSuffix(meridiem) {
                core = String(core.dropLast(meridiem.count)).trimmingCharacters(in: .whitespaces)
                break
            }
        }
        let parts = core.split(separator: ":")
        guard parts.count == 2 || parts.count == 3 else { return false }
        return parts.allSatisfy { !$0.isEmpty && $0.count <= 2 && $0.allSatisfy(\.isNumber) }
    }

    private static func isNumericOrCount(_ lower: String) -> Bool {
        let stripped = lower.replacingOccurrences(of: "%", with: "")
            .replacingOccurrences(of: "/", with: "")
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: ".", with: "")
            .replacingOccurrences(of: " ", with: "")
        if stripped.isEmpty || stripped.allSatisfy(\.isNumber) {
            return true
        }
        // e.g. "3 participants", "12 attendees"
        let parts = lower.split(separator: " ")
        if parts.count == 2, parts[0].allSatisfy(\.isNumber) {
            let unit = String(parts[1])
            if ["participant", "participants", "attendee", "attendees", "people", "person", "members", "others", "min", "mins", "sec", "secs"].contains(unit) {
                return true
            }
        }
        return false
    }

    private static func containsPrivacyWord(_ lower: String) -> Bool {
        let tokens = lower.components(separatedBy: CharacterSet.alphanumerics.inverted)
        return tokens.contains("chat") || tokens.contains("message") || tokens.contains("messages")
    }
}

// MARK: - Zoom AX Node Model & Speaker Reader

struct ZoomAXNode: Equatable, Sendable {
    var role: String?
    var subrole: String?
    var title: String?
    var description: String?
    var value: String?
    var identifier: String?
    var depth: Int
    var inParticipantContainer: Bool
}

final class MeetingSpeakerReader {
    typealias ZoomReadResult = (names: [String], title: String?, rawDump: String?)

    private struct DumpCheckpoint {
        let tag: String
        let delaySeconds: TimeInterval
    }

    private static let dumpCheckpoints: [DumpCheckpoint] = [
        DumpCheckpoint(tag: "start", delaySeconds: 0),
        DumpCheckpoint(tag: "2m", delaySeconds: 120),
        DumpCheckpoint(tag: "10m", delaySeconds: 600),
        DumpCheckpoint(tag: "20m", delaySeconds: 1200),
    ]

    static let defaultMaxSamplingDuration: TimeInterval = 20 * 60
    private static let maxNodes = 600
    private static let maxDepth = 12
    private static let maxDumpBytes = 32_768

    private let log = Logger(subsystem: "com.andreyvit.Automation", category: "MeetingSpeakerReader")
    private let queue = DispatchQueue(label: "com.andreyvit.Automation.MeetingSpeakerReader", qos: .utility)

    private let initialDelay: TimeInterval
    private let repeatInterval: TimeInterval
    private let reader: (Int32, TimeInterval) -> ZoomReadResult
    private let processAliveCheck: (Int32) -> Bool
    private let nowProvider: () -> Date

    private var sessionToken: UUID?
    private var timer: DispatchSourceTimer?
    private var startedAt: Date?
    private var completedDumpTags: Set<String> = []
    private var accumulatedSpeakers: [String] = []
    private var accumulatedLower: Set<String> = []
    private var lastPublishedTitle: String?

    convenience init() {
        self.init(
            initialDelay: 3.0,
            repeatInterval: 30.0,
            reader: MeetingSpeakerReader.readZoomSpeakers,
            processAliveCheck: MeetingSpeakerReader.isProcessAlive,
            nowProvider: Date.init
        )
    }

    init(
        initialDelay: TimeInterval = 3.0,
        repeatInterval: TimeInterval = 30.0,
        reader: @escaping (Int32, TimeInterval) -> ZoomReadResult = MeetingSpeakerReader.readZoomSpeakers,
        processAliveCheck: @escaping (Int32) -> Bool = MeetingSpeakerReader.isProcessAlive,
        nowProvider: @escaping () -> Date = Date.init
    ) {
        self.initialDelay = max(0, initialDelay)
        self.repeatInterval = max(0.05, repeatInterval)
        self.reader = reader
        self.processAliveCheck = processAliveCheck
        self.nowProvider = nowProvider
    }

    deinit {
        timer?.cancel()
        timer = nil
    }

    func startSampling(
        recordingId: String,
        pid: Int32,
        diagnosticsRoot: URL = MeetingPaths.diagnosticsRoot,
        writeDiagnostics: Bool = true,
        onTitle: ((String) -> Void)? = nil,
        onSpeakers: @escaping ([String]) -> Void
    ) {
        queue.async { [weak self] in
            guard let self else { return }
            self.stopSamplingLocked()
            guard pid > 0 else { return }

            let token = UUID()
            self.sessionToken = token
            self.startedAt = self.nowProvider()
            self.completedDumpTags.removeAll()
            self.accumulatedSpeakers.removeAll()
            self.accumulatedLower.removeAll()
            self.lastPublishedTitle = nil

            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(
                deadline: .now() + self.initialDelay,
                repeating: self.repeatInterval,
                leeway: .milliseconds(250)
            )
            timer.setEventHandler { [weak self] in
                self?.sampleOnceLocked(
                    token: token,
                    recordingId: recordingId,
                    pid: pid,
                    diagnosticsRoot: diagnosticsRoot,
                    writeDiagnostics: writeDiagnostics,
                    onTitle: onTitle,
                    onSpeakers: onSpeakers
                )
            }
            self.timer = timer
            timer.activate()
        }
    }

    func stopSampling() {
        queue.async { [weak self] in
            self?.stopSamplingLocked()
        }
    }

    private func stopSamplingLocked() {
        sessionToken = nil
        timer?.cancel()
        timer = nil
        startedAt = nil
        completedDumpTags.removeAll()
    }

    private func sampleOnceLocked(
        token: UUID,
        recordingId: String,
        pid: Int32,
        diagnosticsRoot: URL,
        writeDiagnostics: Bool,
        onTitle: ((String) -> Void)?,
        onSpeakers: @escaping ([String]) -> Void
    ) {
        guard sessionToken == token else { return }

        if !processAliveCheck(pid) {
            stopSamplingLocked()
            return
        }

        let elapsed = max(0, nowProvider().timeIntervalSince(startedAt ?? nowProvider()))
        if elapsed > Self.defaultMaxSamplingDuration + 10 {
            stopSamplingLocked()
            return
        }

        let result = reader(pid, 2.0)
        guard sessionToken == token else { return }

        let postElapsed = max(0, nowProvider().timeIntervalSince(startedAt ?? nowProvider()))
        if writeDiagnostics, let dump = result.rawDump, !dump.isEmpty {
            for checkpoint in Self.dumpCheckpoints where !completedDumpTags.contains(checkpoint.tag) && postElapsed >= checkpoint.delaySeconds {
                completedDumpTags.insert(checkpoint.tag)
                writeDiagnosticDump(
                    dump,
                    recordingId: recordingId,
                    tag: checkpoint.tag,
                    diagnosticsRoot: diagnosticsRoot
                )
            }
        }
        if postElapsed >= Self.defaultMaxSamplingDuration {
            stopSamplingLocked()
        }

        if let title = result.title?.trimmingCharacters(in: .whitespacesAndNewlines),
           !ZoomNameFilter.isGenericMeetingTitle(title),
           title != lastPublishedTitle {
            lastPublishedTitle = title
            if let onTitle {
                DispatchQueue.main.async {
                    onTitle(title)
                }
            }
        }

        var addedAny = false
        for name in result.names {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let key = trimmed.lowercased()
            if accumulatedLower.insert(key).inserted {
                accumulatedSpeakers.append(trimmed)
                addedAny = true
            }
        }

        if addedAny {
            let snapshot = accumulatedSpeakers
            DispatchQueue.main.async {
                onSpeakers(snapshot)
            }
        }
    }

    private func writeDiagnosticDump(
        _ dump: String,
        recordingId: String,
        tag: String,
        diagnosticsRoot: URL
    ) {
        let safeID = recordingId.components(separatedBy: CharacterSet(charactersIn: "/\\:")).joined(separator: "_")
        guard !safeID.isEmpty else { return }
        let fileURL = diagnosticsRoot.appendingPathComponent("\(safeID)-zoom-ax-\(tag).txt")
        do {
            try FileManager.default.createDirectory(at: diagnosticsRoot, withIntermediateDirectories: true)
            let capped = dump.utf8.count > Self.maxDumpBytes
                ? String(dump.prefix(Self.maxDumpBytes)) + "\n... [truncated]\n"
                : dump
            try capped.write(to: fileURL, atomically: true, encoding: .utf8)
        } catch {
            log.warning("Failed to write Zoom AX diagnostic dump \(fileURL.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - Bounded, Privacy-Filtered Zoom AX Reader

    static func readZoomSpeakers(pid: Int32, budgetSeconds: TimeInterval = 2.0) -> ZoomReadResult {
        guard pid > 0, AXIsProcessTrusted() else {
            return ([], nil, nil)
        }

        let effectiveBudget = min(max(budgetSeconds, 0.1), 2.0)
        let deadline = Date().addingTimeInterval(effectiveBudget)

        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 1.0)

        let allWindows = copyElementArray(app, kAXWindowsAttribute)
        guard !allWindows.isEmpty else {
            return ([], nil, nil)
        }

        var explicitMeetingWindows: [(element: AXUIElement, title: String)] = []
        var fallbackCallWindows: [(element: AXUIElement, title: String)] = []

        for window in allWindows.prefix(16) {
            if Date() >= deadline { break }
            guard let rawTitle = copyString(window, kAXTitleAttribute) else { continue }
            let title = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            guard ZoomNameFilter.isZoomMeetingWindow(title: title) else { continue }
            if ZoomNameFilter.isExplicitZoomMeetingWindow(title: title) {
                explicitMeetingWindows.append((window, title))
            } else {
                fallbackCallWindows.append((window, title))
            }
        }

        let targetWindows = explicitMeetingWindows.isEmpty ? fallbackCallWindows : explicitMeetingWindows
        guard !targetWindows.isEmpty else {
            return ([], nil, nil)
        }

        let bestTitle = targetWindows
            .map(\.title)
            .first(where: { !$0.lowercased().hasPrefix("participants") }) ?? targetWindows.first?.title

        var visited = 0
        var collectedNodes: [ZoomAXNode] = []
        var dumpLines: [String] = [
            "# Zoom AX Snapshot (pid=\(pid), windows=\(targetWindows.count))",
        ]
        var dumpBytes = dumpLines[0].utf8.count

        func appendDump(_ line: String) {
            let lineBytes = line.utf8.count + 1
            guard dumpBytes + lineBytes <= maxDumpBytes else { return }
            dumpLines.append(line)
            dumpBytes += lineBytes
        }

        func walk(_ element: AXUIElement, depth: Int, inParticipantContainer: Bool) {
            guard visited < maxNodes, depth <= maxDepth, Date() < deadline else { return }
            visited += 1

            let role = copyString(element, kAXRoleAttribute)
            let subrole = copyString(element, kAXSubroleAttribute)
            let title = copyString(element, kAXTitleAttribute)
            let desc = copyString(element, kAXDescriptionAttribute)
            let identifier = copyString(element, "AXIdentifier")

            if ZoomNameFilter.shouldPruneAXElement(
                role: role,
                subrole: subrole,
                title: title,
                description: desc,
                identifier: identifier
            ) {
                return
            }

            let isStaticText = role == "AXStaticText"
            let valueText = isStaticText ? copyString(element, kAXValueAttribute) : nil

            let listMeta = "\(identifier ?? "") \(title ?? "") \(desc ?? "")".lowercased()
            let isParticipantList = (role == "AXOutline" || role == "AXTable" || role == "AXList") && (
                listMeta.contains("participant")
                    || listMeta.contains("attendee")
                    || listMeta.contains("roster")
                    || listMeta.contains("people")
            )
            let nextInParticipant = inParticipantContainer || isParticipantList

            // Dump bounded privacy-safe node summary.
            let indent = String(repeating: "  ", count: min(depth, 10))
            var parts: [String] = ["\(indent)[\(depth)] \(role ?? "Unknown")"]
            if let subrole, !subrole.isEmpty { parts.append("sub=\(truncateForDump(subrole))") }
            if let identifier, !identifier.isEmpty { parts.append("id=\(truncateForDump(identifier))") }
            if let title, !title.isEmpty { parts.append("title=\"\(truncateForDump(title))\"") }
            if let desc, !desc.isEmpty { parts.append("desc=\"\(truncateForDump(desc))\"") }
            if let valueText, !valueText.isEmpty { parts.append("val=\"\(truncateForDump(valueText))\"") }
            if parts.count > 1 || depth <= 2 {
                appendDump(parts.joined(separator: " "))
            }

            collectedNodes.append(ZoomAXNode(
                role: role,
                subrole: subrole,
                title: title,
                description: desc,
                value: valueText,
                identifier: identifier,
                depth: depth,
                inParticipantContainer: nextInParticipant
            ))

            let children = copyElementArray(element, kAXChildrenAttribute)
            for child in children {
                if visited >= maxNodes || Date() >= deadline { break }
                walk(child, depth: depth + 1, inParticipantContainer: nextInParticipant)
            }
        }

        for (window, windowTitle) in targetWindows {
            if visited >= maxNodes || Date() >= deadline { break }
            appendDump("\n## Window: \(truncateForDump(windowTitle))")
            let isParticipantsWindow = windowTitle.lowercased().hasPrefix("participants")
            walk(window, depth: 0, inParticipantContainer: isParticipantsWindow)
        }

        if visited >= maxNodes {
            appendDump("\n# Stopped at node limit (\(maxNodes))")
        } else if Date() >= deadline {
            appendDump("\n# Stopped at time budget (\(effectiveBudget)s)")
        }

        let extracted = ZoomNameFilter.extractFromNodes(collectedNodes, fallbackTitle: bestTitle)
        let rawDump = dumpLines.joined(separator: "\n") + "\n"
        return (extracted.names, extracted.title, rawDump)
    }

    // MARK: - Safe AX Helpers (Zero Force Casts, Zero Force Unwraps)

    private static func copyAttribute(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        guard error == .success else { return nil }
        return value
    }

    private static func copyString(_ element: AXUIElement, _ attribute: String) -> String? {
        guard let raw = copyAttribute(element, attribute) else { return nil }
        return raw as? String
    }

    private static func copyElementArray(_ element: AXUIElement, _ attribute: String) -> [AXUIElement] {
        guard let raw = copyAttribute(element, attribute),
              CFGetTypeID(raw) == CFArrayGetTypeID() else {
            return []
        }
        let cfArray = unsafeBitCast(raw, to: CFArray.self)
        let count = CFArrayGetCount(cfArray)
        guard count > 0 else { return [] }

        var elements: [AXUIElement] = []
        elements.reserveCapacity(min(count, maxNodes))
        let axTypeID = AXUIElementGetTypeID()
        for index in 0 ..< count {
            guard let ptr = CFArrayGetValueAtIndex(cfArray, index) else { continue }
            let item = Unmanaged<AnyObject>.fromOpaque(ptr).takeUnretainedValue()
            if CFGetTypeID(item) == axTypeID {
                elements.append(unsafeBitCast(item, to: AXUIElement.self))
            }
        }
        return elements
    }

    private static func truncateForDump(_ value: String) -> String {
        let singleLine = value
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if singleLine.count <= 80 { return singleLine }
        return String(singleLine.prefix(80)) + "…"
    }

    private static func isProcessAlive(_ pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        if kill(pid, 0) == 0 { return true }
        return errno == EPERM
    }
}
