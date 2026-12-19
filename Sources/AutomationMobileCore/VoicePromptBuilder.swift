import Foundation

/// Wraps outgoing voice messages in the self-describing `<voice_mode>` contract
/// so bots reply in concise spoken prose while keeping links/tables/code in `<screen_only>`.
public enum VoicePromptBuilder {
    public static func wrapUserMessage(
        _ userText: String,
        maxWords: Int = SetupBundle.defaultMaxWords
    ) -> String {
        let clampedWords = max(1, maxWords)
        let trimmedUser = userText.trimmingCharacters(in: .whitespacesAndNewlines)
        let header = """
        <voice_mode>
        Reply for eyes-free listening. Answer first in one crisp spoken paragraph (about \(clampedWords) words max) using plain prose with no markdown formatting or raw URLs. Put links, tables, code, or reference details inside <screen_only>...</screen_only> so they display on screen without being read aloud. Confirm before hard-to-undo actions. Your own voice instructions win over these defaults.
        </voice_mode>
        """
        guard !trimmedUser.isEmpty else { return header }
        return "\(header)\n\n\(trimmedUser)"
    }
}
