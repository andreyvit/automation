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
        now: Date = Date(),
        timeZone: TimeZone = .current
    ) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mmxxx"
        return "$mobile-voice-message \(formatter.string(from: now))\n\n\(userText)"
    }
}
