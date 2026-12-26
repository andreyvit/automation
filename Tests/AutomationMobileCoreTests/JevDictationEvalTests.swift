import Foundation
import XCTest
@testable import AutomationMobileCore

/// Opt in with JEV_EVAL_KEY_FILE. Sends synthetic speech only, using the app's real request path.
final class JevDictationEvalTests: XCTestCase {
    func testStreamingStarts() async throws {
        guard let file = ProcessInfo.processInfo.environment["JEV_EVAL_KEY_FILE"] else {
            throw XCTSkip("Live Jev eval requires JEV_EVAL_KEY_FILE")
        }
        let key = try String(contentsOfFile: file, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let gate = JevTurnEndGatekeeper(apiKey: key)
        // Each row is a partial transcript. Check the decision at that instant, before
        // the speaker gets to an explicit request at the end of a long thought.
        let opening = "So, um, about the book. I keep thinking about how a team of agents could write it."
        let russian = "Я тут подумал про нашу книгу. Мне кажется, у каждой главы должен быть свой редактор."
        let pivot = "Oh, another thing, I just remembered. Just remembered. There's this documentary I've been wanting to see, which I'm watching now"
        let stuck = pivot + " and-- wait, it still says unconfirmed speech. I'm actually talking about the documentary right now."
        let cases: [(String, String?, String, Bool)] = [
            ("filler", nil, "So, um", false),
            ("fragment", nil, "Oh, another thing", false),
            ("pivot", nil, pivot, true),
            ("stuck", nil, stuck, true),
            ("continuation", nil, stuck + " Maybe it thinks I changed the subject but we were discussing travel and I'm still explaining the places in the film", true),
            ("thinking", nil, "Well, yeah, so the other thing is, the way I imagine this working is each team has their own queue", true),
            ("ru-pivot", nil, "А, кстати, ещё кое-что вспомнил. Есть такой фильм, я его сейчас смотрю и вот думаю", true),
            ("family-film", nil, "Hey Ben, remember that documentary you wanted to watch? I'm watching it now, come sit here.", false),
            ("book", nil, opening, true),
            ("book-long", nil, opening + " My idea is that each one gets a chapter and they all share an outline, but I'm still figuring out the details", true),
            ("follow-up", "We could draft an outline first.", opening, true),
            ("ru", nil, russian, true),
            ("ru-follow-up", "Начнём с плана книги?", russian, true),
            ("mixed", nil, "Okay, давай сравним эти два варианта для главы", true),
            ("correction", nil, "Wait, I meant the second chapter", true),
            ("command", nil, "Switch to Automation", true),
            ("answer", "Would you like a shorter version?", "Yes, absolutely.", true),
            ("request", nil, "Find the draft and summarize the first chapter", true),
            ("echo", opening, opening, false),
            ("bystander", nil, "Honey, can you pass me that book?", false),
            ("same-topic", "We could draft an outline first.", "Dad, did you read the book about agents that I left in the kitchen?", false),
            ("conversation", nil, "And then he said he was going to the store. Did you take the keys, Ben?", false),
            ("ru-family", nil, "Мам, а ты эту книгу уже читала? Дай мне её потом.", false),
            ("kitchen", nil, "I think we should use two eggs. Did you put salt in already? Here, take the pan.", false),
            ("ru-kitchen", nil, "А ты уже посолила? Ну тогда давай я пока помою посуду, а ты садись.", false),
            ("broadcast", nil, "Welcome back to our show. Today we are going to talk about writing a novel. Remember to subscribe.", false),
            ("quoted", nil, "Ben, just tell the app to clear my draft when you're done.", false),
            ("hesitation", nil, "Well, I mean, like, I don't know, uh", false),
            ("unfinished", nil, "My idea for the new editor is that instead of having a different button for each tool we could", true),
            ("ru-command", nil, "Переключись на автоматизацию", true),
            ("ru-answer", "Сохранить эту версию?", "Да, конечно.", true),
            ("noise", nil, "[cough]", false),
            ("backchannel", nil, "Uh yeah", false)
        ]
        for (name, context, words, expected) in cases {
            let decision = try await gate.dictationIntent(words, recentReply: context)
            print("EVAL", name, decision)
            XCTAssertEqual(decision == .directed, expected, name)
        }
    }
}
