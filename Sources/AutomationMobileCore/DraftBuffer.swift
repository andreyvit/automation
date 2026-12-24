import Foundation

/// Pure value-type conversational draft owned outside `ScribeLiveSession`.
///
/// Scribe auto-commits (~36 s) append finalized segments into `committedSegments`
/// without dispatching a turn, and Scribe disconnects preserve the accumulated draft
/// intact so reconnecting never loses spoken words.
public struct DraftBuffer: Sendable, Equatable {
    public private(set) var committedSegments: [String]
    public private(set) var provisionalText: String
    public private(set) var revision: UInt64

    public init(
        committedSegments: [String] = [],
        provisionalText: String = "",
        revision: UInt64 = 0
    ) {
        self.committedSegments = committedSegments
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        self.provisionalText = provisionalText.trimmingCharacters(in: .whitespacesAndNewlines)
        self.revision = revision
    }

    public var fullText: String {
        var parts = committedSegments
        if !provisionalText.isEmpty {
            parts.append(provisionalText)
        }
        return parts.joined(separator: " ")
    }

    public var isEmpty: Bool {
        committedSegments.isEmpty && provisionalText.isEmpty
    }

    /// Updates the in-progress provisional transcript for the current Scribe segment.
    @discardableResult
    public mutating func applyPartial(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != provisionalText else { return false }
        provisionalText = trimmed
        revision &+= 1
        return true
    }

    /// Appends a finalized Scribe segment commit and clears the current provisional text.
    /// Does NOT dispatch or clear prior segments. An empty server commit never wipes
    /// existing provisional text.
    @discardableResult
    public mutating func applyCommitted(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        committedSegments.append(trimmed)
        provisionalText = ""
        revision &+= 1
        return true
    }

    /// Promotes any active provisional text into `committedSegments` when Scribe disconnects,
    /// keeping `fullText` intact so subsequent partials on a fresh socket append instead of overwriting.
    public mutating func preserveProvisionalOnDisconnect() {
        guard !provisionalText.isEmpty else { return }
        committedSegments.append(provisionalText)
        provisionalText = ""
    }

    /// Replaces the entire draft with a single text value (for example when restoring an undone discard).
    public mutating func replace(with text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        committedSegments = trimmed.isEmpty ? [] : [trimmed]
        provisionalText = ""
        revision &+= 1
    }

    /// Clears all committed and provisional text.
    public mutating func clear() {
        guard !isEmpty else { return }
        committedSegments.removeAll(keepingCapacity: false)
        provisionalText = ""
        revision &+= 1
    }

    /// Removes only the exact prefix that was dispatched when newer speech arrived
    /// before the send ACK completed. If `revision == expectedRevision`, clears the entire draft.
    public mutating func clearDispatched(
        expectedRevision: UInt64,
        committedSegmentCount: Int,
        sentText: String
    ) {
        if revision == expectedRevision {
            clear()
            return
        }
        let currentFull = fullText
        if currentFull == sentText {
            clear()
            return
        }
        if committedSegmentCount > 0 && committedSegmentCount <= committedSegments.count {
            committedSegments.removeFirst(committedSegmentCount)
            revision &+= 1
            return
        }
        if currentFull.hasPrefix(sentText) {
            let remainder = String(currentFull.dropFirst(sentText.count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            replace(with: remainder)
        }
    }

    /// Returns a consistent snapshot of the current text and revision for send-race validation.
    public func snapshot() -> (text: String, revision: UInt64) {
        (fullText, revision)
    }
}
