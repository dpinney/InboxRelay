import CSQLite
import Foundation

public struct MessageRows: Codable, Equatable, Sendable {
    public let incomingRows: Int
    public let outgoingRows: Int
}

public struct CallRows: Codable, Equatable, Sendable {
    public let callRows: Int
}

public struct VoicemailRows: Codable, Equatable, Sendable {
    public let storedMessageRows: Int
    /// Type zero has been observed for voicemail. Audio availability is unknown.
    public let typeZeroRows: Int
}

public enum ArchiveProbeError: Error, LocalizedError, Equatable {
    case unavailable, busy, unsupportedSchema

    public var errorDescription: String? {
        switch self {
        case .unavailable: return "Choose an accessible local SQLite database file."
        case .busy: return "The selected database is busy. Retry shortly."
        case .unsupportedSchema: return "The selected database has an unrecognized format."
        }
    }
}

/// Aggregate diagnostics for explicitly selected files. One consistent snapshot
/// per invocation. Row counts may include duplicates, reactions and system events.
public enum ArchiveProbe {
    public static func messages(database: URL) throws -> MessageRows {
        let counts = try measure(database, table: "message", columns: ["guid", "date", "is_from_me"], sql: """
            SELECT count(*),
                   count(CASE WHEN typeof(is_from_me)='integer' AND is_from_me=0 THEN 1 END),
                   count(CASE WHEN typeof(is_from_me)='integer' AND is_from_me=1 THEN 1 END)
              FROM main.message
            """)
        guard counts[0] == counts[1] + counts[2] else { throw ArchiveProbeError.unsupportedSchema }
        return MessageRows(incomingRows: counts[1], outgoingRows: counts[2])
    }

    public static func calls(database: URL) throws -> CallRows {
        let counts = try measure(database, table: "ZCALLRECORD",
            columns: ["Z_PK", "ZUNIQUE_ID", "ZDATE", "ZDURATION", "ZORIGINATED", "ZANSWERED"],
            sql: "SELECT count(*) FROM main.ZCALLRECORD")
        return CallRows(callRows: counts[0])
    }

    public static func voicemails(database: URL) throws -> VoicemailRows {
        let counts = try measure(database, table: "ZSTOREDMESSAGE",
            columns: ["Z_PK", "ZRECORDUUID", "ZDATECREATED", "ZMESSAGETYPE"], sql: """
            SELECT count(*), count(CASE WHEN ZMESSAGETYPE=0 THEN 1 END),
                   count(CASE WHEN typeof(ZMESSAGETYPE)='integer' THEN 1 END)
              FROM main.ZSTOREDMESSAGE
            """)
        guard counts[0] == counts[2] else { throw ArchiveProbeError.unsupportedSchema }
        return VoicemailRows(storedMessageRows: counts[0], typeZeroRows: counts[1])
    }

    private static func measure(_ file: URL, table: String, columns: [String], sql: String) throws -> [Int] {
        try withDatabase(file) { db in
            // Names come exclusively from the three fixed queries above. Reject
            // views, virtual tables, missing columns and computed substitutes.
            let columnList = columns.map { "'\($0)'" }.joined(separator: ",")
            let schema = try aggregates(db, """
                SELECT (SELECT count(*) FROM pragma_table_list
                         WHERE schema='main' AND type='table' AND name='\(table)' COLLATE NOCASE),
                       (SELECT count(*) FROM pragma_table_xinfo('\(table)', 'main')
                         WHERE hidden=0 AND name COLLATE NOCASE IN (\(columnList)))
                """)
            guard schema == [1, columns.count] else { throw ArchiveProbeError.unsupportedSchema }
            return try aggregates(db, sql)
        }
    }

    /// Shared by aggregate diagnostics and the opt-in history readers. The handle is
    /// valid only inside the closure. Each invocation has a single read snapshot.
    package static func withDatabase<T>(_ file: URL, _ body: (OpaquePointer) throws -> T) throws -> T {
        guard file.isFileURL, ["", "localhost"].contains(file.host ?? ""), !file.path.contains("\0"),
              let info = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              info.isRegularFile == true, info.isSymbolicLink != true,
              let parent = realpath(file.deletingLastPathComponent().path, nil)
        else { throw ArchiveProbeError.unavailable }
        defer { free(parent) }
        // Preserve the canonical /private/var prefix on macOS. NOFOLLOW still
        // checks the selected database itself. Read uncheckpointed WAL rows.
        let path = String(cString: parent) + "/" + file.lastPathComponent
        var handle: OpaquePointer?
        let opened = sqlite3_open_v2(path, &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOFOLLOW, nil)
        defer { sqlite3_close(handle) }
        guard opened == SQLITE_OK, let db = handle, sqlite3_db_readonly(db, "main") == 1
        else { throw ArchiveProbeError.unavailable }
        sqlite3_busy_timeout(db, 1_000)
        let setup = "PRAGMA trusted_schema=OFF; PRAGMA query_only=ON; BEGIN;"
        guard sqlite3_exec(db, setup, nil, nil, nil) == SQLITE_OK else { throw failure(db) }

        return try body(db)
    }

    private static func aggregates(_ db: OpaquePointer, _ sql: String) throws -> [Int] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement
        else { throw failure(db) }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_stmt_readonly(statement) == 1, sqlite3_step(statement) == SQLITE_ROW
        else { throw failure(db) }
        let counts = try (0..<sqlite3_column_count(statement)).map { index -> Int in
            guard sqlite3_column_type(statement, index) == SQLITE_INTEGER,
                  let n = Int(exactly: sqlite3_column_int64(statement, index)), n >= 0
            else { throw ArchiveProbeError.unsupportedSchema }
            return n
        }
        guard sqlite3_step(statement) == SQLITE_DONE else { throw failure(db) }
        return counts
    }

    package static func failure(_ db: OpaquePointer) -> ArchiveProbeError {
        switch sqlite3_errcode(db) {
        case SQLITE_BUSY, SQLITE_LOCKED: return .busy
        case SQLITE_CANTOPEN, SQLITE_IOERR, SQLITE_READONLY, SQLITE_PERM: return .unavailable
        default: return .unsupportedSchema
        }
    }
}
