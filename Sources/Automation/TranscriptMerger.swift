import Foundation

enum TranscriptMerger {
    struct Utterance: Equatable {
        let start: Double
        let speaker: String
        var text: String
    }

    static func merge(mic: ScribeBatchResponse?, remote: ScribeBatchResponse?) -> [Utterance] {
        // Both files already include silence from recording start. Stable sort keeps mic first on ties.
        let local = utterances(mic, remote: false)
        let others = utterances(remote, remote: true)
        return (local + others).sorted { $0.start < $1.start }
    }

    private static func utterances(_ response: ScribeBatchResponse?, remote: Bool) -> [Utterance] {
        guard let response else { return [] }
        var result: [Utterance] = []
        var names: [String: String] = [:]
        var previousEnd = 0.0
        for word in response.words where word.type == "word" {
            let text = word.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let first = text.first else { continue }
            var speaker = "Andrey"
            if remote {
                let id = word.speakerId ?? ""
                speaker = names[id] ?? "Remote \(names.count + 1)"
                names[id] = speaker
            }
            let start = word.start ?? previousEnd
            if result.last?.speaker != speaker || start - previousEnd > 1.5 {
                result.append(Utterance(start: start, speaker: speaker, text: text))
            } else {
                let separator = ".,!?;:…)]".contains(first) ? "" : " "
                result[result.count - 1].text += separator + text
            }
            previousEnd = word.end ?? start
        }
        let text = response.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if result.isEmpty && !text.isEmpty {
            result.append(Utterance(start: 0, speaker: remote ? "Remote 1" : "Andrey", text: text))
        }
        return result
    }

    static func localDate(_ date: Date, includeTime: Bool = false) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = includeTime ? "yyyy-MM-dd HH:mm:ss" : "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    private static func timestamp(_ seconds: Double) -> String {
        let n = Int(max(0, seconds))
        if n >= 3600 { return String(format: "%02d:%02d:%02d", n / 3600, n / 60 % 60, n % 60) }
        return String(format: "%02d:%02d", n / 60, n % 60)
    }

    static func markdown(folder: URL, metadata: MeetingMetadata, audioFiles: [URL],
                         mic: ScribeBatchResponse?, remote: ScribeBatchResponse?) -> String {
        var lines = [
            "Started: \(localDate(metadata.startedAt, includeTime: true))",
            "Duration: \(metadata.durationSeconds.map(timestamp) ?? "Unknown")",
            "App: \(metadata.appName ?? "Unknown")"
        ]
        if let title = metadata.meetingTitle, !title.isEmpty { lines.append("Title: \(title)") }
        if !metadata.speakers.isEmpty { lines.append("Participants: " + metadata.speakers.joined(separator: ", ")) }
        lines.append("Audio: " + audioFiles.map(\.path).joined(separator: ", "))
        lines.append("Metadata: " + folder.appendingPathComponent("metadata.json").path)
        let header = "Recording: \(folder.lastPathComponent)\n\n" + lines.joined(separator: "  \n")
        let body = merge(mic: mic, remote: remote).map { "[\(timestamp($0.start))] **\($0.speaker):** \($0.text)" }
        return header + "\n\n" + body.joined(separator: "\n\n") + "\n"
    }
}
