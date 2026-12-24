import XCTest
@testable import Automation

final class T3Tests: XCTestCase {
    func testFavorites() throws {
        for (command, name, provider) in [
            ("astra", "GPT-6.3-Astra", "Codex"), ("sol", "GPT-6.2-Sol", "Codex"),
            ("opus", "Claude Opus 5.6", "Claude"), ("fable", "Claude Fable 5.2", "Claude"),
            ("neon", "Gemini Neon", "Antigravity"), ("neon", "Gemini 4 Neon", "Antigravity"),
            ("grok", "Grok 4.6", "Grok"),
            ("grok-alt", "Grok 4.7", "Grok"),
        ] {
            guard case .model(let model) = try T3Command(command) else { return XCTFail(command) }
            XCTAssertTrue(model.matchesTrigger(name + ", Medium · Standard"))
            XCTAssertTrue(model.matchesRow(name + " , " + provider + " Remove from favorites ⌘7"))
            XCTAssertFalse(model.matchesRow(name + ", Cursor Remove from favorites ⌘9"))
            XCTAssertFalse(model.matchesRow(name + ", " + provider + " Add to favorites ⌘1"))
            XCTAssertFalse(model.matchesRow(name + ", " + provider + " Unavailable Remove from favorites"))
        }
        guard case .model(let astra) = try T3Command("astra") else { return XCTFail() }
        XCTAssertTrue(astra.matchesRow("GPT-6.3 Astra, Codex New Remove from favorites ⌘1"))
        XCTAssertFalse(astra.matchesTrigger("GPT-6.2-Astra, Medium · Fast"))
        XCTAssertFalse(astra.matchesTrigger("Attach files or a folder"))
        XCTAssertThrowsError(try T3Command("send"))
    }

    func testEffort() throws {
        let levels = ["Low Default", "Medium", "High", "Extra High", "Max", "Ultra", "Persistent"].map(T3Command.optionName)
        for (index, command) in ["low", "medium", "high", "xhigh"].enumerated() {
            XCTAssertEqual(try T3Command.destination(command, choices: levels, current: 5), index)
        }
        for index in levels.indices {
            XCTAssertEqual(try T3Command.destination("less", choices: levels, current: index), max(index - 1, 0))
            XCTAssertEqual(try T3Command.destination("more", choices: levels, current: index), min(index + 1, 6))
        }
        let neon = ["Low", "Medium", "High", "Extra"]
        XCTAssertTrue(T3Command.Group.effort.matches("Thinking Level", options: neon))
        XCTAssertEqual(try T3Command.destination("xhigh", choices: neon, current: 2), 3)
        XCTAssertThrowsError(try T3Command.destination("low", choices: ["High", "Max"], current: 0))
    }

    func testGrokEffortDirection() throws {
        let grok = ["Extra High", "High Default", "Medium", "Low"].map(T3Command.optionName)
        for levels in [grok, Array(grok.reversed())] {
            for (index, level) in grok.enumerated() {
                let current = try XCTUnwrap(levels.firstIndex(of: level))
                let more = try T3Command.destination("more", choices: levels, current: current)
                let less = try T3Command.destination("less", choices: levels, current: current)
                XCTAssertEqual(levels[more], grok[max(0, index - 1)])
                XCTAssertEqual(levels[less], grok[min(3, index + 1)])
            }
        }
    }

    func testTriggerDetails() {
        let speed = ["Standard", "Fast", "Ultrafast"]
        let effort = ["Low", "Medium", "High", "Extra High", "Max"]
        let label = "GPT-6.3-Astra, Extra High Ultrafast · Standard"
        XCTAssertEqual(T3Command.displayedOption(.speed, trigger: label, choices: speed), 2)
        XCTAssertEqual(T3Command.displayedOption(.effort, trigger: label, choices: effort), 3)
        XCTAssertEqual(T3Command.displayedOption(.speed, trigger: "Grok 4.7 Fast, Medium", choices: speed), 0)
        XCTAssertEqual(T3Command.displayedOption(.speed, trigger: "Claude Opus 5.6, Max Fast", choices: speed), 1)
        XCTAssertNil(T3Command.displayedOption(.effort, trigger: "Claude Fable 5.2", choices: effort))
    }

    func testSpeed() throws {
        for choices in [["Standard", "Fast"], ["Standard", "Fast", "Ultrafast"]] {
            XCTAssertTrue(T3Command.Group.speed.matches("Service Tier", options: choices))
            for current in choices.indices {
                for (index, label) in choices.enumerated() {
                    XCTAssertEqual(try T3Command.destination(label.lowercased(), choices: choices, current: current), index)
                }
                XCTAssertEqual(try T3Command.destination("toggle", choices: choices, current: current),
                               current == 0 ? choices.count - 1 : 0)
                XCTAssertEqual(try T3Command.destination("slower", choices: choices, current: current), max(current - 1, 0))
                XCTAssertEqual(try T3Command.destination("faster", choices: choices, current: current),
                               min(current + 1, choices.count - 1))
            }
        }
        XCTAssertThrowsError(try T3Command.destination("ultrafast", choices: ["Standard", "Fast"], current: 1))
        XCTAssertThrowsError(try T3Command.destination("toggle", choices: [], current: 0))
    }
}
