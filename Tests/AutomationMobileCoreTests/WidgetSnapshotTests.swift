import Foundation
import XCTest
@testable import AutomationMobileCore

final class WidgetSnapshotTests: XCTestCase {
    func testBotProfileMappingComputesMonogramsAndSymbols() {
        let bots = [
            BotProfile(
                id: "planner",
                name: "Planner",
                threadId: "thr_planner",
                environmentId: "env_1",
                voiceId: "voice_1",
                accentHex: "#3B82F6",
                turnPolicy: .brisk,
                pinned: true
            ),
            BotProfile(
                id: "journal",
                name: "Daily Journal",
                threadId: "thr_journal",
                environmentId: "env_1",
                voiceId: "voice_2",
                accentHex: "#10B981",
                turnPolicy: .patient,
                pinned: true
            ),
            BotProfile(
                id: "support",
                name: "Support Desk",
                threadId: "thr_support",
                environmentId: "env_1",
                voiceId: "voice_3",
                accentHex: "#F59E0B",
                turnPolicy: .brisk,
                pinned: true
            ),
            BotProfile(
                id: "research",
                name: "Research",
                threadId: "thr_research",
                environmentId: "env_1",
                voiceId: "voice_4",
                accentHex: "#A855F7",
                turnPolicy: .brisk,
                pinned: false
            ),
        ]

        let snapshot = WidgetSnapshot.from(bots: bots, updatedAt: Date(timeIntervalSince1970: 1_760_001_000))
        XCTAssertEqual(snapshot.bots.count, 4)
        XCTAssertEqual(snapshot.bots[0].monogram, "P")
        XCTAssertEqual(snapshot.bots[0].symbolName, "sparkles")
        XCTAssertEqual(snapshot.bots[1].monogram, "DJ")
        XCTAssertEqual(snapshot.bots[1].symbolName, "book.closed.fill")
        XCTAssertEqual(snapshot.bots[2].monogram, "SD")
        XCTAssertEqual(snapshot.bots[2].symbolName, "waveform")
        XCTAssertEqual(snapshot.bots[3].monogram, "R")
        XCTAssertEqual(snapshot.bots[3].symbolName, "magnifyingglass")

        // displayBots caps at 3 pinned bots.
        XCTAssertEqual(snapshot.displayBots.map(\.id), ["planner", "journal", "support"])
    }

    func testDisplayBotsFallsBackWhenNoPinnedOrEmpty() {
        let unpinned = WidgetSnapshot(
            bots: [
                WidgetBotItem(id: "b1", name: "Planner", monogram: "P", symbolName: "sparkles", accentHex: "#3B82F6", pinned: false),
                WidgetBotItem(id: "b2", name: "Journal", monogram: "J", symbolName: "book.closed.fill", accentHex: "#10B981", pinned: false),
            ]
        )
        XCTAssertEqual(unpinned.displayBots.map(\.id), ["b1", "b2"])

        let empty = WidgetSnapshot(bots: [])
        XCTAssertEqual(empty.displayBots.map(\.id), ["planner", "journal", "support"])
    }

