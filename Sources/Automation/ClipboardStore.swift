import Foundation
import OSLog
import SQLite3

/// Plain-text clipboard history in one SQLite file.
///
/// Every copy is a row in `copy_event`. Every distinct text is one row in `clip`, keyed by the
/// SHA-256 of its bytes, and `clip.last_seq` points at its latest copy, so history order is simply
/// `last_seq` descending. `clip_fts` is an FTS5 trigram index that finds any substring of 3+ characters.
///
/// Each method comes in two forms with the same name. The plain form blocks the caller until the
/// database answers. The `async` form never blocks, and a cancelled task cancels its read.
/// Writes run on one serial queue with their own connection; reads run on another.
///
/// This type never logs clipboard text or search queries.
final class ClipboardStore: @unchecked Sendable {
    static let defaultURL = URL.applicationSupportDirectory
        .appending(path: "Automation/ClipboardHistory.sqlite3", directoryHint: .notDirectory)

    let url: URL

    private let writerQueue = DispatchQueue(label: "Automation.ClipboardStore.Writer", qos: .userInitiated)
    private let readerQueue = DispatchQueue(label: "Automation.ClipboardStore.Reader", qos: .userInitiated)
    private let writer: Writer
    private let reader: Reader
    /// The read that is running on `readerQueue` right now.
    private let activeRead = OSAllocatedUnfairLock<ReadToken?>(initialState: nil)

    /// Opens the history at `url`, creating and migrating it as needed.
    /// The directory is created `0700`; the database and its `-wal`/`-shm` files are `0600`.
    init(url: URL = ClipboardStore.defaultURL) throws {
        self.url = url
        try Self.createPrivateFiles(for: url)
        writer = try Writer(url: url)
        reader = try Reader(url: url)
        Self.restrictFilePermissions(for: url)
    }

    deinit {
        reader.db.close()
        writer.db.close()
    }

    static func currentTimeMs() -> Int64 {
        Int64((Date().timeIntervalSince1970 * 1000).rounded())
    }

    // MARK: Writing

    /// Records one copy of `text`. A text already in the history moves to the top and takes the new
    /// time and source app; its first-copied time stays.
    ///
    /// The text is stored byte for byte: whitespace, CRLF and a trailing newline all survive, so
    /// `cmd` and `cmd\n` are two clips.
    @discardableResult
    func recordCopy(text: String, sourceBundleID: String?, sourceAppName: String?,
                    nowMs: Int64 = ClipboardStore.currentTimeMs()) throws -> ClipboardCaptureResult {
        if let skipped = Self.skipReason(for: text) { return skipped }
        let clip = NewClip(text)
        return .stored(try write {
            try $0.recordCopy(clip, sourceBundleID: sourceBundleID, sourceAppName: sourceAppName, nowMs: nowMs)
        })
    }

    /// Moves a clip to the top of the history, for when the user pastes it again.
    /// The clip keeps its source app. Returns nil when no clip has this hash.
    @discardableResult
    func bumpToMostRecent(contentHash: Data,
                          nowMs: Int64 = ClipboardStore.currentTimeMs()) throws -> ClipboardClipSummary? {
        try write { try $0.bumpToMostRecent(contentHash: contentHash, nowMs: nowMs) }
    }

    /// Erases a clip for good. Returns false when no clip has this hash.
    ///
    /// The clip's copy events stay as tombstones without hash or source app. The text is removed
    /// from the table and the search index with `secure_delete`, then the WAL is checkpointed and
    /// truncated, so no copy of the text stays in the database files.
    ///
    /// A read that is running at this moment fails with `CancellationError`; reload after the delete.
    @discardableResult
    func deletePermanently(contentHash: Data, nowMs: Int64 = ClipboardStore.currentTimeMs()) throws -> Bool {
        cancelReads()
        // Hold the reader queue for the whole delete: a read transaction would pin old WAL frames
        // and keep the checkpoint from truncating them.
        return try readerQueue.sync {
            try write { try $0.deletePermanently(contentHash: contentHash, nowMs: nowMs) }
        }
    }

    // MARK: Reading

    /// The newest clips, newest first. Pass the last row's `id` as `beforeSeq` to get the next page.
    func recent(limit: Int = 50, beforeSeq: Int64? = nil) throws -> [ClipboardClipSummary] {
        try read { try $0.recent(limit: limit, beforeSeq: beforeSeq) }
    }

    /// Row 2 of the history: the clip copied before the current one.
    func secondMostRecent() throws -> ClipboardClip? {
        try read { try $0.secondMostRecent() }
    }

