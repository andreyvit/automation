import AppKit

/// How a list row shows a clip. Rows always use one calm UI font; only the shape changes.
enum ClipboardRowContent: Equatable {
    /// A single-line URL: dimmed host, then the path and query in normal ink.
    case url(host: String, pathAndQuery: String)
    /// A single long run of text without spaces (a token, hash or path), middle-truncated.
    case token(String)
    /// Anything else, soft-wrapped up to three lines.
    case text(String)
}

/// Text for the preview pane, capped so a huge clip never stalls layout.
struct ClipboardBoundedText: Equatable {
    let text: String
    let totalLines: Int
    let shownLines: Int
    /// True when `text` is only the start of the clip.
    let isTruncated: Bool
}

/// Pure formatting for the Clipboard list and preview pane. No AppKit state, so tests can pin it down.
enum ClipboardRowFormatting {
    static let previewMaxLines = 200
    /// Even within 200 lines, one 128 KiB line would make SwiftUI wrap for a long time.
    static let previewMaxCharacters = 20_000
    static let tokenMaxCharacters = 120

    // MARK: URLs

    /// Splits a single-line http(s) URL into its host (with port) and everything after it.
    /// Drops the scheme. Returns nil for anything that is not exactly one URL.
    static func splitURL(_ text: String) -> (host: String, pathAndQuery: String)? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(where: { $0.isWhitespace }) else { return nil }
        let lower = trimmed.lowercased()
        let scheme: String
        if lower.hasPrefix("https://") { scheme = "https://" }
        else if lower.hasPrefix("http://") { scheme = "http://" }
        else { return nil }
        guard let components = URLComponents(string: trimmed), let host = components.host, !host.isEmpty else {
            return nil
        }
        let rest = trimmed.dropFirst(scheme.count)
        let end = rest.firstIndex { "/?#".contains($0) } ?? rest.endIndex
        var authority = String(rest[..<end])
        // Keep credentials out of the calm row; the preview pane still shows the full text.
        if let at = authority.lastIndex(of: "@") { authority = String(authority[authority.index(after: at)...]) }
        guard !authority.isEmpty else { return nil }
        var path = String(rest[end...])
        if path == "/" { path = "" }
        return (authority, path)
    }

    // MARK: Truncation

    /// Cuts the middle out of `text` so it fits `maxChars` characters, keeping at least 6 at each end.
    static func middleTruncate(_ text: String, maxChars: Int) -> String {
        let keepEach = 6
        guard text.count > max(maxChars, keepEach * 2 + 1) else { return text }
        let budget = max(maxChars - 1, keepEach * 2)
        let head = max((budget + 1) / 2, keepEach)
        let tail = max(budget - head, keepEach)
        return String(text.prefix(head)) + "…" + String(text.suffix(tail))
    }

    // MARK: Rows

    static func rowContent(for clip: ClipboardClipSummary) -> ClipboardRowContent {
        rowContent(preview: clip.preview, byteCount: clip.byteCount)
    }

    static func rowContent(preview: String, byteCount: Int) -> ClipboardRowContent {
        let trimmed = preview.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.contains(where: \.isNewline) {
            if let url = splitURL(trimmed) { return .url(host: url.host, pathAndQuery: url.pathAndQuery) }
            // The stored preview stops at 600 characters. Middle-truncating a cut token would show a fake end.
            let complete = trimmed.utf8.count + 4 >= byteCount
            if complete, trimmed.count > 32, !trimmed.contains(where: \.isWhitespace) {
                return .token(middleTruncate(trimmed, maxChars: tokenMaxCharacters))
            }
        }
        return .text(preview.replacingOccurrences(of: "\t", with: "  "))
    }

    // MARK: Time

    /// `now`, `2m`, `1h`, `Yesterday`, `Dec 14`, `Dec 14, 2025`.
    static func relativeTime(ms: Int64, now: Date, calendar: Calendar = .current) -> String {
        relativeTime(Date(timeIntervalSince1970: TimeInterval(ms) / 1000), now: now, calendar: calendar)
    }

    static func relativeTime(_ date: Date, now: Date, calendar: Calendar = .current) -> String {
        let seconds = now.timeIntervalSince(date)
        if seconds < 60 { return "now" }
        if seconds < 3600 { return "\(Int(seconds / 60))m" }
        if calendar.isDate(date, inSameDayAs: now) { return "\(Int(seconds / 3600))h" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) {
            return "Yesterday"
        }
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = Locale(identifier: "en_US_POSIX")
        let sameYear = calendar.component(.year, from: date) == calendar.component(.year, from: now)
        formatter.dateFormat = sameYear ? "MMM d" : "MMM d, yyyy"
        return formatter.string(from: date)
    }

    /// `Today 14:32`, `Yesterday 09:05`, `Dec 14, 14:32`. For the preview's metadata strip.
    static func absoluteTime(ms: Int64, now: Date, calendar: Calendar = .current) -> String {
        let date = Date(timeIntervalSince1970: TimeInterval(ms) / 1000)
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm"
        let time = formatter.string(from: date)
        if calendar.isDate(date, inSameDayAs: now) { return "Today \(time)" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) {
            return "Yesterday \(time)"
        }
        let sameYear = calendar.component(.year, from: date) == calendar.component(.year, from: now)
        formatter.dateFormat = sameYear ? "MMM d, HH:mm" : "MMM d, yyyy, HH:mm"
        return formatter.string(from: date)
    }

    // MARK: Preview

    /// Caps the preview at `maxLines` lines and `maxCharacters` characters.
    /// `\r\n` counts as one line break, like `ClipboardClipSummary.lineCount`.
    static func boundedPreviewText(_ text: String, maxLines: Int = previewMaxLines,
                                   maxCharacters: Int = previewMaxCharacters) -> ClipboardBoundedText {
        let total = ClipboardClipSummary.lineCount(of: text)
        var breaks = 0
        var characters = 0
        var cut: String.Index?
        var index = text.startIndex
        while index < text.endIndex {
            if characters == maxCharacters { cut = index; break }
            let character = text[index]
            if character.isNewline {
                breaks += 1
                if breaks == maxLines { cut = index; break }
            }
            characters += 1
            index = text.index(after: index)
        }
        guard let cut else {
            return ClipboardBoundedText(text: text, totalLines: total, shownLines: total, isTruncated: false)
        }
        let shown = String(text[..<cut])
        let shownLines = ClipboardClipSummary.lineCount(of: shown)
        let rest = text[cut...]
        // Only a trailing line break left over: nothing is actually hidden.
        if rest.allSatisfy(\.isNewline) && rest.count <= 1 {
            return ClipboardBoundedText(text: text, totalLines: total, shownLines: total, isTruncated: false)
        }
        return ClipboardBoundedText(text: shown, totalLines: total, shownLines: shownLines, isTruncated: true)
    }

    static func truncationNote(_ bounded: ClipboardBoundedText) -> String? {
        guard bounded.isTruncated else { return nil }
        if bounded.shownLines < bounded.totalLines {
            return "Showing first \(bounded.shownLines.formatted()) of \(bounded.totalLines.formatted()) lines · full text pastes intact"
        }
        return "Showing the first \(bounded.text.count.formatted()) characters · full text pastes intact"
    }

    // MARK: Fonts

    private static let shellCommands: Set<String> = [
        "git", "cd", "ls", "sudo", "brew", "npm", "npx", "pnpm", "yarn", "swift", "go", "cargo", "curl", "wget",
        "ssh", "scp", "rsync", "docker", "kubectl", "make", "python", "python3", "pip", "node", "cat", "grep",
        "rg", "echo", "export", "open", "mkdir", "rm", "cp", "mv", "chmod", "chown", "tail", "head", "sed",
        "awk", "find", "xargs", "defaults", "launchctl", "codesign", "xcodebuild", "gh", "jq", "psql", "sqlite3",
    ]
    private static let sqlStarts = ["select ", "insert ", "update ", "delete ", "create ", "alter ", "drop ", "with "]
    private static let codeMarkers = ["=>", "->", "::", "!=", "==", "&&", "||", "func ", "def ", "return ",
                                      "const ", "let ", "var ", "import ", "#include", "</", "/>", "();", "{}"]

    /// True for URLs, code, SQL, JSON, shell, paths and tokens; false for prose in any language.
    /// Looks only at the first few thousand characters.
    static func prefersMonospace(_ text: String) -> Bool {
        let sample = String(text.prefix(4000))
        let trimmed = sample.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if splitURL(trimmed) != nil { return true }
        let lower = trimmed.lowercased()

        if !trimmed.contains(where: \.isWhitespace) {
            // One word. Long runs, paths and anything with code punctuation are tokens.
            if trimmed.count >= 16 { return true }
            return trimmed.contains { "/\\_=:{}[]<>$#@|`~".contains($0) }
                || (trimmed.contains(where: \.isNumber) && trimmed.contains(where: \.isLetter) && trimmed.count >= 8)
        }

        if let first = trimmed.first, let last = trimmed.last,
           (first == "{" && last == "}") || (first == "[" && last == "]") { return true }
        if ["/", "~/", "./", "../", "$ ", "#!", "% "].contains(where: { trimmed.hasPrefix($0) }) { return true }
        if sqlStarts.contains(where: { lower.hasPrefix($0) }),
           [" from ", " into ", " set ", " table ", " as "].contains(where: lower.contains) { return true }
        if let word = lower.split(whereSeparator: { $0.isWhitespace }).first, shellCommands.contains(String(word)) {
            return true
        }

        let lines = trimmed.split(whereSeparator: \.isNewline)
        let codeLines = lines.filter { line in
            let body = line.trimmingCharacters(in: .whitespaces)
            return body.hasSuffix(";") || body.hasSuffix("{") || body.hasSuffix("}") || body.hasSuffix(")")
                || codeMarkers.contains(where: body.contains)
        }
        if lines.count >= 2 && Double(codeLines.count) / Double(lines.count) >= 0.4 { return true }
        let indented = lines.dropFirst().filter { $0.hasPrefix("    ") || $0.hasPrefix("\t") }
        if lines.count >= 3 && Double(indented.count) / Double(lines.count) >= 0.4 { return true }

        let symbols = trimmed.filter { "{}()[];=<>|&$`\\".contains($0) }.count
        return Double(symbols) / Double(trimmed.count) > 0.06
    }

    // MARK: Paste All

    /// Joins clips for Paste All with one line break between them, never doubling one a clip already ends with.
    static func joinForPasteAll(_ bodies: [String]) -> String {
        var result = ""
        for body in bodies {
            if !result.isEmpty && !ClipboardClipSummary.endsWithNewline(result) { result += "\n" }
            result += body
        }
        return result
    }
}