    func testSaveAndLoadRoundTripAndGracefulFallback() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("widget-snapshot-tests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileURL = tempDir.appendingPathComponent("nested/widget-snapshot.json")

        // Missing file -> graceful synthetic fallback.
        let missing = WidgetSnapshot.load(from: fileURL)
        XCTAssertEqual(missing.bots.map(\.id), ["planner", "journal", "support"])

        // Round-trip save & load.
        let saved = WidgetSnapshot(
            bots: [
                WidgetBotItem(id: "alpha", name: "Planner", monogram: "P", symbolName: "sparkles", accentHex: "#3B82F6", pinned: true),
                WidgetBotItem(id: "beta", name: "Support", monogram: "S", symbolName: "waveform", accentHex: "#F59E0B", pinned: true),
            ],
            updatedAt: Date(timeIntervalSince1970: 1_760_123_456)
        )
        try saved.save(to: fileURL)
        let loaded = WidgetSnapshot.load(from: fileURL)
        XCTAssertEqual(loaded, saved)

        // Corrupt JSON -> graceful synthetic fallback.
        try Data("not valid json".utf8).write(to: fileURL, options: [.atomic])
        let corrupt = WidgetSnapshot.load(from: fileURL)
        XCTAssertEqual(corrupt.bots.map(\.id), ["planner", "journal", "support"])

        // Empty bots array -> graceful synthetic fallback.
        let emptySnapshot = WidgetSnapshot(bots: [], updatedAt: Date(timeIntervalSince1970: 1_760_123_456))
        try emptySnapshot.save(to: fileURL)
        let emptyLoaded = WidgetSnapshot.load(from: fileURL)
        XCTAssertEqual(emptyLoaded.bots.map(\.id), ["planner", "journal", "support"])

        // Clear removes persisted snapshot cleanly and reverts to synthetic fallback.
        try saved.save(to: fileURL)
        XCTAssertEqual(WidgetSnapshot.load(from: fileURL), saved)
        try WidgetSnapshot.clear(at: fileURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
        XCTAssertEqual(WidgetSnapshot.load(from: fileURL).bots.map(\.id), ["planner", "journal", "support"])
        // Clearing an already-absent file is idempotent.
        try WidgetSnapshot.clear(at: fileURL)
    }

    func testTalkToBotDeepLinkBuildAndParse() throws {
        let url = try XCTUnwrap(WidgetDeepLink.talkToBotURL(botId: "planner"))
        XCTAssertEqual(url.absoluteString, "automationmobile://bot/planner?action=talk")
        XCTAssertEqual(UrgentAlertParser.parseTalkToBotDeepLink(url), "planner")
        XCTAssertEqual(WidgetDeepLink.parse(url), .talkToBot(botId: "planner"))
        XCTAssertNil(UrgentAlertParser.parseDeepLink(url))
        XCTAssertFalse(UrgentAlertParser.isActionButtonDeepLink(url))

        // Case-insensitive action & scheme accepted.
        let mixedCase = try XCTUnwrap(URL(string: "AutomationMobile://BOT/journal?action=TALK"))
        XCTAssertEqual(WidgetDeepLink.parse(mixedCase), .talkToBot(botId: "journal"))

        // Reject invalid inputs.
        XCTAssertNil(WidgetDeepLink.talkToBotURL(botId: ""))
        XCTAssertNil(WidgetDeepLink.talkToBotURL(botId: "a/b"))
        XCTAssertNil(WidgetDeepLink.parse(try XCTUnwrap(URL(string: "automationmobile://bot/planner"))))
        XCTAssertNil(WidgetDeepLink.parse(try XCTUnwrap(URL(string: "automationmobile://bot/planner?action=open"))))
        XCTAssertNil(WidgetDeepLink.parse(try XCTUnwrap(URL(string: "automationmobile://bot/planner?action=talk&action=open"))))
        XCTAssertNil(WidgetDeepLink.parse(try XCTUnwrap(URL(string: "automationmobile://bot/planner/extra?action=talk"))))
        XCTAssertNil(WidgetDeepLink.parse(try XCTUnwrap(URL(string: "https://bot/planner?action=talk"))))
    }

    func testActionButtonDeepLinkBuildAndParse() throws {
        let url = WidgetDeepLink.actionButtonURL
        XCTAssertEqual(url.absoluteString, "automationmobile://action-button")
        XCTAssertTrue(UrgentAlertParser.isActionButtonDeepLink(url))
        XCTAssertEqual(WidgetDeepLink.parse(url), .actionButton)
        XCTAssertNil(UrgentAlertParser.parseTalkToBotDeepLink(url))
        XCTAssertNil(UrgentAlertParser.parseDeepLink(url))

        let trailingSlash = try XCTUnwrap(URL(string: "automationmobile://action-button/"))
        XCTAssertEqual(WidgetDeepLink.parse(trailingSlash), .actionButton)

        let badPath = try XCTUnwrap(URL(string: "automationmobile://action-button/extra"))
        XCTAssertNil(WidgetDeepLink.parse(badPath))

        let badScheme = try XCTUnwrap(URL(string: "https://action-button"))
        XCTAssertNil(WidgetDeepLink.parse(badScheme))
    }
}