    /// Every clip from the one at `oldestSeq` up to the newest, oldest first: the order a paste
    /// stack plays them.
    func prefixStack(throughSeq oldestSeq: Int64) throws -> [ClipboardClip] {
        try read { try $0.prefixStack(throughSeq: oldestSeq) }
    }

    /// The full text of a clip.
    func fetchBody(contentHash: Data) throws -> String? {
        try read { try $0.body(contentHash: contentHash) }
    }

    func totalClipCount() throws -> Int {
        try read { try $0.totalClipCount() }
    }

    /// Finds clips that contain every whitespace-separated term of `query`, ignoring case.
    ///
    /// Clips that match the query as typed come first, newest first. Clips that match only the
    /// query retyped on the other keyboard layout (`ghbdtn` → `привет`) follow, newest first.
    /// An empty query returns `recent`.
    ///
    /// To page, pass the last row's `id` as `beforeSeq`. The store works out whether that row was
    /// a match as typed or a layout-fallback match, and continues the right list.
    func search(query: String, limit: Int = 50, beforeSeq: Int64? = nil) throws -> ClipboardSearchResult {
        try read { try $0.search(query: query, limit: limit, beforeSeq: beforeSeq) }
    }

    /// Stops the read that is running right now; it fails with `CancellationError`.
    /// Reads that are still waiting in the queue are not affected.
    func cancelReads() {
        activeRead.withLock { token in
            guard let token else { return }
            token.cancel()
            reader.db.interrupt()
        }
    }

    // MARK: Queues

    private func write<T>(_ body: (Writer) throws -> T) throws -> T {
        try writerQueue.sync { try body(writer) }
    }

    private func writeAsync<T: Sendable>(_ body: @escaping @Sendable (Writer) throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            writerQueue.async { continuation.resume(with: Result { try body(self.writer) }) }
        }
    }

    private func read<T>(_ body: (Reader) throws -> T) throws -> T {
        try readerQueue.sync { try performRead(ReadToken(), body) }
    }

    private func readAsync<T: Sendable>(_ body: @escaping @Sendable (Reader) throws -> T) async throws -> T {
        let token = ReadToken()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                readerQueue.async { continuation.resume(with: Result { try self.performRead(token, body) }) }
            }
        } onCancel: {
            self.cancel(token)
        }
    }

    /// Runs one read on `readerQueue`. While it runs, `activeRead` names it, so cancelling can
    /// interrupt SQLite for exactly this read and never for the next one.
    private func performRead<T>(_ token: ReadToken, _ body: (Reader) throws -> T) throws -> T {
        activeRead.withLock { $0 = token }
        defer { activeRead.withLock { $0 = nil } }
        reader.token = token
        return try body(reader)
    }

    private func cancel(_ token: ReadToken) {
        token.cancel()
        activeRead.withLock { active in
            if active === token { reader.db.interrupt() }
        }
    }

    // MARK: Files

    private static func createPrivateFiles(for url: URL) throws {
        let files = FileManager.default
        let directory = url.deletingLastPathComponent()
        try files.createDirectory(at: directory, withIntermediateDirectories: true,
                                  attributes: [.posixPermissions: 0o700])
        if url == defaultURL {
            try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        }
        // SQLite gives the -wal and -shm files the mode of the database file, so create that
        // one private before SQLite opens it.
        if !files.fileExists(atPath: url.path) {
            files.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
    }

    /// Fixes the mode of files that already existed with looser permissions.
    private static func restrictFilePermissions(for url: URL) {
        for suffix in ["", "-wal", "-shm"] {
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path + suffix)
        }
    }

    private static func skipReason(for text: String) -> ClipboardCaptureResult? {
        if text.allSatisfy(\.isWhitespace) { return .skippedEmpty }
        let byteCount = text.utf8.count
        return byteCount > ClipboardLimits.maxClipBytes ? .skippedTooLarge(byteCount: byteCount) : nil
    }
}

// MARK: - Async API

extension ClipboardStore {
    @discardableResult
    func recordCopy(text: String, sourceBundleID: String?, sourceAppName: String?,
                    nowMs: Int64 = ClipboardStore.currentTimeMs()) async throws -> ClipboardCaptureResult {
        if let skipped = Self.skipReason(for: text) { return skipped }
        let clip = NewClip(text)
        return .stored(try await writeAsync {
            try $0.recordCopy(clip, sourceBundleID: sourceBundleID, sourceAppName: sourceAppName, nowMs: nowMs)
        })
    }

