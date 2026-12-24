import XCTest
@testable import AutomationMobileCore

final class VoiceCommandTests: XCTestCase {
    func testDictationCommandsRequireStandalonePhrases() {
        for (phrase, command) in [
            ("Discard dictation", VoiceCommand.discardDictation), ("Отмени диктовку", .discardDictation),
            ("Send and stop listening", .sendAndStop), ("Отправь и перестань слушать", .sendAndStop),
            ("Stop after reply", .stopAfterReply), ("Остановись после ответа", .stopAfterReply)
        ] {
            XCTAssertEqual(VoiceCommand.parse(phrase + "."), command)
            for example in ["«" + phrase + "»", phrase + "?", "don't " + phrase, "не " + phrase, phrase + " tomorrow"] {
                XCTAssertNil(VoiceCommand.parse(example), example)
            }
        }
    }

    func testHelpAndDraftControls() {
        for phrase in ["What can I say?", "Voice commands.", "Что я могу сказать?", "Голосовые команды"] {
            XCTAssertEqual(VoiceCommand.parse(phrase), .help)
        }
        for phrase in ["Clear draft.", "Отмени диктовку!", "My notes. Voice command, clear draft."] {
            XCTAssertEqual(VoiceCommand.draftControl(phrase, bots: [])?.command, .discardDictation)
        }
        for phrase in ["Do not clear draft", "Clear draft?", "Say “clear draft”", "Example. Clear draft.", "не удали черновик"] {
            XCTAssertNil(VoiceCommand.draftControl(phrase, bots: []))
        }
    }

    func testShortAgentNames() {
        let bots = ["bh", "automation-mobile"].map {
            BotProfile(id: $0, name: $0, threadId: $0, environmentId: "fixture", voiceId: "voice",
                       accentHex: "#aaaaaa", turnPolicy: .brisk, pinned: false)
        }
        XCTAssertEqual(VoiceCommand.parse("Switch to Automation.", bots: bots), .agent("automation-mobile"))
        XCTAssertEqual(VoiceCommand.parse("Switch to This App", bots: bots), .agent("automation-mobile"))
        XCTAssertEqual(VoiceCommand.parse("Switch to BH Chief", bots: bots), .agent("bh"))
        XCTAssertEqual(VoiceCommand.parse("Переключись на би эйч", bots: bots), .agent("bh"))
        XCTAssertNil(VoiceCommand.parse("Switch to BH Chief", bots: []))
    }

    func testIntent() {
        for text in ["Stop listening.", "Please stop listening!", "Хватит слушать", "Перестань слушать, пожалуйста."] {
            XCTAssertEqual(VoiceCommand.parse(text), .stop)
        }
        for text in ["stop", "стоп", "stop listening?", "don't stop listening", "не прекращай слушать",
                     "«хватит слушать»", "‘stop listening’", "how do I say stop listening", "stop listening to him",
                     "добавь команду перестань слушать", "stop listening and send it"] {
            XCTAssertNil(VoiceCommand.parse(text), text)
        }
        XCTAssertEqual(VoiceCommand.parse("скорость 1,9"), .speed(19))
        XCTAssertEqual(VoiceCommand.parse("talk faster"), .faster)
        XCTAssertNil(VoiceCommand.parse("set speed to 3"))
    }
}
