import XCTest
@testable import Automation

final class AquaDictationTests: XCTestCase {
    func testUploadContainsOnlyLanguageAndPCMInWAV() throws {
        let pcm = Data([1, 2, 3, 4])
        for auto in [true, false] {
            let request = AquaDictation.request(key: "fixture", pcm: pcm, autoLanguage: auto)
            XCTAssertEqual(request.url?.absoluteString, "https://api.aquavoice.com/v1/dictations")
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture")
            let body = try XCTUnwrap(request.httpBody)
            let start = try XCTUnwrap(body.range(of: Data("RIFF".utf8))).lowerBound
            let header = String(decoding: body[..<start], as: UTF8.self)
            XCTAssertTrue(header.contains("name=\"language\"\r\n\r\n" + (auto ? "auto" : "en") + "\r\n"))
            XCTAssertEqual(header.components(separatedBy: "Content-Disposition:").count - 1, 2)
            XCTAssertFalse(header.contains("fixture"))
            XCTAssertEqual(Array(body[start+4..<start+8]), [40, 0, 0, 0])
            XCTAssertEqual(Array(body[start+20..<start+28]), [1, 0, 1, 0, 128, 62, 0, 0])
            XCTAssertEqual(Array(body[start+34..<start+44]), [16, 0, 100, 97, 116, 97, 4, 0, 0, 0])
            XCTAssertEqual(body.subdata(in: start+44..<start+48), pcm)
        }
    }

    func testAvalonTranscriptionUsesLocalHintsAndFileField() throws {
        let request = AquaDictation.request(key: "fixture", pcm: Data([1, 2]), autoLanguage: true,
                                             mode: .raw(["Пример", "Automation"]))
        XCTAssertEqual(request.url?.path, "/v1/audio/transcriptions")
        let body = String(decoding: try XCTUnwrap(request.httpBody), as: UTF8.self)
        XCTAssertTrue(body.contains("name=\"language\"\r\n\r\nauto\r\n"))
        XCTAssertTrue(body.contains("name=\"model\"\r\n\r\navalon-2\r\n"))
        XCTAssertTrue(body.contains("name=\"prompt\"\r\n\r\nПример, Automation\r\n"))
        XCTAssertTrue(body.contains("name=\"file\"; filename=\"voice.wav\""))
        XCTAssertFalse(body.contains("name=\"audio\""))
    }

    func testOnlyCleanTextIsReturned() throws {
        XCTAssertEqual(try AquaDictation.decode(Data(#"{"text":" В среду. ","raw_text":null}"#.utf8)), "В среду.")
        XCTAssertThrowsError(try AquaDictation.decode(Data(#"{"error":{}}"#.utf8)))
    }

    func testPolishComparisonIsIndependentAndPreservesTheRawLog() throws {
        let suite = UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        prefs.set("Zoom", forKey: "RawProvider")
        prefs.set("Aqua Voice", forKey: "PolishProvider")
        func plan(_ app: String) -> VoicePlan { VoicePlan(bundleID: "", name: app, defaults: prefs) }
        XCTAssertEqual(plan("Telegram").polishProviders, [.aqua])
        XCTAssertEqual(plan("Slack").rawProviders, [.function])
        prefs.set(true, forKey: "ComparePolish")
        XCTAssertTrue(plan("T3 Code").polishProviders.isEmpty)
        XCTAssertEqual(plan("T3 Code").rawProviders, [.zoom])
        var results = VoiceResults(plan: plan("Telegram"))
        results.clean[.aqua] = "В среду."
        XCTAssertEqual(results.polished, "В среду.")
        XCTAssertFalse(results.complete)
        results.raw[.function] = "Во вторник, нет, в среду."
        XCTAssertFalse(results.complete)
        results.clean[.function] = "В среду!"
        XCTAssertTrue(results.complete)
        XCTAssertEqual(results.polished, "В среду.")
        let history = VoiceRecord.transcripts(results.record.entry)
        XCTAssertEqual(history.map(\.label), ["Function", "Aqua Voice"])
        XCTAssertEqual(history.map(\.polished), ["В среду!", "В среду."])
        XCTAssertEqual(history.map(\.polishPrimary), [false, true])
        XCTAssertEqual(history.first?.text, results.raw[.function])
    }

    func testFailedPrimaryWaitsForFallbackAndSecondaryCannotPreempt() throws {
        let suite = UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        prefs.set(true, forKey: "ComparePolish")
        let p = VoicePlan(bundleID: "", name: "Slack", defaults: prefs)
        var results = VoiceResults(plan: p)
        results.clean[.aqua] = "early"
        XCTAssertNil(results.polished)
        results.clean[.function] = ""
        XCTAssertEqual(results.polishChoice, .aqua)
        XCTAssertEqual(results.polished, "early")
        results.clean = [.function: ""]
        XCTAssertNil(results.polished)
        results.clean[.aqua] = ""
        XCTAssertEqual(results.polished, "")
    }
}