    @discardableResult
    func bumpToMostRecent(contentHash: Data,
                          nowMs: Int64 = ClipboardStore.currentTimeMs()) async throws -> ClipboardClipSummary? {
        try await writeAsync { try $0.bumpToMostRecent(contentHash: contentHash, nowMs: nowMs) }
    }

    @discardableResult
    func deletePermanently(contentHash: Data,
                           nowMs: Int64 = ClipboardStore.currentTimeMs()) async throws -> Bool {
        cancelReads()
        return try await withCheckedThrowingContinuation { continuation in
            readerQueue.async {
                continuation.resume(with: Result {
                    try self.write { try $0.deletePermanently(contentHash: contentHash, nowMs: nowMs) }
                })
            }
        }
    }

    func recent(limit: Int = 50, beforeSeq: Int64? = nil) async throws -> [ClipboardClipSummary] {
        try await readAsync { try $0.recent(limit: limit, beforeSeq: beforeSeq) }
    }

    func secondMostRecent() async throws -> ClipboardClip? {
        try await readAsync { try $0.secondMostRecent() }
    }

    func prefixStack(throughSeq oldestSeq: Int64) async throws -> [ClipboardClip] {
        try await readAsync { try $0.prefixStack(throughSeq: oldestSeq) }
    }

    func fetchBody(contentHash: Data) async throws -> String? {
        try await readAsync { try $0.body(contentHash: contentHash) }
    }

    func totalClipCount() async throws -> Int {
        try await readAsync { try $0.totalClipCount() }
    }

    func search(query: String, limit: Int = 50, beforeSeq: Int64? = nil) async throws -> ClipboardSearchResult {
        try await readAsync { try $0.search(query: query, limit: limit, beforeSeq: beforeSeq) }
    }
}

struct ClipboardStoreError: Error, CustomStringConvertible {
    /// SQLite extended result code, or `SQLITE_ERROR` for the store's own checks.
    let code: Int32
    let message: String

    var description: String { "ClipboardStore: \(message) (SQLite \(code))" }
}

private let log = Logger(subsystem: "com.andreyvit.Automation", category: "Clipboard")

// MARK: - Writer

/// A text accepted for storage, with everything the store derives from it.
private struct NewClip: Sendable {
    let text: String
    let contentHash: Data
    let preview: String
    let lineCount: Int
    let endsWithNewline: Bool

    init(_ text: String) {
        self.text = text
        contentHash = ClipboardClipSummary.contentHash(of: text)
        preview = ClipboardClipSummary.preview(of: text)
        lineCount = ClipboardClipSummary.lineCount(of: text)
        endsWithNewline = ClipboardClipSummary.endsWithNewline(text)
    }
}

/// The write connection and every statement that changes the history. Use only on `writerQueue`.
private final class Writer {
    let db: Connection
    private let deviceID: Data

