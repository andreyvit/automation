import XCTest
@testable import AutomationMobileCore

final class VoiceGuideTests: XCTestCase {
    func testGuideMatchesRecognizer() {
        let bots = ["chief", "therapy"].map {
            BotProfile(id: $0, name: $0.capitalized, threadId: "", environmentId: "",
                       voiceId: "", accentHex: "", turnPolicy: .patient, pinned: false)
        }
        let examples = VoiceCommand.examples(bots: bots)
        XCTAssertEqual(examples.map(\.command), [.speed(12), .length(80), .agent("chief"), .agent("therapy")])
        let fixed = VoiceCommand.guide.flatMap(\.entries)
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
