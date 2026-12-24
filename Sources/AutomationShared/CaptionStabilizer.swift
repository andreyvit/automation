import Foundation

package struct CaptionStabilizer: Sendable {
    package init() {}

    private static let sentencePunctuation: Set<Character> = [".", ",", "!", "?", ";", ":", "…"]

    private var shownWords: [String] = []
    private var previousNorm: [String]? = nil

    static func normalize(_ word: String) -> String {
        var result = word.lowercased()
        let original = result
        while let last = result.last, sentencePunctuation.contains(last) {
            result.removeLast()
        }
        return result.isEmpty ? original : result
    }

    package mutating func reset() {
        shownWords = []
        previousNorm = nil
    }

    package mutating func update(_ rawPartial: String) -> String {
        let newWords = rawPartial.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
        if newWords.isEmpty {
            previousNorm = []
            return shownWords.joined(separator: " ")
        }
        let newNorm = newWords.map(Self.normalize)
        defer { previousNorm = newNorm }
        if shownWords.isEmpty {
            shownWords = newWords
            return shownWords.joined(separator: " ")
        }
        let shownNorm = shownWords.map(Self.normalize)
        if newNorm == shownNorm {
            return shownWords.joined(separator: " ")
        }
        let prefixCount = shownWords.count - 1
        if newWords.count >= shownWords.count,
           Array(newNorm.prefix(prefixCount)) == Array(shownNorm.prefix(prefixCount)) {
            if newWords.count > shownWords.count, newNorm[prefixCount] == shownNorm[prefixCount] {
                shownWords = mergePrefix(newWords, freezeCount: prefixCount, newNorm: newNorm, shownNorm: shownNorm)
                return shownWords.joined(separator: " ")
            }
            if newNorm[prefixCount].hasPrefix(shownNorm[prefixCount]), newNorm[prefixCount] != shownNorm[prefixCount] {
                shownWords = mergePrefix(newWords, freezeCount: prefixCount, newNorm: newNorm, shownNorm: shownNorm)
                return shownWords.joined(separator: " ")
            }
        }
        if newWords.count >= shownWords.count {
            if let prev = previousNorm, prev.count >= shownWords.count,
               Array(prev.prefix(shownWords.count)) == Array(newNorm.prefix(shownWords.count)) {
                shownWords = mergePrefix(newWords, freezeCount: prefixCount, newNorm: newNorm, shownNorm: shownNorm)
                return shownWords.joined(separator: " ")
            }
            return shownWords.joined(separator: " ")
        }
        if previousNorm == newNorm {
            shownWords = mergePrefix(newWords, freezeCount: min(newWords.count, prefixCount),
                                     newNorm: newNorm, shownNorm: shownNorm)
            return shownWords.joined(separator: " ")
        }
        return shownWords.joined(separator: " ")
    }

    private func mergePrefix(_ incoming: [String], freezeCount: Int, newNorm: [String], shownNorm: [String]) -> [String] {
        incoming.enumerated().map { index, word in
            if index < freezeCount, index < shownWords.count, newNorm[index] == shownNorm[index] {
                shownWords[index]
            } else {
                word
            }
        }
    }
}