// MARK: - Selection

/// Which Clipboard rows are selected. Rows are newest first, so a bigger index is an older clip.
struct ClipboardSelection: Equatable {
    private(set) var cursor = 0
    private(set) var anchor: Int?
    /// Paste the range newest → oldest instead of the default oldest → newest.
    private(set) var reversed = false

    /// The Shift-selected range, when it holds more than one row.
    var range: ClosedRange<Int>? {
        guard let anchor, anchor != cursor else { return nil }
        return min(anchor, cursor)...max(anchor, cursor)
    }

    var isMulti: Bool { range != nil }
    var count: Int { range?.count ?? 1 }

    mutating func move(by delta: Int, extend: Bool, itemCount: Int) {
        guard itemCount > 0 else { self = ClipboardSelection(); return }
        if extend {
            if anchor == nil { anchor = cursor }
        } else {
            anchor = nil
            reversed = false
        }
        cursor = min(max(cursor + delta, 0), itemCount - 1)
    }

    mutating func select(_ index: Int) {
        cursor = max(index, 0)
        anchor = nil
        reversed = false
    }

    /// Shift-click: grow the range from the current anchor (or cursor) to `index`.
    mutating func extend(to index: Int) {
        if anchor == nil { anchor = cursor }
        cursor = max(index, 0)
    }

