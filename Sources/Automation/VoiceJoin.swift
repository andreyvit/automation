import Foundation

/// Only adjust the join. Keep dictation history and the rest of the utterance verbatim.
struct VoiceJoin {
    var space = false
    var continuation = false
    private static let sentenceEnds = ".!?…"
    private static let closers = "”’»\")]}"

    init(before: String = "") {
        guard let last = before.last, !last.isNewline else { return }
        let prefix = before.reversed().drop(while: {
            (!$0.isNewline && $0.isWhitespace) || Self.closers.contains($0)
        })
        guard let prior = prefix.first else { return }
        space = last.isLetter || last.isNumber || Self.sentenceEnds.contains(last)
            || Self.closers.contains(last) || ",:;".contains(last)
        continuation = prior.isLetter || prior.isNumber || ",;:—".contains(prior)
    }

    func apply(_ speech: String, protected: Set<String> = []) -> String {
        guard let first = speech.first, !first.isWhitespace else { return speech }
        let separator = space && (first.isLetter || first.isNumber || "“«(\"".contains(first)) ? " " : ""
        guard continuation, first.isUppercase else { return separator + speech }
        let word = speech.prefix { $0.isLetter || $0.isNumber }
        // Restrict lowercasing to ordinary sentence starters. Unknown names,
        // identifiers, acronyms, and English I / I'm / I'd keep their spelling.
        guard !word.dropFirst().contains(where: { $0.isUppercase || $0.isNumber }),
              Self.starters.contains(word.lowercased()), !protected.contains(word.lowercased()) else {
            return separator + speech
        }
        return separator + first.lowercased() + speech.dropFirst()
    }

    private static let starters = Set("""
    a an the this that these those some any all my your his her its our their it you he she we they
    me us them there here what when who where how why which if because while as so or and but then
    can could would should will do does did have has had is are was were be been being to from with
    for on in at by about into out of up over after before now just also only still really already
    actually maybe probably very please let make get add change use try see go check look think want
    need know say find fix send keep take start stop run build update move remove continue write
    another more less no yes not like something everything one two three right next well even
    я ты он она мы вы они это и а но или то что чтобы как когда где почему если потому мне
    в на с за из по для к у о от до уже ещё еще сейчас просто можно надо нужно да нет давай
    давайте пожалуйста потом будет было есть хочу очень тоже только думаю сделать проверить
    """.split(whereSeparator: { $0.isWhitespace }).map(String.init))
}
