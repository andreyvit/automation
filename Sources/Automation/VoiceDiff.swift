import SwiftUI

enum VoiceDiff {
    static func highlight(_ text: String, comparedTo other: String?, accent: Color) -> AttributedString {
        guard let other, text != other else { return AttributedString(text) }
        let words = text.split(whereSeparator: \.isWhitespace)
        let baseline = other.split(whereSeparator: \.isWhitespace)
        // Bound worst-case edit distance on long, unrelated recognition results.
        guard words.count <= 1500, baseline.count <= 1500 else { return AttributedString(text) }
        var output = AttributedString()
        var start = text.startIndex
        for change in words.difference(from: baseline).insertions {
            guard case let .insert(index, _, _) = change else { continue }
            let word = words[index]
            output += AttributedString(text[start..<word.startIndex])
            var highlighted = AttributedString(word)
            highlighted.backgroundColor = accent.opacity(0.20)
            output += highlighted
            start = word.endIndex
        }
        output += AttributedString(text[start...])
        return output
    }
}
