import SQLite3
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

    func testSQLiteStoresExactEventAndDetailBytes() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let now = Date()
        let log = try XCTUnwrap(VoiceDiagnostics(directory: root, now: now))
        let event = "synthetic\0Authorization: Bearer example\nhttps://example.invalid/path"
        let detail = """
        otp 123 password: example token=synthetic
        \(String(repeating: "слово 🦆\r\n", count: 5297))
        \0jpegBase64=data:image/jpeg;base64,/9j/example
        after NUL — e\u{301}
        """
        log.append(event, detail, at: now)
        XCTAssertEqual(log.count(at: now), 1) // Drain the asynchronous writer.

        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(root.appendingPathComponent("voice.sqlite").path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK
        else { return XCTFail("Could not reopen diagnostics") }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "SELECT event, detail FROM events", -1, &stmt, nil) == SQLITE_OK,
              sqlite3_step(stmt) == SQLITE_ROW else { return XCTFail("Missing diagnostic event") }
        for (index, value) in [event, detail].enumerated() {
            let column = Int32(index)
            XCTAssertEqual(sqlite3_column_type(stmt, column), SQLITE_TEXT)
            let bytes = try XCTUnwrap(sqlite3_column_text(stmt, column))
            let count = Int(sqlite3_column_bytes(stmt, column))
            XCTAssertEqual(Data(bytes: bytes, count: count), Data(value.utf8))
        }
    }
}
