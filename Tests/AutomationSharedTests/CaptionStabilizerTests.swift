import XCTest
@testable import AutomationShared

final class CaptionStabilizerTests: XCTestCase {
    func testScenario3And4HaveNoEarlyPrefixRewritesOrSilenceFlicker() {
        XCTAssertEqual(scenario3Partials.count, 25)
        XCTAssertEqual(scenario4Partials.count, 45)
        for (partials, silenceStart) in [(scenario3Partials, 22), (scenario4Partials, 35)] {
            var stabilizer = CaptionStabilizer()
            let displays = partials.map { stabilizer.update($0) }
            XCTAssertEqual(earlyPrefixRewriteCount(displays), 0)
            let silence = displays[silenceStart...]
            XCTAssertEqual(Set(silence).count, 1)
            XCTAssertTrue(zip(silence, silence.dropFirst()).allSatisfy { $0 == $1 })
        }
    }

    func testOscillatingEarlyPunctuationDoesNotStallWordsOrSpelling() {
        var stabilizer = CaptionStabilizer()
        XCTAssertEqual(stabilizer.update("keeps firing during."), "keeps firing during.")
        XCTAssertEqual(stabilizer.update("keeps firing during..."), "keeps firing during.")
        XCTAssertEqual(stabilizer.update("keeps firing during. Also"), "keeps firing during. Also")
        XCTAssertEqual(stabilizer.update("keeps firing during... Also check"), "keeps firing during. Also check")
        XCTAssertEqual(stabilizer.update("keeps firing during. Also check whether"), "keeps firing during. Also check whether")
    }

    func testTailPunctuationFlickerAndSolidRefresh() {
        var tail = CaptionStabilizer()
        XCTAssertEqual(tail.update("at the end."), "at the end.")
        XCTAssertEqual(tail.update("at the end"), "at the end.")
        XCTAssertEqual(tail.update("at the end."), "at the end.")
        XCTAssertEqual(tail.update("at the end"), "at the end.")

        var solid = CaptionStabilizer()
        XCTAssertEqual(solid.update("mostly solid."), "mostly solid.")
        XCTAssertEqual(solid.update("mostly solid, except"), "mostly solid, except")
    }

    func testLastWordGrowthRewriteConfirmationAndRetraction() {
        var growth = CaptionStabilizer()
        XCTAssertEqual(growth.update("looks most"), "looks most")
        XCTAssertEqual(growth.update("looks mostly"), "looks mostly")

        var rewrite = CaptionStabilizer()
        XCTAssertEqual(rewrite.update("The server can"), "The server can")
        XCTAssertEqual(rewrite.update("The server config"), "The server can")
        XCTAssertEqual(rewrite.update("The server config"), "The server config")

        var retract = CaptionStabilizer()
        XCTAssertEqual(retract.update("one two three four"), "one two three four")
        XCTAssertEqual(retract.update("one two"), "one two three four")
        XCTAssertEqual(retract.update("one two"), "one two")
    }

    func testTechnicalTokensAreNotEqualAfterStripping() {
        XCTAssertNotEqual(CaptionStabilizer.normalize("-5"), CaptionStabilizer.normalize("5"))
        XCTAssertNotEqual(CaptionStabilizer.normalize("--force"), CaptionStabilizer.normalize("force"))
        XCTAssertNotEqual(CaptionStabilizer.normalize("C#"), CaptionStabilizer.normalize("C"))
        XCTAssertEqual(CaptionStabilizer.normalize("..."), "...")
        XCTAssertEqual(CaptionStabilizer.normalize("during..."), "during")
        XCTAssertEqual(CaptionStabilizer.normalize("during."), "during")

        var minus = CaptionStabilizer()
        XCTAssertEqual(minus.update("use -5"), "use -5")
        XCTAssertEqual(minus.update("use 5"), "use -5")
        XCTAssertEqual(minus.update("use 5"), "use 5")

        var flag = CaptionStabilizer()
        XCTAssertEqual(flag.update("pass --force"), "pass --force")
        XCTAssertEqual(flag.update("pass force"), "pass --force")
        XCTAssertEqual(flag.update("pass force"), "pass force")

        var sharp = CaptionStabilizer()
        XCTAssertEqual(sharp.update("note C#"), "note C#")
        XCTAssertEqual(sharp.update("note C"), "note C#")
        XCTAssertEqual(sharp.update("note C"), "note C")
    }

    func testRussianPunctuationMatchesEnglishRules() {
        var stabilizer = CaptionStabilizer()
        XCTAssertEqual(stabilizer.update("Привет, мир."), "Привет, мир.")
        XCTAssertEqual(stabilizer.update("Привет, мир"), "Привет, мир.")
        XCTAssertEqual(stabilizer.update("Привет, мир."), "Привет, мир.")
        XCTAssertEqual(stabilizer.update("Привет, мир, как"), "Привет, мир, как")
        XCTAssertEqual(CaptionStabilizer.normalize("Мир..."), "мир")
    }

    func testResetClearsShownTextAndEmptyPartialHolds() {
        var stabilizer = CaptionStabilizer()
        XCTAssertEqual(stabilizer.update("hello world"), "hello world")
        XCTAssertEqual(stabilizer.update("  \n"), "hello world")
        stabilizer.reset()
        XCTAssertEqual(stabilizer.update(""), "")
        XCTAssertEqual(stabilizer.update("bye"), "bye")
        stabilizer.reset()
        XCTAssertEqual(stabilizer.update("fresh start"), "fresh start")
    }

