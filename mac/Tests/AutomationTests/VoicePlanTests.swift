import XCTest
@testable import Automation

final class VoicePlanTests: XCTestCase {
    private let suite = "VoicePlanTests." + UUID().uuidString
    private lazy var prefs = UserDefaults(suiteName: suite)!

    override func tearDown() {
        prefs.removePersistentDomain(forName: suite)
    }

    private func plan(_ name: String = "T3 Code") -> VoicePlan {
        VoicePlan(bundleID: "", name: name, defaults: prefs)
    }

    func testProviderKeysReadFromDiskAndPickUpRotation() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        for provider in VoiceProvider.allCases {
            let file = dir.appending(path: provider == .aqua ? "Aqua.key" : provider.rawValue + ".key")
            XCTAssertNil(provider.readKey(in: dir))
            try "  \n".write(to: file, atomically: true, encoding: .utf8)
            XCTAssertNil(provider.readKey(in: dir))
            try (provider.rawValue + "\n").write(to: file, atomically: true, encoding: .utf8)
            XCTAssertEqual(provider.readKey(in: dir), provider.rawValue)
            try "updated".write(to: file, atomically: true, encoding: .utf8)
            XCTAssertEqual(provider.readKey(in: dir), "updated")
        }
    }

    func testPersonalMessengerDictionaryIsScopedAndAdditive() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try JSONEncoder().encode(["UIs", "shared"]).write(to: dir.appending(path: "Dictionary.json"))
        try JSONEncoder().encode(["Пример", "shared"]).write(to: dir.appending(path: "RussianMessengerDictionary.json"))
        prefs.set(true, forKey: "CompareRaw")
        for id in ["com.tdesktop.Telegram", "ru.keepcoder.Telegram", "com.apple.MobileSMS",
                   "net.whatsapp.WhatsApp", "org.whispersystems.signal-desktop"] {
            let p = VoicePlan(bundleID: id, name: "", defaults: prefs)
            XCTAssertTrue(p.russianMessenger && p.polish)
            XCTAssertEqual(p.rawProviders, [.function])
            XCTAssertEqual(p.terms(in: dir), ["Пример", "shared", "UIs"])
        }
        for app in ["Slack", "Teams", "Mail", "Safari", "T3 Code", "Discord"] {
            XCTAssertFalse(plan(app).russianMessenger)
            XCTAssertEqual(plan(app).terms(in: dir), ["UIs", "shared"])
        }
        XCTAssertFalse(VoicePlan(bundleID: "com.tinyspeck.slackmacgap", name: "Telegram", defaults: prefs).russianMessenger)
    }

    func testSingleProviderIsDefaultForEachChoice() {
        for provider in VoiceProvider.allCases {
            prefs.set(provider.rawValue, forKey: "RawProvider")
            XCTAssertFalse(plan().polish)
            XCTAssertEqual(plan().rawProviders, [provider])
        }
    }

    func testPolishedAppsStayFunctionOnlyEvenWhenRunAllIsEnabled() {
        prefs.set("Zoom", forKey: "RawProvider")
        prefs.set(true, forKey: "CompareRaw")
        for app in ["Slack", "Telegram", "Messages", "Safari", "Mail", "Signal"] {
            let p = plan(app)
            XCTAssertTrue(p.polish)
            XCTAssertEqual(p.rawProviders, [.function])
            var results = VoiceResults(plan: p)
            results.clean[.function] = "Wednesday"
            XCTAssertFalse(results.complete)
            results.raw[.function] = "Tuesday, sorry, Wednesday"
            XCTAssertTrue(results.complete)
            XCTAssertEqual(results.record.polished["Function"], "Wednesday")
            XCTAssertEqual(results.record.primary, "Function")
        }
    }

    func testMessengerRawComparisonIsIndependentOfInsertion() {
        prefs.set(true, forKey: "CompareMessengerRaw")
        prefs.set(true, forKey: "ComparePolish")
        prefs.set("Aqua Voice", forKey: "PolishProvider")
        prefs.set("Zoom", forKey: "RawProvider")
        XCTAssertEqual(plan("Slack").rawProviders, [.function])
        XCTAssertEqual(plan().rawProviders, [.zoom])
        var r = VoiceResults(plan: plan("Telegram"))
        XCTAssertEqual(r.plan.rawProviders, [.function, .aqua])
        r.clean[.aqua] = "В среду."
        XCTAssertEqual(r.polished, "В среду.")
        r.raw[.function] = "Во вторник, ой, в среду."
        XCTAssertEqual(r.rawChoice, .function)
        r.clean[.function] = "В среду!"
        XCTAssertFalse(r.complete)
        r.raw[.aqua] = "В среду."
        XCTAssertTrue(r.complete)
        let history = VoiceRecord.transcripts(r.record.entry)
        XCTAssertEqual(history.map(\.text), ["Во вторник, ой, в среду.", "В среду."])
        XCTAssertEqual(history.map(\.polished), ["В среду!", "В среду."])
        XCTAssertEqual(history.map(\.primary), [true, false])
    }

    func testPrimaryIsImmediateAndSecondaryCannotPreemptIt() {
        prefs.set(true, forKey: "CompareRaw")
        prefs.set("Zoom", forKey: "RawProvider")
        var r = VoiceResults(plan: plan())
        XCTAssertEqual(r.plan.rawProviders.count, 4)
        r.raw[.elevenLabs] = "early"
        XCTAssertNil(r.rawChoice)
        r.raw[.zoom] = "chosen"
        XCTAssertEqual(r.rawChoice, .zoom)
        XCTAssertFalse(r.complete)
        r.raw[.function] = "late"
        XCTAssertFalse(r.complete)
        r.raw[.aqua] = "last"
        XCTAssertTrue(r.complete)
        XCTAssertEqual(r.record.primary, "Zoom")
        XCTAssertEqual(r.record.raw.count, 4)
        r.raw[.zoom] = ""
        XCTAssertEqual(r.rawChoice, .elevenLabs)
    }
}
