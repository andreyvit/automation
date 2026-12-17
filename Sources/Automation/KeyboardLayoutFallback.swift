import Foundation

/// Retypes text on the other keyboard layout: US QWERTY ↔ Russian ЙЦУКЕН (the "Russian – PC" layout).
///
/// Rescues a query typed with the wrong layout active: `ghbdtn` → `привет`, `руддщ` → `hello`.
/// Every key maps to what the same physical key types on the other layout, punctuation included.
enum KeyboardLayoutFallback {
    // The two strings list the same keys in the same order.
    private static let english =
        "`qwertyuiop[]asdfghjkl;'zxcvbnm,./" + "~QWERTYUIOP{}ASDFGHJKL:\"ZXCVBNM<>?" + "@#$^&|"
    private static let russian =
        "ёйцукенгшщзхъфывапролджэячсмитьбю." + "ЁЙЦУКЕНГШЩЗХЪФЫВАПРОЛДЖЭЯЧСМИТЬБЮ," + "\"№;:?/"

    private static let englishToRussian = Dictionary(uniqueKeysWithValues: zip(english, russian))
    private static let russianToEnglish = Dictionary(uniqueKeysWithValues: zip(russian, english))

    /// Returns `text` as typed on the other layout, or nil when there is nothing useful to try.
    ///
    /// The letters decide the direction: Latin letters only → Russian, Russian letters only → English.
    /// Text with both scripts, or with no letters at all, returns nil: several punctuation marks exist
    /// on both layouts on different keys, so they have no meaning without letters around them.
    static func translate(_ text: String) -> String? {
        let hasLatin = text.contains { $0.isASCII && $0.isLetter }
        let hasRussian = text.contains { $0.isLetter && russianToEnglish[$0] != nil }
        switch (hasLatin, hasRussian) {
        case (true, false): return String(text.map { englishToRussian[$0] ?? $0 })
        case (false, true): return String(text.map { russianToEnglish[$0] ?? $0 })
        default: return nil
        }
    }
}
