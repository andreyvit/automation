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
        let header = "---\n[11:28]\n"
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

    func testLegacyPair() throws {
        try archive.append("[ElevenLabs]\nFirst\nline\n\n[Function]\nOther text", at: date(2026))
        XCTAssertEqual(archive.last(), "First\nline")
    }

    func testLegacyPairPartialResults() throws {
        try archive.append("[ElevenLabs]\n\n\n[Function]\nBackup", at: date(2026))
        XCTAssertEqual(archive.last(), "Backup")
        try archive.append("[ElevenLabs]\nRecovered\n\n[Function]\n", at: date(2026))
        XCTAssertEqual(archive.last(), "Recovered")
    }

    func testRecentHistory() throws {
        try archive.append("old", at: date(2025))
        try archive.append("Multiline\n\n---\nnotes", at: date(2026))
        try archive.append("[ElevenLabs]\nSpeech\n\n[Function]\nSpeech.", at: date(2026))
        try archive.append("last", at: date(2026))
        let entries = archive.recent(limit: 100)
        XCTAssertEqual(entries.map { $0.transcripts.map(\.text) }, [["last"], ["Speech", "Speech."], ["Multiline\n\n---\nnotes"], ["old"]])
        XCTAssertEqual(entries[1].transcripts.map(\.label), ["ElevenLabs", "Function"])
        XCTAssertEqual(entries.first?.timestamp, "2026-12-14 11:28")
        XCTAssertEqual(Set(entries.map(\.id)).count, 4)
        XCTAssertEqual(archive.recent(limit: 2).map(\.id), entries.prefix(2).map(\.id))
        XCTAssertTrue(archive.recent(limit: 0).isEmpty)
    }

    func testProviderColumnsAndPrimaryRowsAcrossRestart() throws {
        try archive.append("Old unlabelled text", at: date(2026))
        try archive.append("[ElevenLabs]\nOld pair\n\n[Function]\nAlternative", at: date(2026))
        let record = VoiceRecord(
            raw: ["Zoom": "one", "ElevenLabs": "two", "Function": "three"],
            polished: ["Zoom": "One.", "Function": "Three."],
            primary: "Function", polishPrimary: "Zoom"
        )
        try archive.append(record, at: date(2026))
        let file = root.appending(path: "2026/acrux-20261214.txt")
        let log = try String(contentsOf: file, encoding: .utf8)
        XCTAssertTrue(log.hasSuffix("""
        ---
        [11:28]
        [Zoom raw]
        one

        [ElevenLabs raw]
        two

        [Function raw primary]
        three

        [Zoom polished primary]
        One.

        [Function polished]
        Three.


        """))
        let entries = archive.recent(limit: 100)
        XCTAssertEqual(entries.count, 3)
        let columns = try XCTUnwrap(entries.first?.transcripts)
        XCTAssertEqual(columns.map(\.label), ["Zoom", "ElevenLabs", "Function"])
        XCTAssertEqual(columns.map(\.text), ["one", "two", "three"])
        XCTAssertEqual(columns.map(\.polished), ["One.", nil, "Three."])
        XCTAssertEqual(columns.map(\.primary), [false, false, true])
        XCTAssertEqual(columns.map(\.polishPrimary), [true, false, false])
        XCTAssertEqual(archive.last(), "three")
        XCTAssertEqual(entries[1].transcripts.map(\.text), ["Old pair", "Alternative"])
        XCTAssertEqual(entries[2].transcripts.first?.text, "Old unlabelled text")
    }

    func testLiteralHeadingsDoNotSplitDictations() throws {
        let text = "  Hi!\n\n[Zoom polished primary]\nПривет!\n\n---\n[13:01]\n\\path\n\n"
        let record = VoiceRecord(raw: ["ElevenLabs": text], polished: [:],
                                 primary: "ElevenLabs", polishPrimary: nil)
        try archive.append(record, at: date(2026))
        try archive.append(record, at: date(2026))
        let entries = archive.recent(limit: 3)
        XCTAssertEqual(entries.map { $0.transcripts.map(\.text) }, [[text], [text]])
        XCTAssertEqual(archive.last(), text)
    }

    func testPartialProviderFailuresKeepAvailableText() throws {
        let record = VoiceRecord(raw: ["Zoom": "", "Function": "raw"], polished: ["Zoom": "Clean."],
                                 primary: "Zoom", polishPrimary: "Zoom")
        try archive.append(record, at: date(2026))
        try archive.append(VoiceRecord(raw: [:], polished: [:], primary: "Zoom", polishPrimary: nil), at: date(2026))
        let entries = archive.recent(limit: 3)
        XCTAssertEqual(entries.count, 1)
        let columns = try XCTUnwrap(entries.first?.transcripts)
        XCTAssertEqual(columns.map(\.label), ["Zoom", "Function"])
        XCTAssertEqual(columns.map(\.text), ["", "raw"])
        XCTAssertEqual(columns.map(\.polished), ["Clean.", nil])
        XCTAssertEqual(archive.last(), "raw")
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
