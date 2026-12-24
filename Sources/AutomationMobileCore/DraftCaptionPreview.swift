import AutomationShared
import Foundation

/// Display only. A recognition event, not a view refresh, confirms a rewrite.
struct DraftCaptionPreview: Sendable {
    private var stabilizer = CaptionStabilizer()
    private var latest: String?
    private var shown = ""

    mutating func update(_ rawPartial: String) {
        latest = rawPartial.trimmingCharacters(in: .whitespacesAndNewlines)
        shown = stabilizer.update(rawPartial)
    }

    mutating func reset() {
        self = Self()
    }

    func display(_ draft: DraftBuffer) -> String {
        guard !draft.provisionalText.isEmpty, !shown.isEmpty, draft.provisionalText == latest else { return draft.fullText }
        return (draft.committedSegments + [shown]).joined(separator: " ")
    }
}
