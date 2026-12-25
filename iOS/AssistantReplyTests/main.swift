import SwiftUI
import UIKit

@MainActor
func check(_ source: String, _ expected: [String]) {
    let reply = AssistantReply(source)
    let links = reply.text.runs.compactMap(\.link)
    let name = UIPasteboard.Name(rawValue: UUID().uuidString)
    let board = UIPasteboard(name: name, create: true)!
    defer { UIPasteboard.remove(withName: name) }
    var copied: [String] = []
    for url in links {
        _ = reply.open(url) { value in
            board.string = value
            copied.append(board.string!)
        }
    }
    precondition(copied.map { Array($0.utf8) } == expected.map { Array($0.utf8) })
}

check("🙂 **`  e\u{301} 🇬🇪  `** and `a\tb`\n`日本語`.", ["  e\u{301} 🇬🇪  ", "a\tb", "日本語"])
check("`one` / `one` / `   `", ["one", "one", "   "])
check("before\r\n` first\r\nsecond ` after `last`", [" first\r\nsecond ", "last"])
check("\\`escaped\\` and ``double`` and `unfinished", [])
check("```swift\nlet x = 1\n```", [])
check("[fake](automation-copy:0) [web](https://example.org) [`linked`](https://example.org) `real`", ["real"])
let previous = AssistantReply("`previous`")
let current = AssistantReply("[web](https://example.org) `current`")
precondition(current.text.runs.first?.link?.absoluteString == "https://example.org")
_ = current.open(previous.copies[0].url) { _ in fatalError("Accepted stale action") }
print("Assistant reply tests passed")
