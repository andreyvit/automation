import Foundation

/// Selects the voice skill and supplies per-turn phone metadata.
public enum VoicePromptBuilder {
    static func mobileLink(_ value: String) -> URL? {
        guard value.utf8.count <= 4096, let url = URL(string: value, encodingInvalidCharacters: false),
              let scheme = url.scheme?.lowercased(),
              !["http", "https"].contains(scheme) || url.host?.isEmpty == false,
              url.user == nil, url.password == nil else { return nil }
        return url
    }

    public static func wrapUserMessage(
        _ userText: String,
        maxWords: Int = SetupBundle.defaultMaxWords,
        now: Date = Date(),
        timeZone: TimeZone = .current
    ) -> String {
        let clampedWords = max(1, maxWords)
        let trimmedUser = userText.trimmingCharacters(in: .whitespacesAndNewlines)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mmxxx"
        let header = """
        <mobile_voice>
        $mobile-voice-message
        \(formatter.string(from: now))
        maxWords=\(clampedWords)
        </mobile_voice>
        """
        guard !trimmedUser.isEmpty else { return header }
        return "\(header)\n\n\(trimmedUser)"
    }
}
