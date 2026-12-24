import CryptoKit
import SQLite3
import XCTest
@testable import Automation

final class ClipboardStoreTests: XCTestCase {
    private let directory = FileManager.default.temporaryDirectory
        .appending(path: "ClipboardStoreTests-\(UUID().uuidString)")
    private var url: URL { directory.appending(path: "History.sqlite3") }
    private var store: ClipboardStore!
    private var clock: Int64 = 1_797_000_000_000

    override func setUpWithError() throws {
        store = try ClipboardStore(url: url)
    }

    override func tearDownWithError() throws {
        store = nil
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: Capture

    func testCaptureStoresClipWithDerivedFields() throws {
        let text = "let answer = 42\nprint(answer)\n"
        let clip = try copy(text, from: "Xcode")

        XCTAssertEqual(clip.contentHash, Data(SHA256.hash(data: Data(text.utf8))))
        XCTAssertEqual(clip.preview, "let answer = 42\nprint(answer)")
        XCTAssertEqual(clip.byteCount, 30)
        XCTAssertEqual(clip.lineCount, 2)
        XCTAssertTrue(clip.endsWithNewline)
        XCTAssertEqual(clip.firstCopiedAtMs, clock)
        XCTAssertEqual(clip.lastCopiedAtMs, clock)
        XCTAssertEqual(clip.sourceBundleID, "com.example.Xcode")
        XCTAssertEqual(clip.sourceAppName, "Xcode")
        XCTAssertEqual(try store.recent(), [clip])
        XCTAssertEqual(try store.fetchBody(contentHash: clip.contentHash), text)
        XCTAssertEqual(try store.totalClipCount(), 1)
    }

    func testCaptureWithoutSourceApp() throws {
        let clip = try copy("no app", from: nil)
        XCTAssertNil(clip.sourceBundleID)
        XCTAssertNil(clip.sourceAppName)
        XCTAssertEqual(try store.recent(), [clip])
    }

    func testRecopyMovesClipToTopAndKeepsFirstCopyTime() throws {
        let original = try copy("alpha", from: "Safari")
        let other = try copy("beta", from: "Notes")
        let recopied = try copy("alpha", from: "Terminal")

        XCTAssertEqual(try store.totalClipCount(), 2)
        XCTAssertEqual(try store.recent(), [recopied, other])
        XCTAssertEqual(recopied.contentHash, original.contentHash)
        XCTAssertGreaterThan(recopied.id, other.id)
        XCTAssertEqual(recopied.firstCopiedAtMs, original.firstCopiedAtMs)
        XCTAssertEqual(recopied.lastCopiedAtMs, clock)
        XCTAssertGreaterThan(recopied.lastCopiedAtMs, original.lastCopiedAtMs)
        XCTAssertEqual(recopied.sourceAppName, "Terminal")
        XCTAssertEqual(recopied.sourceBundleID, "com.example.Terminal")
        XCTAssertEqual(try rawRows("SELECT count(*) FROM copy_event"), [["3"]])
    }

    func testSizeCapIs128KiBOfUTF8() throws {
        let largest = String(repeating: "a", count: 128 * 1024)
        XCTAssertEqual(ClipboardLimits.maxClipBytes, 131_072)
        XCTAssertEqual(try copy(largest).byteCount, 131_072)
        XCTAssertEqual(try store.fetchBody(contentHash: ClipboardClipSummary.contentHash(of: largest)), largest)
        XCTAssertEqual(try record(largest + "b"), .skippedTooLarge(byteCount: 131_073))

        // The cap counts bytes, not characters: "я" takes 2.
        let cyrillic = String(repeating: "я", count: 64 * 1024)
        XCTAssertEqual(try copy(cyrillic).byteCount, 131_072)
        XCTAssertEqual(try record(cyrillic + "я"), .skippedTooLarge(byteCount: 131_074))
        XCTAssertEqual(try store.totalClipCount(), 2)
    }

    func testWhitespaceOnlyTextIsSkipped() throws {
        for blank in ["", " ", "\n", " \t\r\n \u{00A0}\n"] {
            XCTAssertEqual(try record(blank), .skippedEmpty)
        }
        XCTAssertEqual(try store.totalClipCount(), 0)
    }

    func testWhitespaceAndLineEndingsAreKeptVerbatim() throws {
        let texts = ["cmd", "cmd\n", "cmd\r\n", "  cmd  ", "a\r\nb\r\n", "\n\ttabbed\n\n"]
        let clips = try texts.map { try copy($0) }

        XCTAssertEqual(try store.totalClipCount(), texts.count)
        XCTAssertEqual(Set(clips.map(\.contentHash)).count, texts.count)
        for (text, clip) in zip(texts, clips) {
            XCTAssertEqual(try store.fetchBody(contentHash: clip.contentHash), text)
            XCTAssertEqual(clip.byteCount, text.utf8.count)
        }
        XCTAssertEqual(clips.map(\.endsWithNewline), [false, true, true, false, true, true])
        XCTAssertEqual(clips.map(\.lineCount), [1, 1, 1, 1, 2, 3])
        XCTAssertEqual(clips.map(\.preview), ["cmd", "cmd", "cmd", "  cmd  ", "a\nb", "\ttabbed"])
    }

    func testEmbeddedNULSurvives() throws {
        let text = "before\0after"
        let clip = try copy(text)
        XCTAssertEqual(clip.byteCount, 12)
        XCTAssertEqual(try store.fetchBody(contentHash: clip.contentHash), text)
        XCTAssertEqual(try found("before"), [clip.preview])
        try assertDatabaseIsSound()
        XCTAssertTrue(try store.deletePermanently(contentHash: clip.contentHash))
        try assertDatabaseIsSound()
    }

    func testPreviewIsBounded() throws {
        let manyLines = "\n \n  first\n" + (2...40).map { "line \($0)" }.joined(separator: "\r\n")
        XCTAssertEqual(try copy(manyLines).preview, "  first\nline 2\nline 3\nline 4\nline 5\nline 6")

        let oneLongLine = String(repeating: "я", count: 5000)
        XCTAssertEqual(try copy(oneLongLine).preview, String(repeating: "я", count: 600))

        let longLines = (1...6).map { _ in String(repeating: "x", count: 250) }.joined(separator: "\n")
        let preview = try copy(longLines).preview
        XCTAssertEqual(preview.count, 600)
        XCTAssertEqual(preview.split(separator: "\n").map(\.count), [250, 250, 98])
    }

    // MARK: Lists

    func testRecentPagesNewestFirst() throws {
        let clips = try (1...5).map { try copy("clip \($0)") }
        XCTAssertEqual(try store.recent(), clips.reversed())
        let firstPage = try store.recent(limit: 2)
        XCTAssertEqual(firstPage.map(\.preview), ["clip 5", "clip 4"])
        let secondPage = try store.recent(limit: 2, beforeSeq: firstPage.last?.id)
        XCTAssertEqual(secondPage.map(\.preview), ["clip 3", "clip 2"])
        XCTAssertEqual(try store.recent(limit: 2, beforeSeq: secondPage.last?.id).map(\.preview), ["clip 1"])
        XCTAssertEqual(try store.recent(limit: 0), [])
    }

    func testSecondMostRecentIsRowTwo() throws {
        XCTAssertNil(try store.secondMostRecent())
        try copy("only")
        XCTAssertNil(try store.secondMostRecent())
        let previous = try copy("previous\n")
        try copy("current")

        let second = try XCTUnwrap(store.secondMostRecent())
        XCTAssertEqual(second.summary, previous)
        XCTAssertEqual(second.body, "previous\n")
    }

    func testPrefixStackRunsOldestToNewest() throws {
        let clips = try ["a", "b\n", "c", "d"].map { try copy($0) }

        let stack = try store.prefixStack(throughSeq: clips[1].id)
        XCTAssertEqual(stack.map(\.body), ["b\n", "c", "d"])
        XCTAssertEqual(stack.map(\.summary), Array(clips[1...]))
        XCTAssertEqual(try store.prefixStack(throughSeq: clips[3].id).map(\.body), ["d"])
        XCTAssertEqual(try store.prefixStack(throughSeq: clips[3].id + 1).count, 0)
    }

    func testBumpMovesOlderClipToTopAndKeepsItsSourceApp() throws {
        let first = try copy("first needle", from: "Safari")
        let second = try copy("second", from: "Xcode")
        let third = try copy("third", from: "Terminal")

        let bumped = try XCTUnwrap(store.bumpToMostRecent(contentHash: first.contentHash, nowMs: tick()))
        XCTAssertEqual(try store.recent(), [bumped, third, second])
        XCTAssertGreaterThan(bumped.id, third.id)
        XCTAssertEqual(bumped.sourceAppName, "Safari")
        XCTAssertEqual(bumped.sourceBundleID, "com.example.Safari")
        XCTAssertEqual(bumped.firstCopiedAtMs, first.firstCopiedAtMs)
        XCTAssertEqual(bumped.lastCopiedAtMs, clock)
        XCTAssertEqual(try store.totalClipCount(), 3)
        XCTAssertEqual(try store.search(query: "needle").items, [bumped])
        try assertDatabaseIsSound()

        // A clip that is already on top stays as it is, and no event is added.
        XCTAssertEqual(try store.bumpToMostRecent(contentHash: first.contentHash, nowMs: tick()), bumped)
        XCTAssertEqual(try rawRows("SELECT count(*) FROM copy_event"), [["4"]])
        XCTAssertNil(try store.bumpToMostRecent(contentHash: Data(count: 32)))
    }

    // MARK: Search

    func testSearchFindsSubstringsInsideWords() throws {
        let branch = try copy("git checkout feature_18745_fix")
        let russian = try copy("Отчёт после экспорта данных")
        try copy("unrelated")

        XCTAssertEqual(try store.search(query: "ture_18745").items, [branch])
        XCTAssertEqual(try store.search(query: "FEATURE_18745").items, [branch])
        XCTAssertEqual(try store.search(query: "порт").items, [russian])
        XCTAssertEqual(try store.search(query: "ЭКСПОРТ").items, [russian])
        XCTAssertEqual(try store.search(query: "18745 checkout").items, [branch])
        XCTAssertEqual(try store.search(query: "18745 missing").items, [])
        XCTAssertEqual(try store.search(query: "   ").items.count, 3)
    }

    func testSearchMixesLongAndShortTerms() throws {
        let token = try copy("apple_id_token")
        try copy("apple pie")
        try copy("valid idea")

        XCTAssertEqual(try store.search(query: "apple id").items, [token])
        XCTAssertEqual(try store.search(query: "ID apple").items, [token])
        XCTAssertEqual(try store.search(query: "apple id zz").items, [])
    }

    func testSearchWithOnlyShortTerms() throws {
        try copy("apple_id_token")
        try copy("IDENTITY")
        try copy("Да, конечно")
        try copy("zzz")

        XCTAssertEqual(try found("id"), ["IDENTITY", "apple_id_token"])
        XCTAssertEqual(try found("a"), ["apple_id_token"])
        // Latin "f" sits on the key of Cyrillic "а".
        XCTAssertEqual(try found("f"), ["Да, конечно"])
        XCTAssertEqual(try found("да"), ["Да, конечно"])
        XCTAssertEqual(try found("id to"), ["apple_id_token"])
        XCTAssertEqual(try found("qq"), [])
        XCTAssertEqual(try store.search(query: "z", limit: 1, beforeSeq: nil).items.count, 1)
    }

    func testSearchStopsAtLimitAndPages() throws {
        try (1...7).forEach { try copy("note \($0) xy") }
        for query in ["note", "xy", "note xy"] {
            let firstPage = try store.search(query: query, limit: 3).items
            XCTAssertEqual(firstPage.map(\.preview), ["note 7 xy", "note 6 xy", "note 5 xy"], query)
            let secondPage = try store.search(query: query, limit: 3, beforeSeq: firstPage.last?.id).items
            XCTAssertEqual(secondPage.map(\.preview), ["note 4 xy", "note 3 xy", "note 2 xy"], query)
        }
    }

    func testSearchTreatsQuerySyntaxAsPlainText() throws {
        let clip = try copy(#"say "hi" AND (run) col:x -flag a*b"#)
        for query in [#""hi""#, "AND", "(run)", "col:x", "-flag", "a*b", #"say "hi" AND"#, #"""#] {
            XCTAssertEqual(try store.search(query: query).items, [clip], query)
        }
        for query in ["\"\"\"", "NOT run*", "OR", "NEAR(say hi)", "body:say", "^say", "x\0y", "{say}"] {
            XCTAssertNoThrow(try store.search(query: query), query)
        }
        XCTAssertEqual(try found("say\0run"), [clip.preview])
    }

    func testSearchFallsBackToOtherKeyboardLayout() throws {
        let greeting = try copy("Привет! Посмотри, пожалуйста, отчёт")
        let hello = try copy("Hello world")

        var result = try store.search(query: "ghbdtn")
        XCTAssertEqual(result.items, [greeting])
        XCTAssertTrue(result.usedLayoutFallback)
        XCTAssertEqual(result.translatedQuery, "привет")

        result = try store.search(query: "руддщ цщкдв")
        XCTAssertEqual(result.items, [hello])
        XCTAssertTrue(result.usedLayoutFallback)
        XCTAssertEqual(result.translatedQuery, "hello world")

        // Short translated terms work too: "gj" → "по".
        XCTAssertEqual(try store.search(query: "ghbdtn gj").items, [greeting])

        result = try store.search(query: "hello")
        XCTAssertEqual(result.items, [hello])
        XCTAssertFalse(result.usedLayoutFallback)
        XCTAssertEqual(result.translatedQuery, "руддщ")

        result = try store.search(query: "12345")
        XCTAssertEqual(result.items, [])
        XCTAssertFalse(result.usedLayoutFallback)
        XCTAssertNil(result.translatedQuery)
    }

    func testSearchRanksTypedMatchesBeforeFallbackMatches() throws {
        let typed = try copy("fix typo ghbdtn in the commit message")
        let both = try copy("ghbdtn means привет")
        let fallback = try copy("Привет, мир")

        let result = try store.search(query: "ghbdtn")
        XCTAssertEqual(result.items, [both, typed, fallback])
        XCTAssertTrue(result.usedLayoutFallback)

        // Fallback matches fill only the room that typed matches leave.
        XCTAssertEqual(try store.search(query: "ghbdtn", limit: 2).items, [both, typed])
        XCTAssertEqual(try store.search(query: "ghbdtn", limit: 3).items, [both, typed, fallback])
    }

    func testSearchPagesThroughTypedThenFallbackMatches() throws {
        try (1...9).forEach { try copy($0.isMultiple(of: 2) ? "ghbdtn typed \($0)" : "привет мир \($0)") }
        let expected = [8, 6, 4, 2].map { "ghbdtn typed \($0)" } + [9, 7, 5, 3, 1].map { "привет мир \($0)" }

        for limit in 1...10 {
            var previews: [String] = []
            var cursor: Int64?
            while true {
                let page = try store.search(query: "ghbdtn", limit: limit, beforeSeq: cursor).items
                guard let last = page.last else { break }
                XCTAssertLessThanOrEqual(page.count, limit)
                previews += page.map(\.preview)
                cursor = last.id
            }
            XCTAssertEqual(previews, expected, "limit \(limit)")
        }
    }

    // MARK: Permanent delete

    func testPermanentDeleteErasesClipFromTablesIndexAndDisk() throws {
        let secret = "hunter2-token-7f3a9c1e5b"
        let kept = try copy("keep this one", from: "Notes")
        try copy("password: \(secret)", from: "Passwords")
        let small = try copy("password: \(secret)", from: "Safari")
        let large = try copy(String(repeating: "filler ", count: 14_000) + secret, from: "Passwords")
        XCTAssertEqual(try store.search(query: "7f3a9c1e").items, [large, small])
        XCTAssertTrue(try databaseFilesContain(secret))

        XCTAssertTrue(try store.deletePermanently(contentHash: small.contentHash, nowMs: tick()))
        XCTAssertTrue(try store.deletePermanently(contentHash: large.contentHash, nowMs: clock))

        XCTAssertEqual(try fileSize(suffix: "-wal"), 0)
        XCTAssertFalse(try databaseFilesContain(secret))
        XCTAssertEqual(try store.recent(), [kept])
        XCTAssertEqual(try store.search(query: "7f3a9c1e").items, [])
        XCTAssertEqual(try store.search(query: "password").items, [])
        XCTAssertNil(try store.fetchBody(contentHash: small.contentHash))
        XCTAssertEqual(try store.totalClipCount(), 1)
        // Events stay as tombstones: no hash, no source app.
        let tombstone = [String(clock), "", nil, nil]
        XCTAssertEqual(
            try rawRows("SELECT deleted_at_ms, hex(content_hash), source_bundle_id, source_app_name FROM copy_event ORDER BY seq"),
            [[nil, kept.contentHash.hex, "com.example.Notes", "Notes"], tombstone, tombstone, tombstone])
        try assertDatabaseIsSound()

        XCTAssertFalse(try store.deletePermanently(contentHash: small.contentHash))

        // The same text can come back later as a brand-new clip.
        let again = try copy("password: \(secret)", from: "Safari")
        XCTAssertEqual(again.firstCopiedAtMs, clock)
        XCTAssertEqual(try store.recent(), [again, kept])
        XCTAssertEqual(try store.search(query: "7f3a9c1e").items, [again])
        try assertDatabaseIsSound()
    }

    func testSearchIndexStaysConsistentThroughEveryKindOfChange() throws {
        let one = try copy("one shared-word")
        let two = try copy("two shared-word\n")
        try assertDatabaseIsSound()
        try copy("one shared-word", from: "Terminal")
        try assertDatabaseIsSound()
        try store.bumpToMostRecent(contentHash: two.contentHash, nowMs: tick())
        try assertDatabaseIsSound()
        try copy(String(repeating: "большой текст ", count: 4000) + "shared-word")
        try assertDatabaseIsSound()
        try store.deletePermanently(contentHash: one.contentHash, nowMs: tick())
        try assertDatabaseIsSound()
        try copy("one shared-word")
        try assertDatabaseIsSound()

        XCTAssertEqual(try found("shared-word").count, 3)
        XCTAssertEqual(try found("one shared"), ["one shared-word"])
        XCTAssertEqual(try rawRows("SELECT count(*) FROM clip_fts"), [["3"]])
    }

    // MARK: Files

    func testFilesArePrivate() throws {
        try copy("anything")
        XCTAssertEqual(try mode(of: directory.path), 0o700)
        for suffix in ["", "-wal", "-shm"] {
            XCTAssertEqual(try mode(of: url.path + suffix), 0o600, "History.sqlite3\(suffix)")
        }
    }

    func testLoosePermissionsOfExistingDatabaseAreFixed() throws {
        try copy("anything")
        store = nil
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        store = try ClipboardStore(url: url)
        XCTAssertEqual(try mode(of: url.path), 0o600)
    }

    func testHistoryAndDeviceIDSurviveReopen() throws {
        try copy("before reopen")
        let deviceID = try XCTUnwrap(rawRows("SELECT hex(value) FROM meta WHERE key = 'device_id'").first?.first ?? nil)
        XCTAssertEqual(deviceID.count, 32)

        store = nil
        store = try ClipboardStore(url: url)
        try copy("after reopen")

        XCTAssertEqual(try store.recent().map(\.preview), ["after reopen", "before reopen"])
        XCTAssertEqual(try found("reopen").count, 2)
        XCTAssertEqual(try rawRows("SELECT DISTINCT hex(device_id) FROM copy_event"), [[deviceID]])
        XCTAssertEqual(try rawRows("SELECT count(DISTINCT uuid), min(length(uuid)) FROM copy_event"), [["2", "16"]])
        XCTAssertEqual(try rawRows("PRAGMA user_version"), [["1"]])
        XCTAssertEqual(try rawRows("PRAGMA journal_mode"), [["wal"]])
    }

    func testNewerSchemaIsRefused() throws {
        store = nil
        try rawRows("PRAGMA user_version = 99")
        XCTAssertThrowsError(try ClipboardStore(url: url))
    }

    // MARK: Async API

    func testAsyncAPI() async throws {
        let store = try XCTUnwrap(self.store)
        let result = try await store.recordCopy(text: "async first", sourceBundleID: nil, sourceAppName: "Notes")
        guard case .stored(let first) = result else { return XCTFail("not stored") }
        try await store.recordCopy(text: "async second", sourceBundleID: nil, sourceAppName: nil)

        let search = try await store.search(query: "async")
        XCTAssertEqual(search.items.map(\.preview), ["async second", "async first"])
        let previous = try await store.secondMostRecent()
        XCTAssertEqual(previous?.body, "async first")
        let bumped = try await store.bumpToMostRecent(contentHash: first.contentHash)
        let recent = try await store.recent(limit: 1)
        XCTAssertEqual(recent, [try XCTUnwrap(bumped)])
        let stack = try await store.prefixStack(throughSeq: 0)
        XCTAssertEqual(stack.map(\.body), ["async second", "async first"])
        let body = try await store.fetchBody(contentHash: first.contentHash)
        XCTAssertEqual(body, "async first")
        let deleted = try await store.deletePermanently(contentHash: first.contentHash)
        XCTAssertTrue(deleted)
        let count = try await store.totalClipCount()
        XCTAssertEqual(count, 1)
    }

    func testCancelledTaskCancelsItsRead() async throws {
        let store = try XCTUnwrap(self.store)
        try await store.recordCopy(text: "something", sourceBundleID: nil, sourceAppName: nil)

        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await store.search(query: "some")
        }
        do {
            _ = try await task.value
            XCTFail("a cancelled search must not return a result")
        } catch is CancellationError {}

        // Cancelling one read, or cancelling when nothing runs, leaves the store usable.
        store.cancelReads()
        let search = try await store.search(query: "some")
        XCTAssertEqual(search.items.count, 1)
    }

    // MARK: Helpers

    private func tick() -> Int64 {
        clock += 1000
        return clock
    }

    private func record(_ text: String, from app: String? = "Notes") throws -> ClipboardCaptureResult {
        try store.recordCopy(text: text, sourceBundleID: app.map { "com.example.\($0)" }, sourceAppName: app,
                             nowMs: tick())
    }

    @discardableResult
    private func copy(_ text: String, from app: String? = "Notes") throws -> ClipboardClipSummary {
        guard case .stored(let summary) = try record(text, from: app) else {
            throw TestFailure(message: "the text was not stored")
        }
        return summary
    }

    private func found(_ query: String) throws -> [String] {
        try store.search(query: query).items.map(\.preview)
    }

    /// Checks the search index against the clips, the foreign keys, and the file structure.
    private func assertDatabaseIsSound(file: StaticString = #filePath, line: UInt = #line) throws {
        try rawRows("INSERT INTO clip_fts(clip_fts, rank) VALUES ('integrity-check', 1)")
        XCTAssertEqual(try rawRows("PRAGMA foreign_key_check"), [], file: file, line: line)
        XCTAssertEqual(try rawRows("PRAGMA integrity_check"), [["ok"]], file: file, line: line)
        XCTAssertEqual(try rawRows("SELECT count(*) FROM clip c LEFT JOIN copy_event e ON e.seq = c.last_seq "
                                   + "WHERE e.content_hash IS NOT c.content_hash"), [["0"]], file: file, line: line)
    }

    /// Runs SQL on a connection of its own and returns every row as text.
    @discardableResult
    private func rawRows(_ sql: String) throws -> [[String?]] {
        var db: OpaquePointer?
        defer { sqlite3_close_v2(db) }
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
            throw TestFailure(message: "cannot open the test database")
        }
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw TestFailure(message: String(cString: sqlite3_errmsg(db)))
        }
        var rows: [[String?]] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                rows.append((0..<sqlite3_column_count(statement)).map { column in
                    sqlite3_column_text(statement, column).map { String(cString: $0) }
                })
            case SQLITE_DONE:
                return rows
            default:
                throw TestFailure(message: String(cString: sqlite3_errmsg(db)))
            }
        }
    }

    private func databaseFilesContain(_ text: String) throws -> Bool {
        try ["", "-wal"].contains { suffix in
            let path = url.path + suffix
            guard FileManager.default.fileExists(atPath: path) else { return false }
            return try Data(contentsOf: URL(fileURLWithPath: path)).range(of: Data(text.utf8)) != nil
        }
    }

    private func fileSize(suffix: String) throws -> Int? {
        try FileManager.default.attributesOfItem(atPath: url.path + suffix)[.size] as? Int
    }

    private func mode(of path: String) throws -> Int? {
        try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int
    }
}