    mutating func toggleReverse() {
        guard isMulti else { return }
        reversed.toggle()
    }

    mutating func clamp(itemCount: Int) {
        guard itemCount > 0 else { self = ClipboardSelection(); return }
        cursor = min(cursor, itemCount - 1)
        if let anchor { self.anchor = min(anchor, itemCount - 1) }
    }

    /// Row indices in paste order. Without a range, just the cursor.
    var stackOrder: [Int] {
        guard let range else { return [cursor] }
        return reversed ? Array(range) : Array(range.reversed())
    }

    /// Stack from here: every row from the cursor up to the newest, oldest first.
    var prefixOrder: [Int] { Array((0...cursor).reversed()) }

    /// 1-based paste position for the mint order chip, only inside a Shift-selected range.
    func order(of index: Int) -> Int? {
        guard isMulti, let position = stackOrder.firstIndex(of: index) else { return nil }
        return position + 1
    }
}

/// Double-press ⌃⌫ within 2 seconds to delete a clip for good.
struct ClipboardDeleteArm: Equatable {
    static let window: TimeInterval = 2
    private(set) var contentHash: Data?
    private(set) var armedAt: Date?

    func isArmed(_ hash: Data, now: Date) -> Bool {
        guard contentHash == hash, let armedAt else { return false }
        return now.timeIntervalSince(armedAt) < Self.window
    }

