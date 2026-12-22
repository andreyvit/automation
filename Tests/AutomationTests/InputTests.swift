import XCTest
@testable import Automation

final class InputTests: XCTestCase {
    func testBindings() throws {
        XCTAssertEqual(Keyboard.commands.count, 16)
        for (code, name) in Keyboard.commands {
            XCTAssertEqual(Keyboard.command(code, [.maskControl, .maskAlphaShift]), name)
            XCTAssertNil(Keyboard.command(code, [.maskControl, .maskCommand]))
            XCTAssertNil(Keyboard.command(code, []))
            _ = try T3Command(name)
        }
        XCTAssertEqual(Keyboard.command(5, [.maskControl, .maskShift]), "grok-alt")
        XCTAssertNil(Keyboard.command(1, [.maskControl, .maskShift]))
    }

    func testDeckActions() {
        let expected = ["astra", "opus", "neon", "sol", "fable", "grok"]
        for (index, name) in expected.enumerated() {
            XCTAssertEqual(Action(.key(index)), .t3(name))
        }
        XCTAssertNil(Action(.key(6)))
        XCTAssertEqual(Action(.volumePress), .media(.play))
        XCTAssertEqual(Action(.volume(1)), .media(.louder))
        XCTAssertEqual(Action(.volume(-1)), .media(.quieter))
        XCTAssertEqual(Action(.speedPress), .t3("toggle"))
        XCTAssertEqual(Action(.effortPress), .t3("medium"))
        XCTAssertEqual(Action(.effort(-1)), .t3("less"))
        XCTAssertEqual(Action(.speed(1)), .t3("faster"))
        XCTAssertEqual(Action(.small(1)), .media(.mute))
    }
}