final class KeyboardLayoutFallbackTests: XCTestCase {
    func testEnglishKeysToRussian() {
        XCTAssertEqual(KeyboardLayoutFallback.translate("ghbdtn"), "привет")
        XCTAssertEqual(KeyboardLayoutFallback.translate("ghbdtn vbh"), "привет мир")
        XCTAssertEqual(KeyboardLayoutFallback.translate("Ghbdtn? VBH/"), "Привет, МИР.")
        XCTAssertEqual(KeyboardLayoutFallback.translate("j,]zdktybt"), "объявление")
        XCTAssertEqual(KeyboardLayoutFallback.translate("[jhjij 'nj t` ;lfnm .vjh"), "хорошо это её ждать юмор")
        XCTAssertEqual(KeyboardLayoutFallback.translate("{JHJIJ \"NJ T~ :LFNM >VJH <"), "ХОРОШО ЭТО ЕЁ ЖДАТЬ ЮМОР Б")
        XCTAssertEqual(KeyboardLayoutFallback.translate("ntcn-123_ok"), "тест-123_щл")
    }

    func testRussianKeysToEnglish() {
        XCTAssertEqual(KeyboardLayoutFallback.translate("руддщ"), "hello")
        XCTAssertEqual(KeyboardLayoutFallback.translate("Руддщб ЦЩКДВ"), "Hello, WORLD")
        XCTAssertEqual(KeyboardLayoutFallback.translate("гыук\"ьфшдюсщь"), "user@mail.com")
        XCTAssertEqual(KeyboardLayoutFallback.translate("зфер.ещ.ашду №1"), "path/to/file #1")
        XCTAssertEqual(KeyboardLayoutFallback.translate("ырщц ащщхъж"), "show foo[];")
    }

    func testEveryKeyRoundTrips() {
        let keys = "`qwertyuiop[]asdfghjkl;'zxcvbnm,./ ~QWERTYUIOP{}ASDFGHJKL:\"ZXCVBNM<>? @#$^&| 0123456789-=_+!%*()"
        let russian = KeyboardLayoutFallback.translate(keys)
        XCTAssertEqual(russian, "ёйцукенгшщзхъфывапролджэячсмитьбю. ЁЙЦУКЕНГШЩЗХЪФЫВАПРОЛДЖЭЯЧСМИТЬБЮ, \"№;:?/ 0123456789-=_+!%*()")
        XCTAssertEqual(russian.flatMap(KeyboardLayoutFallback.translate), keys)
    }

    func testNothingToTranslate() {
        for text in ["", "   ", "12345", "...", "[];',./", "git привет", "приветhello", "გამარჯობა"] {
            XCTAssertNil(KeyboardLayoutFallback.translate(text), text)
        }
    }
}

private struct TestFailure: Error {
    let message: String
}

private extension Data {
    var hex: String { map { String(format: "%02X", $0) }.joined() }
}
