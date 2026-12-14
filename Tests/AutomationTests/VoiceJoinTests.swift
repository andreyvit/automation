import XCTest
@testable import Automation

final class VoiceJoinTests: XCTestCase {
    func testSentenceBoundary() {
        for prior in ["Done.", "Right?", "Great!", "He said “Hi.”", "Готово…"] {
            XCTAssertEqual(VoiceJoin(before: prior).apply("Now try."), " Now try.")
        }
        for prior in ["", "Done. ", "Draft\n  ", "(", "https://"] {
            XCTAssertEqual(VoiceJoin(before: prior).apply("Now try."), "Now try.")
        }
    }

    func testContinuation() {
        XCTAssertEqual(VoiceJoin(before: "I think").apply("That works."), " that works.")
        XCTAssertEqual(VoiceJoin(before: "I think ").apply("That works."), "that works.")
        XCTAssertEqual(VoiceJoin(before: "Похоже,").apply("Что да."), " что да.")
        XCTAssertEqual(VoiceJoin(before: "One").apply(", two."), ", two.")
        XCTAssertEqual(VoiceJoin(before: "One").apply("\nTwo."), "\nTwo.")
    }

    func testPreservesNamesAndCode() {
        let join = VoiceJoin(before: "Please ask")
        for word in ["Andrey", "I", "I'm", "API", "US", "T3", "OpenAI", "MacBook"] {
            XCTAssertEqual(join.apply(word), " " + word)
        }
        XCTAssertEqual(join.apply("Will", protected: ["will"]), " Will")
    }
}