    init(url: URL) throws {
        db = try Connection(url: url, flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
        try db.execute("""
            PRAGMA journal_mode = WAL;
            PRAGMA foreign_keys = ON;
            PRAGMA secure_delete = ON;
            PRAGMA busy_timeout = 5000;
            """)
        try Self.migrate(db)
        deviceID = try Self.loadDeviceID(db)
    }

    func recordCopy(_ clip: NewClip, sourceBundleID: String?, sourceAppName: String?,
                    nowMs: Int64) throws -> ClipboardClipSummary {
        try db.transaction {
            let seq = try insertEvent(contentHash: clip.contentHash, sourceBundleID: sourceBundleID,
                                      sourceAppName: sourceAppName, nowMs: nowMs)
            try db.run("""
                INSERT INTO clip (last_seq, content_hash, preview, nbytes, line_count, ends_with_newline,
                                  first_copied_at_ms, body)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(content_hash) DO UPDATE SET last_seq = excluded.last_seq
                """, [
                    .integer(seq), .blob(clip.contentHash), .text(clip.preview),
                    .integer(Int64(clip.text.utf8.count)), .integer(Int64(clip.lineCount)),
                    .integer(clip.endsWithNewline ? 1 : 0), .integer(nowMs), .text(clip.text),
                ])
            return try storedSummary(contentHash: clip.contentHash)
        }
    }

    func bumpToMostRecent(contentHash: Data, nowMs: Int64) throws -> ClipboardClipSummary? {
        try db.transaction {
            guard let current = try db.summary(contentHash: contentHash) else { return nil }
            let newestSeq = try db.firstRow("SELECT max(last_seq) FROM clip") { $0.integer(0) }
            if current.id == newestSeq { return current }
            // A new event keeps `clip.last_seq` pointing at a live event, which every list query joins on.
            let seq = try insertEvent(contentHash: contentHash, sourceBundleID: current.sourceBundleID,
                                      sourceAppName: current.sourceAppName, nowMs: nowMs)
            try db.run("UPDATE clip SET last_seq = ? WHERE content_hash = ?", [.integer(seq), .blob(contentHash)])
            return try storedSummary(contentHash: contentHash)
        }
    }

    func deletePermanently(contentHash: Data, nowMs: Int64) throws -> Bool {
        let deleted = try db.transaction {
            try db.run("""
                UPDATE copy_event
                SET deleted_at_ms = ?, content_hash = NULL, source_bundle_id = NULL, source_app_name = NULL
                WHERE content_hash = ?
                """, [.integer(nowMs), .blob(contentHash)])
            try db.run("DELETE FROM clip WHERE content_hash = ?", [.blob(contentHash)])
            return db.changes > 0
        }
        if deleted { truncateWAL() }
        return deleted
    }

    private func insertEvent(contentHash: Data, sourceBundleID: String?, sourceAppName: String?,
                             nowMs: Int64) throws -> Int64 {
        try db.run("""
            INSERT INTO copy_event (uuid, device_id, created_at_ms, source_bundle_id, source_app_name, content_hash)
            VALUES (?, ?, ?, ?, ?, ?)
            """, [
                .blob(Self.randomUUID()), .blob(deviceID), .integer(nowMs),
                .text(sourceBundleID), .text(sourceAppName), .blob(contentHash),
            ])
        return db.lastInsertRowID
    }

    private func storedSummary(contentHash: Data) throws -> ClipboardClipSummary {
        guard let summary = try db.summary(contentHash: contentHash) else {
            throw ClipboardStoreError(code: SQLITE_ERROR, message: "a clip is missing right after it was saved")
        }
        return summary
    }

    /// Moves every WAL frame into the main file and cuts the WAL to zero bytes, so the old frames
    /// that still hold deleted text are gone.
    private func truncateWAL() {
        for _ in 0..<3 {
            do {
                let busy = try db.firstRow("PRAGMA wal_checkpoint(TRUNCATE)") { $0.integer(0) != 0 }
                if busy == false { return }
            } catch {
                log.error("Clipboard WAL checkpoint failed: \(String(describing: error), privacy: .public)")
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        log.error("Clipboard WAL checkpoint stayed busy after a permanent delete")
    }

    private static func randomUUID() -> Data {
        withUnsafeBytes(of: UUID().uuid) { Data($0) }
    }

    private static func loadDeviceID(_ db: Connection) throws -> Data {
        let stored = try db.firstRow("SELECT value FROM meta WHERE key = 'device_id'") { $0.blob(0) }
        if let stored { return stored }
        let id = randomUUID()
        try db.run("INSERT INTO meta (key, value) VALUES ('device_id', ?)", [.blob(id)])
        return id
    }

    // MARK: Schema

    private static func migrate(_ db: Connection) throws {
        // Step N upgrades a database from `user_version` N to N + 1, inside one transaction.
        let migrations = [createSchema]
        var version = Int(try db.firstRow("PRAGMA user_version") { $0.integer(0) } ?? 0)
        guard version <= migrations.count else {
            throw ClipboardStoreError(code: SQLITE_ERROR,
                                      message: "the history has schema version \(version), newer than this app knows")
        }
        while version < migrations.count {
            try db.transaction {
                try migrations[version](db)
                try db.execute("PRAGMA user_version = \(version + 1)")
            }
            version += 1
            log.info("Clipboard history migrated to schema version \(version)")
        }
    }

    private static func createSchema(_ db: Connection) throws {
        // `body` is the last column of `clip`: SQLite then reads the small columns of a row
        // without walking the overflow pages of a large body.
        try db.execute("""
            CREATE TABLE meta (
                key   TEXT PRIMARY KEY,
                value BLOB NOT NULL
            );
            CREATE TABLE clip (
                last_seq           INTEGER PRIMARY KEY,
                content_hash       BLOB NOT NULL UNIQUE,
                preview            TEXT NOT NULL,
                nbytes             INTEGER NOT NULL,
                line_count         INTEGER NOT NULL,
                ends_with_newline  INTEGER NOT NULL,
                first_copied_at_ms INTEGER NOT NULL,
                body               TEXT NOT NULL
            );
            CREATE TABLE copy_event (
                seq              INTEGER PRIMARY KEY,
                uuid             BLOB NOT NULL UNIQUE,
                device_id        BLOB NOT NULL,
                created_at_ms    INTEGER NOT NULL,
                source_bundle_id TEXT,
                source_app_name  TEXT,
                deleted_at_ms    INTEGER,
                content_hash     BLOB REFERENCES clip(content_hash) DEFERRABLE INITIALLY DEFERRED,
                CHECK ((deleted_at_ms IS NULL) = (content_hash IS NOT NULL))
            );
            CREATE INDEX copy_event_live_hash ON copy_event(content_hash) WHERE content_hash IS NOT NULL;

            CREATE VIRTUAL TABLE clip_fts USING fts5(
                body, content='clip', content_rowid='last_seq', tokenize='trigram'
            );
            CREATE TRIGGER clip_fts_insert AFTER INSERT ON clip BEGIN
                INSERT INTO clip_fts(rowid, body) VALUES (new.last_seq, new.body);
            END;
            CREATE TRIGGER clip_fts_delete AFTER DELETE ON clip BEGIN
                INSERT INTO clip_fts(clip_fts, rowid, body) VALUES ('delete', old.last_seq, old.body);
            END;
            -- Only these two columns feed the index; other updates must not touch it.
            CREATE TRIGGER clip_fts_update AFTER UPDATE OF last_seq, body ON clip BEGIN
                INSERT INTO clip_fts(clip_fts, rowid, body) VALUES ('delete', old.last_seq, old.body);
                INSERT INTO clip_fts(rowid, body) VALUES (new.last_seq, new.body);
            END;
            """)
        // Makes FTS5 erase deleted text from the index right away instead of leaving it until
        // the next merge. The history works without it, so a failure is logged and tolerated.
        do {
            try db.execute("INSERT INTO clip_fts(clip_fts, rank) VALUES ('secure-delete', 1)")
        } catch {
            log.error("Clipboard search index refused secure-delete: \(String(describing: error), privacy: .public)")
        }
    }
}

// MARK: - Reader

/// Lets any thread cancel one read. The reader polls it between rows.
private final class ReadToken: Sendable {
    private let cancelled = OSAllocatedUnfairLock(initialState: false)

    func cancel() {
        cancelled.withLock { $0 = true }
    }

    func checkCancellation() throws {
        if cancelled.withLock({ $0 }) { throw CancellationError() }
    }
}

/// The read-only connection and every query. Use only on `readerQueue`.
private final class Reader {
    let db: Connection
    /// The token of the read in progress; the store sets it before each read.
    var token = ReadToken()

    init(url: URL) throws {
        db = try Connection(url: url, flags: SQLITE_OPEN_READONLY)
        try db.execute("PRAGMA busy_timeout = 5000")
    }

    func recent(limit: Int, beforeSeq: Int64?) throws -> [ClipboardClipSummary] {
        var items: [ClipboardClipSummary] = []
        try rows("""
            SELECT \(summaryColumns) \(fromClips)
            WHERE c.last_seq < ? ORDER BY c.last_seq DESC LIMIT ?
            """, [.integer(beforeSeq ?? .max), .integer(Int64(max(limit, 0)))]) { row in
                items.append(ClipboardClipSummary(row))
                return true
            }
        return items
    }

    func secondMostRecent() throws -> ClipboardClip? {
        try token.checkCancellation()
        return try db.firstRow("""
            SELECT \(summaryColumns), c.body \(fromClips)
            ORDER BY c.last_seq DESC LIMIT 1 OFFSET 1
            """) { (ClipboardClipSummary($0), $0.text(bodyColumn)) }
    }

    func prefixStack(throughSeq oldestSeq: Int64) throws -> [ClipboardClip] {
        var clips: [ClipboardClip] = []
        try rows("""
            SELECT \(summaryColumns), c.body \(fromClips)
            WHERE c.last_seq >= ? ORDER BY c.last_seq
            """, [.integer(oldestSeq)]) { row in
                clips.append((ClipboardClipSummary(row), row.text(bodyColumn)))
                return true
            }
        return clips
    }

    func body(contentHash: Data) throws -> String? {
        try token.checkCancellation()
        return try db.firstRow("SELECT body FROM clip WHERE content_hash = ?", [.blob(contentHash)]) { $0.text(0) }
    }

    func totalClipCount() throws -> Int {
        try token.checkCancellation()
        return Int(try db.firstRow("SELECT count(*) FROM clip") { $0.integer(0) } ?? 0)
    }

    // MARK: Search

    func search(query: String, limit: Int, beforeSeq: Int64?) throws -> ClipboardSearchResult {
        let typed = SearchTerms(query)
        guard !typed.isEmpty else {
            return ClipboardSearchResult(items: try recent(limit: limit, beforeSeq: beforeSeq),
                                         usedLayoutFallback: false, translatedQuery: nil)
        }
        let translatedQuery = KeyboardLayoutFallback.translate(query)
        guard let translatedQuery else {
            return ClipboardSearchResult(items: try matches(typed, limit: limit, beforeSeq: beforeSeq),
                                         usedLayoutFallback: false, translatedQuery: nil)
        }

        // The result is two lists back to back: matches as typed, then layout-fallback matches.
        // A page that starts after a fallback row continues the fallback list. Any other page
        // continues the typed list and, once that runs out, starts the fallback list from its top.
        let continuesFallback = try beforeSeq.map { try isFallbackRow(seq: $0, typed: typed) } ?? false
        let typedItems = try continuesFallback ? [] : matches(typed, limit: limit, beforeSeq: beforeSeq)
        let fallbackItems = try matches(SearchTerms(translatedQuery), limit: limit - typedItems.count,
                                        beforeSeq: continuesFallback ? beforeSeq : nil,
                                        notMatching: typed, skipping: Set(typedItems.map(\.id)))
        return ClipboardSearchResult(items: typedItems + fallbackItems,
                                     usedLayoutFallback: !fallbackItems.isEmpty,
                                     translatedQuery: translatedQuery)
    }

    /// Whether the row at `seq` got into a result through the layout fallback, that is, whether
    /// it does not match the query as typed.
    private func isFallbackRow(seq: Int64, typed: SearchTerms) throws -> Bool {
        try token.checkCancellation()
        let body = try db.firstRow("SELECT body FROM clip WHERE last_seq = ?", [.integer(seq)]) { $0.text(0) }
        return body.map { !typed.match($0) } ?? false
    }

    /// Clips older than `beforeSeq` that contain every term, newest first.
    /// - Parameter notMatching: Drops clips that contain every term of this other query too.
    private func matches(_ terms: SearchTerms, limit: Int, beforeSeq: Int64?,
                         notMatching excluded: SearchTerms? = nil,
                         skipping seen: Set<Int64> = []) throws -> [ClipboardClipSummary] {
        guard limit > 0 else { return [] }
        // The trigram index returns nothing for a term under 3 characters, even next to longer
        // terms. So the index narrows by the long terms, and the short terms are checked against
        // each candidate's text here, before `limit` counts it.
        let needsBody = !terms.short.isEmpty || excluded != nil
        let columns = needsBody ? "\(summaryColumns), c.body" : summaryColumns
        let sql: String
        var values: [SQLValue] = []
        if let expression = terms.ftsExpression {
            sql = """
                SELECT \(columns) FROM clip_fts
                JOIN clip c ON c.last_seq = clip_fts.rowid
                JOIN copy_event e ON e.seq = clip_fts.rowid
                WHERE clip_fts MATCH ? AND clip_fts.rowid < ?
                ORDER BY clip_fts.rowid DESC
                """
            values.append(.text(expression))
        } else {
            sql = "SELECT \(columns) \(fromClips) WHERE c.last_seq < ? ORDER BY c.last_seq DESC"
        }
        values.append(.integer(beforeSeq ?? .max))

        var items: [ClipboardClipSummary] = []
        try rows(sql, values) { row in
            if needsBody {
                guard terms.matchShort(row.utf8(bodyColumn)) else { return true }
                if let excluded, excluded.match(row.text(bodyColumn)) { return true }
            }
            let summary = ClipboardClipSummary(row)
            if !seen.contains(summary.id) { items.append(summary) }
            return items.count < limit
        }
        return items
    }

    /// Steps a query, checking for cancellation before the first row and after each one.
    private func rows(_ sql: String, _ values: [SQLValue], _ body: (Row) throws -> Bool) throws {
        try token.checkCancellation()
        try db.forEachRow(sql, values) { row in
            guard try body(row) else { return false }
            try token.checkCancellation()
            return true
        }
    }
}

/// A search query split into terms.
private struct SearchTerms {
    /// Terms of 3+ characters, which the trigram index can look up.
    let long: [String]
    /// Terms of 1–2 characters, which need a scan of the text.
    let short: [String]
    /// For each short term, its UTF-8 bytes in every combination of letter case.
    private let shortSpellings: [[[UInt8]]]

    init(_ query: String) {
        // NUL would cut the FTS5 expression short, so it separates terms like whitespace does.
        let terms = query.split { $0.isWhitespace || $0 == "\0" }.map(String.init)
        long = terms.filter { $0.unicodeScalars.count >= 3 }
        short = terms.filter { $0.unicodeScalars.count < 3 }
        shortSpellings = short.map(Self.caseSpellings)
    }

    var isEmpty: Bool { long.isEmpty && short.isEmpty }

    /// All long terms as quoted FTS5 strings joined with AND, or nil when there are none.
    var ftsExpression: String? {
        guard !long.isEmpty else { return nil }
        return long.map { "\"" + $0.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }.joined(separator: " AND ")
    }

    /// Whether the text contains every term, ignoring case.
    func match(_ body: String) -> Bool {
        var body = body
        guard body.withUTF8({ matchShort(UnsafeRawBufferPointer($0)) }) else { return false }
        // `.literal` compares code points without Unicode normalization, like the trigram tokenizer does.
        return long.allSatisfy { body.range(of: $0, options: [.caseInsensitive, .literal]) != nil }
    }

    /// Whether the text contains every short term, ignoring case.
    ///
    /// A scan for short terms can visit the whole history, so this runs a plain byte search for
    /// each case spelling on the raw UTF-8: far cheaper per clip than building a `String` and
    /// searching it case-insensitively.
    func matchShort(_ utf8: UnsafeRawBufferPointer) -> Bool {
        shortSpellings.allSatisfy { spellings in
            spellings.contains { memmem(utf8.baseAddress, utf8.count, $0, $0.count) != nil }
        }
    }

    /// "да" → да, Да, дА, ДА.
    private static func caseSpellings(of term: String) -> [[UInt8]] {
        var spellings: Set<String> = [""]
        for scalar in term.unicodeScalars {
            let cases = scalar.properties
            let forms: Set = [String(scalar), cases.lowercaseMapping, cases.uppercaseMapping, cases.titlecaseMapping]
            spellings = Set(spellings.flatMap { spelling in forms.map { spelling + $0 } })
        }
        return spellings.map { Array($0.utf8) }
    }
}

// MARK: - Clip rows

private let summaryColumns = """
    c.last_seq, c.content_hash, c.preview, c.nbytes, c.line_count, c.ends_with_newline, \
    c.first_copied_at_ms, e.created_at_ms, e.source_bundle_id, e.source_app_name
    """
/// Index of `c.body` when a query selects it right after `summaryColumns`.
private let bodyColumn: Int32 = 10
/// Every clip with its latest copy event, which carries the last-copied time and source app.
private let fromClips = "FROM clip c JOIN copy_event e ON e.seq = c.last_seq"

private extension ClipboardClipSummary {
    /// Reads `summaryColumns`.
    init(_ row: Row) {
        self.init(id: row.integer(0), contentHash: row.blob(1), preview: row.text(2),
                  byteCount: Int(row.integer(3)), lineCount: Int(row.integer(4)),
                  endsWithNewline: row.integer(5) != 0, firstCopiedAtMs: row.integer(6),
                  lastCopiedAtMs: row.integer(7), sourceBundleID: row.optionalText(8),
                  sourceAppName: row.optionalText(9))
    }
}

private extension Connection {
    func summary(contentHash: Data) throws -> ClipboardClipSummary? {
        try firstRow("SELECT \(summaryColumns) \(fromClips) WHERE c.content_hash = ?", [.blob(contentHash)]) {
            ClipboardClipSummary($0)
        }
    }
}

// MARK: - SQLite

private enum SQLValue {
    case integer(Int64)
    /// nil binds NULL.
    case text(String?)
    case blob(Data)
}

/// The current row of a statement. Valid only inside the row callback.
private struct Row {
    let statement: OpaquePointer

    func integer(_ column: Int32) -> Int64 {
        sqlite3_column_int64(statement, column)
    }

    func text(_ column: Int32) -> String {
        optionalText(column) ?? ""
    }

    /// Reads by byte length, so text with an embedded NUL comes back whole.
    func optionalText(_ column: Int32) -> String? {
        guard let bytes = sqlite3_column_text(statement, column) else { return nil }
        let count = Int(sqlite3_column_bytes(statement, column))
        return String(decoding: UnsafeBufferPointer(start: bytes, count: count), as: UTF8.self)
    }

    /// The raw bytes of a text column. Valid until the statement steps again.
    func utf8(_ column: Int32) -> UnsafeRawBufferPointer {
        UnsafeRawBufferPointer(start: sqlite3_column_text(statement, column),
                               count: Int(sqlite3_column_bytes(statement, column)))
    }

    func blob(_ column: Int32) -> Data {
        guard let bytes = sqlite3_column_blob(statement, column) else { return Data() }
        return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, column)))
    }
}

