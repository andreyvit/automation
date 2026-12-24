import XCTest
@testable import AutomationMobileCore

final class VoiceDiagnosticsTests: XCTestCase {
    func testRollingBoundaryAndRestart() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let now = Date(timeIntervalSince1970: 1800000000)
        do {
            let log = try XCTUnwrap(VoiceDiagnostics(directory: root, now: now))
            log.append("partial", "synthetic", at: now)
            log.append("final", "correction", at: now.addingTimeInterval(60))
            XCTAssertEqual(log.count(at: now.addingTimeInterval(259199)), 2)
        }
        let restarted = try XCTUnwrap(VoiceDiagnostics(directory: root, now: now.addingTimeInterval(259200)))
        XCTAssertEqual(restarted.count(at: now.addingTimeInterval(259200)), 1)
        XCTAssertEqual(restarted.count(at: now.addingTimeInterval(259260)), 0)
    }

    func testSensitiveDetail() {
        for text in [#"{"skirosToken":"private value"}"#, "Authorization: Basic private",
                     "otp 123 private", "password is private", "access_token=private",
                     "jevKey: private", "data:image/jpeg;base64,private", "jpegBase64=private"] {
            XCTAssertFalse(VoiceDiagnostics.scrub(text).contains("private"))
        }
    }

    func testRedactionAndCorrelation() {
        let id = "msg-" + UUID().uuidString
        let result = VoiceDiagnostics.scrub(id + " Bearer synthetic token=example https://example.org/private sk-test456")
        XCTAssertTrue(result.contains(id))
        for value in ["synthetic", "example", "private", "test456"] { XCTAssertFalse(result.contains(value)) }
    }
}
