import Foundation
import Security

/// Wire-compatible notes encoding for Apple Reminders tags (`[#tag]`) and subtasks (`---SUBTASKS---`).
///
/// Matches `mcp-server-apple-events`'s `tagUtils.js` and `subtaskUtils.js` so existing reminders
/// keep working seamlessly across hosts and tools.
struct ReminderSubtask: Equatable, Codable, Sendable {
    var id: String
    var title: String
    var isCompleted: Bool
}

struct ReminderSubtaskProgress: Equatable, Codable, Sendable {
    var completed: Int
    var total: Int
    var percentage: Int
}

enum ReminderNotesFormat {
    static let subtasksStartMarker = "---SUBTASKS---"
    static let subtasksEndMarker = "---END SUBTASKS---"

    // MARK: - Tags

    private static let tagRegex = try! NSRegularExpression(
        pattern: #"(?:^|(?<=\s))(?:\[#([a-zA-Z0-9_-]+)\]|#([a-zA-Z0-9_-]+))(?=$|(?=\s|[.,;:!?\)\]]))"#,
        options: []
    )

    static func normalizeTag(_ tag: String) -> String {
        tag.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"^\[?#?"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\]$"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"[^a-zA-Z0-9_-]"#, with: "", options: .regularExpression)
    }

    static func normalizeTags(_ tags: [String]) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        for raw in tags {
            let normalized = normalizeTag(raw)
            guard !normalized.isEmpty else { continue }
            let key = normalized.lowercased()
            if seen.insert(key).inserted {
                result.append(normalized)
            }
        }
        return result
    }

    static func extractTags(from notes: String?) -> [String] {
        guard let notes, !notes.isEmpty else { return [] }
        let cleanNotes = stripSubtasks(from: notes)
        let range = NSRange(cleanNotes.startIndex..<cleanNotes.endIndex, in: cleanNotes)
        let matches = tagRegex.matches(in: cleanNotes, range: range)
        var seen: Set<String> = []
        var result: [String] = []
        for match in matches {
            let captureRange = match.range(at: 1).location != NSNotFound ? match.range(at: 1) : match.range(at: 2)
            guard let swiftRange = Range(captureRange, in: cleanNotes) else { continue }
            let tag = String(cleanNotes[swiftRange])
            if seen.insert(tag.lowercased()).inserted {
                result.append(tag)
            }
        }
        return result
    }

    static func hasAllTags(_ reminderTags: [String]?, required: [String]) -> Bool {
        guard !required.isEmpty else { return true }
        guard let reminderTags, !reminderTags.isEmpty else { return false }
        let existing = Set(reminderTags.map { $0.lowercased() })
        return required.allSatisfy { raw in
            let normalized = normalizeTag(raw).lowercased()
            return normalized.isEmpty || existing.contains(normalized)
        }
    }

    static func stripTags(from notes: String?) -> String {
        guard let notes, !notes.isEmpty else { return "" }
        let range = NSRange(notes.startIndex..<notes.endIndex, in: notes)
        let stripped = tagRegex.stringByReplacingMatches(in: notes, range: range, withTemplate: "")
        return stripped
            .replacingOccurrences(of: #"[ \t]{2,}"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func combineTags(_ tags: [String]?, with notes: String?) -> String {
        let normalized = normalizeTags(tags ?? [])
        let trimmedNotes = notes?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !normalized.isEmpty else { return trimmedNotes }
        let tagLine = normalized.map { "[#\($0)]" }.joined(separator: " ")
        if trimmedNotes.isEmpty { return tagLine }
        return "\(tagLine)\n\(trimmedNotes)"
    }

    static func addTags(_ newTags: [String], to notes: String?) -> String {
        let existing = extractTags(from: notes)
        let clean = stripTags(from: notes)
        let merged = normalizeTags(existing + newTags)
        return combineTags(merged, with: clean)
    }

    static func removeTags(_ toRemove: [String], from notes: String?) -> String {
        let removeSet = Set(normalizeTags(toRemove).map { $0.lowercased() })
        let remaining = extractTags(from: notes).filter { !removeSet.contains($0.lowercased()) }
        let clean = stripTags(from: notes)
        return combineTags(remaining, with: clean)
    }

    // MARK: - Subtasks

    private static let subtaskLineRegex = try! NSRegularExpression(
        pattern: #"^\[([xX ])\]\s+([a-f0-9]{8})\s+(.+)$"#,
        options: []
    )

    static func generateSubtaskID() -> String {
        var bytes = [UInt8](repeating: 0, count: 4)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    static func createSubtasks(from titles: [String]) -> [ReminderSubtask] {
        titles.compactMap { raw in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return ReminderSubtask(id: generateSubtaskID(), title: trimmed, isCompleted: false)
        }
    }

    static func parseSubtasks(from notes: String?) -> [ReminderSubtask] {
        guard let notes, !notes.isEmpty else { return [] }
        guard let startRange = notes.range(of: subtasksStartMarker),
              let endRange = notes.range(of: subtasksEndMarker, range: startRange.upperBound..<notes.endIndex)
        else { return [] }

        let block = notes[startRange.upperBound..<endRange.lowerBound]
        var subtasks: [ReminderSubtask] = []
        for rawLine in block.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            let nsRange = NSRange(line.startIndex..<line.endIndex, in: line)
            guard let match = subtaskLineRegex.firstMatch(in: line, range: nsRange),
                  let checkRange = Range(match.range(at: 1), in: line),
                  let idRange = Range(match.range(at: 2), in: line),
                  let titleRange = Range(match.range(at: 3), in: line)
            else { continue }
            let check = String(line[checkRange])
            let id = String(line[idRange])
            let title = String(line[titleRange]).trimmingCharacters(in: .whitespaces)
            subtasks.append(ReminderSubtask(id: id, title: title, isCompleted: check.lowercased() == "x"))
        }
        return subtasks
    }

    static func formatSubtasks(_ subtasks: [ReminderSubtask]) -> String {
        guard !subtasks.isEmpty else { return "" }
        let lines = subtasks.map { st in
            "[\(st.isCompleted ? "x" : " ")] \(st.id) \(st.title)"
        }
        return ([subtasksStartMarker] + lines + [subtasksEndMarker]).joined(separator: "\n")
    }

    static func stripSubtasks(from notes: String?) -> String {
        guard let notes, !notes.isEmpty else { return "" }
        guard let startRange = notes.range(of: subtasksStartMarker),
              let endRange = notes.range(of: subtasksEndMarker, range: startRange.upperBound..<notes.endIndex)
        else {
            return notes.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let before = String(notes[..<startRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        let after = String(notes[endRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        if !before.isEmpty && !after.isEmpty {
            return "\(before)\n\n\(after)"
        }
        return before.isEmpty ? after : before
    }

    static func combineSubtasks(_ subtasks: [ReminderSubtask], with notes: String?) -> String {
        let cleanNotes = stripSubtasks(from: notes)
        let block = formatSubtasks(subtasks)
        if block.isEmpty { return cleanNotes }
        if cleanNotes.isEmpty { return block }
        return "\(cleanNotes)\n\n\(block)"
    }

    static func progress(for subtasks: [ReminderSubtask]) -> ReminderSubtaskProgress {
        let total = subtasks.count
        let completed = subtasks.filter(\.isCompleted).count
        let percentage = total > 0 ? Int((Double(completed) / Double(total) * 100.0).rounded()) : 0
        return ReminderSubtaskProgress(completed: completed, total: total, percentage: percentage)
    }

    static func addSubtask(title: String, to notes: String?) -> (notes: String, subtask: ReminderSubtask) {
        var existing = parseSubtasks(from: notes)
        let subtask = ReminderSubtask(id: generateSubtaskID(), title: title.trimmingCharacters(in: .whitespacesAndNewlines), isCompleted: false)
        existing.append(subtask)
        return (combineSubtasks(existing, with: notes), subtask)
    }

    static func updateSubtask(id: String, title: String?, isCompleted: Bool?, in notes: String?) throws -> (notes: String, subtask: ReminderSubtask) {
        var existing = parseSubtasks(from: notes)
        guard let idx = existing.firstIndex(where: { $0.id == id }) else {
            throw NSError(domain: "ReminderNotesFormat", code: 1, userInfo: [NSLocalizedDescriptionKey: "Subtask with ID \"\(id)\" not found"])
        }
        if let title {
            existing[idx].title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let isCompleted {
            existing[idx].isCompleted = isCompleted
        }
        return (combineSubtasks(existing, with: notes), existing[idx])
    }

    static func removeSubtask(id: String, from notes: String?) throws -> String {
        var existing = parseSubtasks(from: notes)
        let beforeCount = existing.count
        existing.removeAll { $0.id == id }
        guard existing.count < beforeCount else {
            throw NSError(domain: "ReminderNotesFormat", code: 1, userInfo: [NSLocalizedDescriptionKey: "Subtask with ID \"\(id)\" not found"])
        }
        return combineSubtasks(existing, with: notes)
    }

    static func toggleSubtask(id: String, in notes: String?) throws -> (notes: String, subtask: ReminderSubtask) {
        var existing = parseSubtasks(from: notes)
        guard let idx = existing.firstIndex(where: { $0.id == id }) else {
            throw NSError(domain: "ReminderNotesFormat", code: 1, userInfo: [NSLocalizedDescriptionKey: "Subtask with ID \"\(id)\" not found"])
        }
        existing[idx].isCompleted.toggle()
        return (combineSubtasks(existing, with: notes), existing[idx])
    }

    static func reorderSubtasks(order: [String], in notes: String?) throws -> String {
        let existing = parseSubtasks(from: notes)
        let byId = Dictionary(uniqueKeysWithValues: existing.map { ($0.id, $0) })
        var seen: Set<String> = []
        var reordered: [ReminderSubtask] = []
        for id in order {
            guard let item = byId[id] else {
                throw NSError(domain: "ReminderNotesFormat", code: 1, userInfo: [NSLocalizedDescriptionKey: "Subtask with ID \"\(id)\" not found"])
            }
            if seen.insert(id).inserted {
                reordered.append(item)
            }
        }
        // Keep any remaining subtasks not explicitly listed at the end in original order.
        for item in existing where !seen.contains(item.id) {
            reordered.append(item)
        }
        return combineSubtasks(reordered, with: notes)
    }

    /// Rebuilds reminder notes on update while preserving existing tags and subtasks unless replaced.
    static func rebuildNotesForUpdate(
        currentNotes: String?,
        newNote: String?,
        tags: [String]?,
        addTags: [String]?,
        removeTags: [String]?
    ) -> String {
        let existingNotes = currentNotes ?? ""
        let existingSubtasks = parseSubtasks(from: existingNotes)
        let notesWithoutSubtasks = stripSubtasks(from: existingNotes)
        var notesWithTags = notesWithoutSubtasks

        if let addTags, !addTags.isEmpty {
            notesWithTags = Self.addTags(addTags, to: notesWithTags)
        }
        if let removeTags, !removeTags.isEmpty {
            notesWithTags = Self.removeTags(removeTags, from: notesWithTags)
        }
        if let tags {
            let baseNote = newNote != nil
                ? stripSubtasks(from: stripTags(from: newNote))
                : stripTags(from: notesWithoutSubtasks)
            notesWithTags = combineTags(tags, with: baseNote)
        } else if let newNote {
            let cleanNewNote = stripSubtasks(from: stripTags(from: newNote))
            let tagsFromExisting = extractTags(from: notesWithTags)
            notesWithTags = combineTags(tagsFromExisting, with: cleanNewNote)
        }

        return combineSubtasks(existingSubtasks, with: notesWithTags)
    }
}