/// One SQLite connection with a cache of prepared statements.
/// Use from one queue only; `interrupt()` alone is safe from any thread.
private final class Connection {
    private var handle: OpaquePointer?
    private var statements: [String: OpaquePointer] = [:]

    init(url: URL, flags: Int32) throws {
        let code = sqlite3_open_v2(url.path, &handle, flags | SQLITE_OPEN_FULLMUTEX, nil)
        guard code == SQLITE_OK else {
            let error = ClipboardStoreError(code: code, message: "cannot open the history: \(lastMessage)")
            close()
            throw error
        }
        sqlite3_extended_result_codes(handle, 1)
    }

    deinit {
        close()
    }

    func close() {
        statements.values.forEach { sqlite3_finalize($0) }
        statements = [:]
        sqlite3_close_v2(handle)
        handle = nil
    }

    /// Makes the statement that is running on this connection fail with `SQLITE_INTERRUPT`.
    func interrupt() {
        sqlite3_interrupt(handle)
    }

    var lastInsertRowID: Int64 { sqlite3_last_insert_rowid(handle) }
    /// Rows changed by the latest INSERT, UPDATE or DELETE, not counting trigger work.
    var changes: Int32 { sqlite3_changes(handle) }

    /// Runs fixed SQL that may hold several statements. Never pass clipboard text or queries here.
    func execute(_ sql: String) throws {
        let code = sqlite3_exec(handle, sql, nil, nil, nil)
        guard code == SQLITE_OK else { throw error(code, lastMessage) }
    }

