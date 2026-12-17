import CryptoKit
import Foundation

enum ClipboardLimits {
    /// Largest clip the history keeps: 128 KiB of UTF-8. Bigger copies are skipped.
    static let maxClipBytes = 128 * 1024

    /// A list row never needs more than this much of a clip.
    static let previewMaxCharacters = 600
    static let previewMaxLines = 6
}

/// One distinct text in the clipboard history, without its full body.
///
/// Copying the same text again does not create a second clip: the existing clip moves to the top
/// and takes the new copy's time and source app.
struct ClipboardClipSummary: Identifiable, Hashable, Sendable {
    /// Sequence number of the clip's latest copy. Bigger means more recent.
    /// Changes when the clip is copied again, so use `contentHash` to refer to a clip over time.
    let id: Int64
    /// SHA-256 of the exact UTF-8 bytes. Stable for the life of the clip.
    let contentHash: Data
    /// Start of the text for list rows: leading blank lines dropped, line breaks normalized to `\n`,
    /// at most `previewMaxLines` lines and `previewMaxCharacters` characters.
    let preview: String
    let byteCount: Int
    let lineCount: Int
    let endsWithNewline: Bool
    let firstCopiedAtMs: Int64
    let lastCopiedAtMs: Int64
    let sourceBundleID: String?
    let sourceAppName: String?
}

/// A clip together with its full text.
typealias ClipboardClip = (summary: ClipboardClipSummary, body: String)

struct ClipboardSearchResult: Sendable {
    /// Matches of the query as typed, newest first, followed by matches found only through the
    /// other keyboard layout, newest first.
    let items: [ClipboardClipSummary]
    /// True when `items` contains clips that match only `translatedQuery`.
    let usedLayoutFallback: Bool
    /// The query retyped on the other keyboard layout (`ghbdtn` → `привет`), when it has one.
    let translatedQuery: String?
}

enum ClipboardCaptureResult: Equatable, Sendable {
    case stored(ClipboardClipSummary)
    case skippedTooLarge(byteCount: Int)
    case skippedEmpty
}

// MARK: - Values derived from clip text

extension ClipboardClipSummary {
    static func contentHash(of text: String) -> Data {
        Data(SHA256.hash(data: Data(text.utf8)))
    }

    static func preview(of text: String) -> String {
        guard let firstInk = text.firstIndex(where: { !$0.isWhitespace }) else { return "" }
        // Start at the beginning of the first non-blank line, so that line keeps its indentation.
        let start = text[..<firstInk].lastIndex(where: \.isNewline).map(text.index(after:)) ?? text.startIndex
        var rest = text[start...]
        var lines: [Substring] = []
        var budget = ClipboardLimits.previewMaxCharacters
        while lines.count < ClipboardLimits.previewMaxLines, budget > 0, !rest.isEmpty {
            let window = rest.prefix(budget)
            guard let lineBreak = window.firstIndex(where: \.isNewline) else {
                lines.append(window)
                break
            }
            let line = rest[..<lineBreak]
            lines.append(line)
            budget -= line.count + 1
            rest = rest[rest.index(after: lineBreak)...]
        }
        while let last = lines.last, last.allSatisfy(\.isWhitespace) {
            lines.removeLast()
        }
        return lines.joined(separator: "\n")
    }

    /// Counts lines the way an editor does: `"a\nb"` and `"a\nb\n"` both have 2 lines.
    /// `\n`, `\r\n` and a lone `\r` each end a line.
    static func lineCount(of text: String) -> Int {
        var lineBreaks = 0
        var previous: UInt8 = 0
        for byte in text.utf8 {
            if byte == UInt8(ascii: "\r") || (byte == UInt8(ascii: "\n") && previous != UInt8(ascii: "\r")) {
                lineBreaks += 1
            }
            previous = byte
        }
        return endsWithNewline(text) ? max(lineBreaks, 1) : lineBreaks + 1
    }

    static func endsWithNewline(_ text: String) -> Bool {
        text.utf8.last == UInt8(ascii: "\n") || text.utf8.last == UInt8(ascii: "\r")
    }
}
