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

// Exercise the real SwiftUI layout near wrap boundaries and at large text sizes.
for width: CGFloat in [198, 275, 349] {
    for size: CGFloat in [24, 38] {
        let states: [DictationText.Delivery] = [.draft, .sending, .accepted, .history]
        let images = states.map { state in
            let row = DictationText(source: "Can you check the build?\nAnd the tests?", fontSize: size, delivery: state)
                .frame(width: width)
                .background(.black)
            return ImageRenderer(content: row).uiImage!
        }
        precondition(images.allSatisfy { $0.size == images[0].size })
        precondition(images[0].pngData() == images[3].pngData())
        precondition(images[0].pngData() != images[1].pngData())
        precondition(images[1].pngData() != images[2].pngData())
    }
}
print("Assistant reply and dictation tests passed")
