import XCTest
import SwiftUI
@testable import Automation

final class VoiceDiffTests: XCTestCase {
    func testOnlyChangedWordsAreHighlighted() {
        let original = "  See  Andrey\n at Zoo. 🙂  "
        let result = VoiceDiff.highlight(original, comparedTo: "See Andre at zoo 🙂", accent: .blue)
        XCTAssertEqual(String(result.characters), original)
        let words = result.runs.filter { $0.backgroundColor != nil }.map { String(result[$0.range].characters) }
        XCTAssertEqual(words, ["Andrey", "Zoo."])
    }

    func testPlainText() {
        for other in [nil, "a b", "a x b"] {
            XCTAssertEqual(VoiceDiff.highlight("a b", comparedTo: other, accent: .blue), AttributedString("a b"))
        }
    }
}
