import XCTest
@testable import AutomationMobileCore

final class VoiceGuideTests: XCTestCase {
    func testTemporaryRoutesRecognizeLegacyPhrasesInBothLanguages() throws {
        let entries = VoiceCommand.guide.flatMap(\.entries)
        for (route, english, russian) in [
            (AudioRoutePreference.phone, "default to phone", "по умолчанию телефон"),
            (.airpods, "default to airpods", "по умолчанию airpods"),
            (.car, "default to car audio", "по умолчанию машина"),
        ] {
            let entry = try XCTUnwrap(entries.first { $0.command == .output(route) })
            XCTAssertTrue(entry.effect.contains("Temporarily"))
            for alias in [english, russian] {
                XCTAssertEqual(VoiceCommand.parse(alias), .output(route))
                XCTAssertFalse(entries.contains { $0.phrases.contains(alias) })
            }
        }
    }

    func testGuideMatchesRecognizer() {
        let bots = ["chief", "therapy"].map {
            BotProfile(id: $0, name: $0.capitalized, threadId: "", environmentId: "",
                       voiceId: "", accentHex: "", turnPolicy: .patient, pinned: false)
        }
        let examples = VoiceCommand.examples(bots: bots)
        XCTAssertEqual(examples.map(\.command), [.speed(12), .agent("chief"), .agent("therapy")])
        XCTAssertNil(VoiceCommand.parse("set reply length to 80"))
        XCTAssertNil(VoiceCommand.parse("длина ответа 80"))
        let fixed = VoiceCommand.guide.flatMap(\.entries)
        let labels = VoiceCommand.guide.map(\.title) + (fixed + examples).map(\.effect)
            + TurnEndRules.guide.map(\.effect)
        for label in labels {
            XCTAssertNil(label.range(of: "[А-Яа-яЁё]", options: .regularExpression), label)
        }
        XCTAssertEqual(VoiceCommand.parse("What can I say?"), .help)
        XCTAssertEqual(VoiceCommand.parse("Что я могу сказать?"), .help)
        for command in [VoiceCommand.discardDictation, .sendAndStop, .stopAfterReply, .previous, .replay] {
            XCTAssertTrue(fixed.contains { $0.command == command })
        }
        for entry in fixed + examples {
            XCTAssertTrue(entry.phrases.contains { $0.first?.isASCII == true })
            XCTAssertTrue(entry.phrases.contains { $0.first?.isASCII == false })
            for phrase in entry.phrases {
                XCTAssertEqual(VoiceCommand.parse(phrase, bots: bots), entry.command, phrase)
            }
        }
    }
}
