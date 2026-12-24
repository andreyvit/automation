import Foundation
import SQLite3

/// All database access, including expiry, is serialized off the audio and UI threads.
public final class VoiceDiagnostics: @unchecked Sendable {
    private let queue = DispatchQueue(label: "mobile.voice.diagnostics", qos: .utility)
    private var db: OpaquePointer?
    private var timer: DispatchSourceTimer?
    private let session = UUID().uuidString
    private static let ttl: TimeInterval = 72 * 3600
    private static let shared: VoiceDiagnostics? = {
        #if os(iOS)
        guard let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        return VoiceDiagnostics(directory: root.appendingPathComponent("VoiceDiagnostics"))
        #else
        return nil
        #endif
    }()

    public static func record(_ event: String, _ detail: String = "") {
        shared?.append(event, detail, at: Date())
    }

    init?(directory: URL, now: Date = Date()) {
        var directory = directory
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                     attributes: [.posixPermissions: 0o700])
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try directory.setResourceValues(values)
            #if os(iOS)
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                                                  ofItemAtPath: directory.path)
            #endif
        } catch { return nil }
        guard sqlite3_open(directory.appendingPathComponent("voice.sqlite").path, &db) == SQLITE_OK,
              sqlite3_exec(db, """
                PRAGMA secure_delete=ON;
                PRAGMA journal_mode=DELETE;
                CREATE TABLE IF NOT EXISTS events(time REAL, session TEXT, event TEXT, detail TEXT);
                CREATE INDEX IF NOT EXISTS expires ON events(time);
                """, nil, nil, nil) == SQLITE_OK else { return nil }
        purge(now)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.setEventHandler { [weak self] in self?.purge(Date()) }
        self.timer = timer
        timer.resume()
        scheduleExpiry(now)
    }

    deinit { timer?.cancel(); sqlite3_close(db) }

    private func purge(_ now: Date) {
        sqlite3_exec(db, "DELETE FROM events WHERE time <= \(now.timeIntervalSince1970 - Self.ttl)", nil, nil, nil)
        scheduleExpiry(now)
    }

    private func scheduleExpiry(_ now: Date) {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "SELECT time FROM events ORDER BY time LIMIT 1", -1, &stmt, nil) == SQLITE_OK,
              sqlite3_step(stmt) == SQLITE_ROW else { timer?.schedule(deadline: .distantFuture); return }
        let delay = sqlite3_column_double(stmt, 0) + Self.ttl - now.timeIntervalSince1970
        timer?.schedule(wallDeadline: .now() + max(0.1, delay))
    }

    static func scrub(_ text: String) -> String {
        // Never retain even a short or truncated encoded image.
        if text.range(of: #"(?i)jpegBase64|data:image/|/9j/|iVBORw0KGgo"#, options: .regularExpression) != nil {
            return "[redacted]"
        }
        return text.replacingOccurrences(of: #"(?i)(?:\b(?:authorization|bearer|password|passwd|[\w-]*(?:token|secret|api[_ -]?key)|elevenLabsKey|jevKey|otp|pin|пароль|токен)\b["' :=]+[\s\S]*|(?:https?|automationmobile)://\S+|\b(?:sk-|ghp_|eyJ)[\w.\-]+|\b(?!(?:msg|cmd)-[0-9a-f-]{36}\b)[a-z0-9+/=_-]{40,})"#,
                                  with: "[redacted]", options: .regularExpression)
    }

    func append(_ event: String, _ detail: String, at date: Date) {
        queue.async { [self] in
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(db, "INSERT INTO events VALUES(?,?,?,?)", -1, &stmt, nil) == SQLITE_OK else { return }
            sqlite3_bind_double(stmt, 1, date.timeIntervalSince1970)
            for (i, value) in [session, Self.scrub(event), Self.scrub(detail)].enumerated() {
                sqlite3_bind_text(stmt, Int32(i+2), value, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            }
            if sqlite3_step(stmt) == SQLITE_DONE { purge(date) }
        }
    }

    func count(at date: Date) -> Int {
        queue.sync {
            purge(date)
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(db, "SELECT count(*) FROM events", -1, &stmt, nil) == SQLITE_OK,
                  sqlite3_step(stmt) == SQLITE_ROW else { return -1 }
            return Int(sqlite3_column_int(stmt, 0))
        }
    }
}
