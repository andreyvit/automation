import XCTest
@testable import Automation

final class VoiceArchiveTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private var archive: VoiceArchive { VoiceArchive(root: root, host: "acrux") }

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: root.path) {
            try FileManager.default.removeItem(at: root)
        }
    }

    private func date(_ year: Int) -> Date {
        Calendar(identifier: .gregorian).date(from: DateComponents(year: year, month: 12, day: 14,
                                                                   hour: 11, minute: 28))!
    }

    func testPrivateAppendAndRestart() throws {
        XCTAssertNil(archive.last())
        let file = root.appending(path: "2026/acrux-20261214.txt")
        let fm = FileManager.default
        try archive.append("first", at: date(2026))
        XCTAssertEqual(try fm.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int, 0o600)
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        let raw = "  Привет!\n---\n[aside]\n🙂\n"
        try archive.append(raw, at: date(2026))
        let header = "---\n[2026-12-14 11:28 Mon]\n"
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "\(header)first\n\n\(header)\(raw)\n\n")
        XCTAssertEqual(try fm.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int, 0o600)
        XCTAssertEqual(archive.last(), raw)
        try archive.append("", at: date(2026))
        XCTAssertEqual(archive.last(), "")
    }

    func testLastAcrossYearsAndHosts() throws {
        try archive.append("old", at: date(2025))
        try VoiceArchive(root: root, host: "other").append("foreign", at: date(2027))
        XCTAssertEqual(archive.last(), "old")
        try archive.append("new", at: date(2026))
        XCTAssertEqual(archive.last(), "new")
    }

    func testBothPastesElevenImmediatelyAndStoresOnePair() throws {
        var pair = VoicePair(eleven: "First\nline")
        XCTAssertEqual(pair.insertion, "First\nline")
        XCTAssertNil(pair.entry)
        pair.function = "Other text"
        let entry = try XCTUnwrap(pair.entry)
        XCTAssertEqual(entry, "[ElevenLabs]\nFirst\nline\n\n[Function]\nOther text")
        try archive.append(entry, at: date(2026))
        XCTAssertEqual(archive.last(), "First\nline")
        XCTAssertEqual(pair.insertion, archive.last())
    }

    func testFunctionFirstAndPartialResults() throws {
        var pair = VoicePair(function: "Backup")
        XCTAssertNil(pair.insertion)
        XCTAssertNil(pair.entry)
        pair.eleven = "Preferred"
        XCTAssertEqual(pair.insertion, "Preferred")
        pair.eleven = ""
        XCTAssertEqual(pair.insertion, "Backup")
        try archive.append(XCTUnwrap(pair.entry), at: date(2026))
        XCTAssertEqual(archive.last(), "Backup")
        pair.function = ""
        XCTAssertNil(pair.entry)
        pair.eleven = "Recovered"
        try archive.append(XCTUnwrap(pair.entry), at: date(2026))
        XCTAssertEqual(archive.last(), "Recovered")
    }

    func testRecentHistory() throws {
        try archive.append("old", at: date(2025))
        try archive.append("Multiline\n\n---\nnotes", at: date(2026))
        let pair = VoicePair(eleven: "Speech", function: "Speech.")
        try archive.append(XCTUnwrap(pair.entry), at: date(2026))
        try archive.append("last", at: date(2026))
        let entries = archive.recent(limit: 100)
        XCTAssertEqual(entries.map { $0.transcripts.map(\.text) }, [["last"], ["Speech", "Speech."], ["Multiline\n\n---\nnotes"], ["old"]])
        XCTAssertEqual(entries[1].transcripts.map(\.label), ["ElevenLabs", "Function"])
        XCTAssertEqual(entries.first?.timestamp, "2026-12-14 11:28 Mon")
        XCTAssertEqual(Set(entries.map(\.id)).count, 4)
        XCTAssertEqual(archive.recent(limit: 2).map(\.id), entries.prefix(2).map(\.id))
        XCTAssertTrue(archive.recent(limit: 0).isEmpty)
    }

    func testVoiceRules() {
        for id in ["com.tinyspeck.slackmacgap", "com.apple.MobileSMS", "com.tdesktop.Telegram",
                   "com.apple.mail", "com.apple.Safari", "com.google.Chrome", "com.apple.Safari.WebApp.X"] {
            XCTAssertTrue(VoiceRules.polish(bundleID: id, name: ""), id)
        }
        for name in ["Telegram Desktop", "Slack", "Firefox", "Outlook", "Signal"] {
            XCTAssertTrue(VoiceRules.polish(bundleID: "", name: name), name)
        }
        for (id, name) in [("com.t3tools.t3code", "T3 Code (Beta)"), ("com.openai.codex", "ChatGPT"),
                           ("com.anthropic.claudefordesktop", "Claude"), ("com.anysphere.sand", "Grok Bot"),
                           ("com.heynote.app", "Heynote"), ("com.cmuxterm.app", "cmux"),
                           ("com.googlecode.iterm2", "iTerm"), ("com.apple.Terminal", "Terminal"),
                           ("", "Unknown"), ("", "Mail Assistant")] {
            XCTAssertFalse(VoiceRules.polish(bundleID: id, name: name), name)
        }
    }
}