    private func earlyPrefixRewriteCount(_ displays: [String]) -> Int {
        zip(displays, displays.dropFirst()).reduce(0) { count, pair in
            let old = pair.0.split(whereSeparator: \.isWhitespace).map(String.init)
            let new = pair.1.split(whereSeparator: \.isWhitespace).map(String.init)
            let limit = min(old.count, new.count) - 3
            guard limit > 0 else { return count }
            return (0..<limit).contains(where: { old[$0] != new[$0] }) ? count + 1 : count
        }
    }

    private let scenario3Partials: [String] = [
        "The",
        "The server",
        "The server can",
        "The server config looks",
        "The server config looks most",
        "The server config looks mostly",
        "The server config looks mostly solid.",
        "The server config looks mostly solid.",
        "The server config looks mostly solid except",
        "The server config looks mostly solid, except the",
        "The server config looks mostly solid, except the retry",
        "The server config looks mostly solid, except the retry loop",
        "The server config looks mostly solid, except the retry loop keeps",
        "The server config looks mostly solid, except the retry loop keeps firing",
        "The server config looks mostly solid, except the retry loop keeps firing during",
        "The server config looks mostly solid, except the retry loop keeps firing during Also",
        "The server config looks mostly solid, except the retry loop keeps firing during Also check",
        "The server config looks mostly solid, except the retry loop keeps firing during. Also check whether the",
        "The server config looks mostly solid, except the retry loop keeps firing during Also check whether the blue",
        "The server config looks mostly solid, except the retry loop keeps firing during. Also check whether the blue highlight",
        "The server config looks mostly solid, except the retry loop keeps firing during Also check whether the blue highlight jumps",
        "The server config looks mostly solid, except the retry loop keeps firing during Also check whether the blue highlight jumps around.",
        "The server config looks mostly solid, except the retry loop keeps firing during Also check whether the blue highlight jumps around at the",
        "The server config looks mostly solid, except the retry loop keeps firing during... Also check whether the blue highlight jumps",
        "The server config looks mostly solid, except the retry loop keeps firing during Also check whether the blue highlight jumps around",
    ]

    private let scenario4Partials: [String] = [
        "The",
        "The server",
        "The server can",
        "The server config looks",
        "The server config looks most",
        "The server config looks mostly",
        "The server config looks mostly solid.",
        "The server config looks mostly solid.",
        "The server config looks mostly solid, exce",
        "The server config looks mostly solid, except the",
        "The server config looks mostly solid, except the retry",
        "The server config looks mostly solid, except the retry loop",
        "The server config looks mostly solid, except the retry loop keeps",
        "The server config looks mostly solid, except the retry loop keeps firing",
        "The server config looks mostly solid, except the retry loop keeps firing during",
        "The server config looks mostly solid, except the retry loop keeps firing during",
        "The server config looks mostly solid, except the retry loop keeps firing during",
        "The server config looks mostly solid, except the retry loop keeps firing during",
        "The server config looks mostly solid, except the retry loop keeps firing during",
        "The server config looks mostly solid, except the retry loop keeps firing during",
        "The server config looks mostly solid, except the retry loop keeps firing during",
        "The server config looks mostly solid, except the retry loop keeps firing during",
        "The server config looks mostly solid, except the retry loop keeps firing during",
        "The server config looks mostly solid, except the retry loop keeps firing during",
        "The server config looks mostly solid, except the retry loop keeps firing during",
        "The server config looks mostly solid, except the retry loop keeps firing during",
        "The server config looks mostly solid, except the retry loop keeps firing during... Also",
        "The server config looks mostly solid, except the retry loop keeps firing during... Also check",
        "The server config looks mostly solid, except the retry loop keeps firing during... Also check whether the",
        "The server config looks mostly solid, except the retry loop keeps firing during Also check whether the blue",
        "The server config looks mostly solid, except the retry loop keeps firing during... Also check whether the blue highlight",
        "The server config looks mostly solid, except the retry loop keeps firing during... Also check whether the blue highlight jumps",
        "The server config looks mostly solid, except the retry loop keeps firing during Also check whether the blue highlight jumps around",
        "The server config looks mostly solid, except the retry loop keeps firing during... Also check whether the blue highlight jumps",
        "The server config looks mostly solid, except the retry loop keeps firing during... Also check whether the blue highlight jumps around at the end.",
        "The server config looks mostly solid, except the retry loop keeps firing during... Also check whether the blue highlight jumps around at the end",
        "The server config looks mostly solid, except the retry loop keeps firing during... Also check whether the blue highlight jumps around at the end.",
        "The server config looks mostly solid, except the retry loop keeps firing during Also check whether the blue highlight jumps around",
        "The server config looks mostly solid, except the retry loop keeps firing during... Also check whether the blue highlight jumps",
        "The server config looks mostly solid, except the retry loop keeps firing during... Also check whether the blue highlight jumps around at the end.",
        "The server config looks mostly solid, except the retry loop keeps firing during... Also check whether the blue highlight jumps around at the end.",
        "The server config looks mostly solid, except the retry loop keeps firing during Also check whether the blue highlight jumps around",
        "The server config looks mostly solid, except the retry loop keeps firing during... Also check whether the blue highlight jumps",
        "The server config looks mostly solid, except the retry loop keeps firing during... Also check whether the blue highlight jumps around at the end.",
        "The server config looks mostly solid, except the retry loop keeps firing during... Also check whether the blue highlight jumps around at the end.",
    ]
}