    /// Returns true when this press confirms the delete. A first press, or one after the window, only arms.
    mutating func press(_ hash: Data, now: Date) -> Bool {
        if isArmed(hash, now: now) {
            self = ClipboardDeleteArm()
            return true
        }
        contentHash = hash
        armedAt = now
        return false
    }

    mutating func disarm() { self = ClipboardDeleteArm() }
}

// MARK: - Keys

/// Keys the unified window sends to the Clipboard before the search field sees them.
enum ClipboardKeyCommand: Equatable {
    case up, down, extendUp, extendDown
    /// ↩: paste the row, or start a stack from a Shift range.
    case paste
    /// ⌘↩: stack from this row up to the newest.
    case stackFromHere
    /// ⌘⇧↩ or ⌥↩: paste every stacked clip at once, joined by line breaks.
    case pasteAll
    /// Tab: flip the stack order of a Shift range.
    case reverse
    /// ⌃⌫: arm, then confirm, a permanent delete.
    case delete
    case close
    /// ⌘C: copy the selected clip when the search field has no selection.
    case copy

    static func from(keyCode: UInt16, flags: NSEvent.ModifierFlags) -> ClipboardKeyCommand? {
        // Arrow keys carry .function and .numericPad; Caps Lock must not change anything.
        let mods = flags.intersection([.command, .option, .control, .shift])
        let isReturn = keyCode == 36 || keyCode == 76
        switch keyCode {
        case 126 where mods.isEmpty: return .up
        case 125 where mods.isEmpty: return .down
        case 126 where mods == .shift: return .extendUp
        case 125 where mods == .shift: return .extendDown
        case 48 where mods.isEmpty: return .reverse
        case 51 where mods == .control: return .delete
        case 53 where mods.isEmpty: return .close
        case 8 where mods == .command: return .copy
        default: break
        }
        guard isReturn else { return nil }
        if mods.isEmpty { return .paste }
        if mods == .command { return .stackFromHere }
        if mods == [.command, .shift] || mods == .option { return .pasteAll }
        return nil
    }
}
