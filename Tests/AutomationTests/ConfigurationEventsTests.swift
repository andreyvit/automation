import XCTest
@testable import Automation

final class ConfigurationEventsTests: XCTestCase {
    @MainActor
    func testLiveConfigAndKeyChanges() async throws {
        let fm = FileManager.default
        let parent = fm.temporaryDirectory.appending(path: UUID().uuidString)
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: parent) }
        let root = parent.appending(path: ".secrets")
        let snippets = root.appending(path: "Automation/Snippets")
        let file = snippets.appending(path: "Coding.json")
        let key = root.appending(path: "Function.key")
        let keys = VoiceKeys()
        let initial = expectation(description: "Missing folder")
        let created = expectation(description: "Late configuration")
        let edited = expectation(description: "Atomic replacement")
        let removed = expectation(description: "Function key removed")
        var phase = 0
        let events = ConfigurationEvents(root: root) { changed, checkKey in
            if checkKey { keys.refresh(key: key) }
            let value = try? String(contentsOf: file, encoding: .utf8)
            switch phase {
            case 0 where changed && checkKey && !keys.available: initial.fulfill()
            case 1 where keys.available && value == "1": created.fulfill()
            case 2 where changed && value == "2": edited.fulfill()
            case 3 where checkKey && !keys.available: removed.fulfill()
            default: return
            }
            phase += 1
        }
        defer { withExtendedLifetime(events) {} }
        events.start()
        await fulfillment(of: [initial], timeout: 2)
        try fm.createDirectory(at: snippets, withIntermediateDirectories: true)
        try Data("fixture".utf8).write(to: key)
        try Data("1".utf8).write(to: file)
        await fulfillment(of: [created], timeout: 3)
        try Data("2".utf8).write(to: file, options: .atomic)
        await fulfillment(of: [edited], timeout: 3)
        try fm.removeItem(at: key)
        await fulfillment(of: [removed], timeout: 3)
    }
}
