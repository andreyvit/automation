import Foundation
import SQLite3

/// One durable record per confirmation. The caller binds scope to server + installation,
/// checks the current bot route before sending, and removes only on receipt or discard.
public actor PhotoOutbox {
    public static let shared = PhotoOutbox()

    public struct Item: Sendable, Equatable {
        public static let label = "Photo attached."
        public let scope, botID, threadID, commandID, messageID, wrappedText: String
        public let createdAt: Date
        public let failed: Bool
        public let retryAfter: Date?

        public func turn() -> VoiceTurn {
            VoiceTurn(id: messageID, role: .user, botId: botID, fullText: Self.label,
                      spokenText: Self.label, createdAt: createdAt, userMessageId: messageID)
        }

        fileprivate var key: [Binding] { [.text(scope), .text(botID), .text(threadID), .text(messageID)] }
    }

    private enum Failure: Error { case storage, missing, invalid }
    private let directory: URL

    public init(directory: URL = URL.applicationSupportDirectory.appendingPathComponent("PhotoOutbox")) {
        self.directory = directory
    }

    /// The composer already normalized the JPEG. Never re-encode it or rebuild the
    /// voice header on retry: the server checks the entire payload for idempotency.
    public func enqueue(scope: String, botID: String, threadID: String, jpeg: Data, createdAt: Date) throws -> Item {
        guard !scope.isEmpty, !botID.isEmpty, !threadID.isEmpty, createdAt.timeIntervalSinceReferenceDate.isFinite
        else { throw Failure.invalid }
        guard !jpeg.isEmpty, jpeg.count <= 4 * 1024 * 1024 else { throw PhotoSendError.invalidImage }
        let item = Item(scope: scope, botID: botID, threadID: threadID,
                        commandID: "cmd-" + UUID().uuidString.lowercased(),
                        messageID: "msg-" + UUID().uuidString.lowercased(),
                        wrappedText: VoicePromptBuilder.wrapUserMessage(Item.label, now: createdAt),
                        createdAt: createdAt, failed: false, retryAfter: nil)
        try execute("""
            INSERT INTO photos(scope, bot, thread, message, command, wrapped, created, jpeg)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            """, item.key + [.text(item.commandID), .text(item.wrappedText), .date(createdAt), .blob(jpeg)])
        return item
    }

    /// FIFO even across clock changes. Never materialize JPEGs for history or queue scans.
    public func items(scope: String) throws -> [Item] {
        var result: [Item] = []
        try execute("""
            SELECT bot, thread, command, message, wrapped, created, failed, retry
            FROM photos WHERE scope = ? ORDER BY sequence
            """, [.text(scope)]) { row in
            func text(_ index: Int32) throws -> String {
                guard let bytes = sqlite3_column_text(row, index) else { throw Failure.storage }
                return String(decoding: UnsafeBufferPointer(start: bytes, count: Int(sqlite3_column_bytes(row, index))),
                              as: UTF8.self)
            }
            let retry = sqlite3_column_type(row, 7) == SQLITE_NULL ? nil :
                Date(timeIntervalSinceReferenceDate: sqlite3_column_double(row, 7))
            result.append(try Item(scope: scope, botID: text(0), threadID: text(1),
                                   commandID: text(2), messageID: text(3), wrappedText: text(4),
                                   createdAt: Date(timeIntervalSinceReferenceDate: sqlite3_column_double(row, 5)),
                                   failed: sqlite3_column_int(row, 6) != 0, retryAfter: retry))
        }
        return result
    }

    private static let match = "scope = ?1 AND bot = ?2 AND thread = ?3 AND message = ?4"

    public func jpeg(for item: Item) throws -> Data {
        var data: Data?
        try execute("SELECT jpeg FROM photos WHERE " + Self.match, item.key) { row in
            guard let bytes = sqlite3_column_blob(row, 0) else { throw Failure.storage }
            data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(row, 0)))
        }
        guard let data else { throw Failure.missing }
        return data
    }

    // Late completions after removal are harmless. Never upsert a stale snapshot.
    public func setFailed(_ failed: Bool, for item: Item) throws {
        try execute("UPDATE photos SET failed = ?5 WHERE " + Self.match, item.key + [.flag(failed)])
    }

    public func setRetryAfter(_ date: Date?, for item: Item) throws {
        try execute("UPDATE photos SET retry = ?5 WHERE " + Self.match, item.key + [.date(date)])
    }

    public func remove(_ item: Item) throws {
        try execute("DELETE FROM photos WHERE " + Self.match, item.key)
    }

    public func clear(scope: String) throws {
        try execute("DELETE FROM photos WHERE scope = ?", [.text(scope)])
    }

    fileprivate enum Binding {
        case text(String), date(Date?), flag(Bool), blob(Data)

        func bind(to statement: OpaquePointer, at index: Int32) throws {
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            let status: Int32
            switch self {
            case .text(let value):
                status = sqlite3_bind_text(statement, index, value, Int32(value.utf8.count), transient)
            case .date(let date?):
                guard date.timeIntervalSinceReferenceDate.isFinite else { throw Failure.invalid }
                status = sqlite3_bind_double(statement, index, date.timeIntervalSinceReferenceDate)
            case .date(nil):
                status = sqlite3_bind_null(statement, index)
            case .flag(let value):
                status = sqlite3_bind_int(statement, index, value ? 1 : 0)
            case .blob(let data):
                status = data.withUnsafeBytes {
                    sqlite3_bind_blob(statement, index, $0.baseAddress, Int32($0.count), transient)
                }
            }
            guard status == SQLITE_OK else { throw Failure.storage }
        }
    }

    // One statement per operation, with SQLite serializing even separate store instances.
    // Keep no open connection or background tasks while idle.
    private func execute(_ sql: String, _ bindings: [Binding],
                         read: (OpaquePointer) throws -> Void = { _ in }) throws {
        var folder = directory
        var attributes: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        var flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
        #if os(iOS)
        attributes[.protectionKey] = FileProtectionType.completeUntilFirstUserAuthentication
        flags |= SQLITE_OPEN_FILEPROTECTION_COMPLETEUNTILFIRSTUSERAUTHENTICATION
        #endif
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: attributes)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)

        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(folder.appendingPathComponent("photos.sqlite").path, &db, flags, nil) == SQLITE_OK,
              sqlite3_busy_timeout(db, 5000) == SQLITE_OK,
              sqlite3_exec(db, """
                PRAGMA secure_delete=ON;
                PRAGMA synchronous=FULL;
                CREATE TABLE IF NOT EXISTS photos(
                    sequence INTEGER PRIMARY KEY, scope TEXT NOT NULL, bot TEXT NOT NULL, thread TEXT NOT NULL,
                    message TEXT UNIQUE NOT NULL, command TEXT NOT NULL, wrapped TEXT NOT NULL,
                    created REAL NOT NULL, failed INTEGER NOT NULL DEFAULT 0, retry REAL, jpeg BLOB NOT NULL
                );
                """, nil, nil, nil) == SQLITE_OK else { throw Failure.storage }
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw Failure.storage }
        guard sqlite3_bind_parameter_count(statement) == bindings.count else { throw Failure.storage }
        for (offset, value) in bindings.enumerated() {
            try value.bind(to: statement, at: Int32(offset + 1))
        }
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: try read(statement)
            case SQLITE_DONE: return
            default: throw Failure.storage
            }
        }
    }
}