    func run(_ sql: String, _ values: [SQLValue] = []) throws {
        try forEachRow(sql, values) { _ in true }
    }

    func firstRow<T>(_ sql: String, _ values: [SQLValue] = [], _ read: (Row) throws -> T) throws -> T? {
        var result: T?
        try forEachRow(sql, values) { row in
            result = try read(row)
            return false
        }
        return result
    }

    /// Steps a statement and hands each row to `body`, until `body` returns false.
    func forEachRow(_ sql: String, _ values: [SQLValue] = [], _ body: (Row) throws -> Bool) throws {
        let statement = try prepared(sql)
        defer {
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
        }
        for (index, value) in values.enumerated() {
            let code = bind(value, to: statement, at: Int32(index + 1))
            guard code == SQLITE_OK else { throw error(code, lastMessage) }
        }
        while true {
            let code = sqlite3_step(statement)
            switch code {
            case SQLITE_ROW:
                guard try body(Row(statement: statement)) else { return }
            case SQLITE_DONE:
                return
            default:
                // FTS5 can quote the query in its message, so report only the fixed text for the code.
                throw error(code, String(cString: sqlite3_errstr(code)))
            }
        }
    }

    /// Commits when `body` returns and rolls back when it throws.
    func transaction<T>(_ body: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE")
        do {
            let result = try body()
            try execute("COMMIT")
            return result
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    private func prepared(_ sql: String) throws -> OpaquePointer {
        if let statement = statements[sql] { return statement }
        var statement: OpaquePointer?
        let code = sqlite3_prepare_v2(handle, sql, -1, &statement, nil)
        guard code == SQLITE_OK, let statement else { throw error(code, lastMessage) }
        statements[sql] = statement
        return statement
    }

    private func bind(_ value: SQLValue, to statement: OpaquePointer, at index: Int32) -> Int32 {
        // SQLite copies the bytes before the call returns.
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        switch value {
        case .integer(let integer):
            return sqlite3_bind_int64(statement, index, integer)
        case .text(let text?):
            // The explicit byte count keeps text with an embedded NUL whole.
            return sqlite3_bind_text(statement, index, text, Int32(text.utf8.count), transient)
        case .text(nil):
            return sqlite3_bind_null(statement, index)
        case .blob(let data):
            return data.withUnsafeBytes { sqlite3_bind_blob(statement, index, $0.baseAddress, Int32($0.count), transient) }
        }
    }

    private var lastMessage: String {
        handle.map { String(cString: sqlite3_errmsg($0)) } ?? "out of memory"
    }

    private func error(_ code: Int32, _ message: String) -> Error {
        code & 0xFF == SQLITE_INTERRUPT ? CancellationError() : ClipboardStoreError(code: code, message: message)
    }
}
