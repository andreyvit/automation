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
            results.polished = "Wednesday"
            XCTAssertFalse(results.complete)
            results.raw[.function] = "Tuesday, sorry, Wednesday"
            XCTAssertTrue(results.complete)
            XCTAssertEqual(results.record.polished["Function"], "Wednesday")
            XCTAssertEqual(results.record.primary, "Function")
        }
    }

    func testPrimaryIsImmediateAndSecondaryCannotPreemptIt() {
        prefs.set(true, forKey: "CompareRaw")
        prefs.set("Zoom", forKey: "RawProvider")
        var r = VoiceResults(plan: plan())
        XCTAssertEqual(r.plan.rawProviders.count, 3)
        r.raw[.elevenLabs] = "early"
        XCTAssertNil(r.rawChoice)
        r.raw[.zoom] = "chosen"
        XCTAssertEqual(r.rawChoice, .zoom)
        XCTAssertFalse(r.complete)
        r.raw[.function] = "late"
        XCTAssertTrue(r.complete)
        XCTAssertEqual(r.record.primary, "Zoom")
        XCTAssertEqual(r.record.raw.count, 3)
        r.raw[.zoom] = ""
        XCTAssertEqual(r.rawChoice, .elevenLabs)
    }
}
