#if SWIFT_PACKAGE
import CSQLite
#else
import SQLite3
#endif
import Foundation

/// Counts matching, non-deleted messages across all locally indexed accounts.
/// The caller should label a partial result and never replace a verified count
/// with an unavailable or incomplete zero.
public struct MailReminderCount: Sendable, Equatable {
    public let count: Int
    public let missingReminderFile: Bool
    public let unmatchedReminders: Int
    public var partial: Bool { missingReminderFile || unmatchedReminders > 0 }
}

public enum MailIndexError: Error, Equatable, LocalizedError {
    case unavailable, busy, unsupportedIndex, invalidReminderFile, missingReminderMetadata

    public var errorDescription: String? {
        switch self {
        case .unavailable: return "Check access to the selected Apple Mail data folder."
        case .busy: return "Apple Mail is updating its index. Retry shortly."
        case .unsupportedIndex: return "This Apple Mail index format is unsupported."
        case .invalidReminderFile: return "Apple Mail's reminder data is unreadable or has changed format."
        case .missingReminderMetadata: return "No Apple Mail reminder metadata is available."
        }
    }
}

/// An opt-in, read-only adapter for the observed MailData format. Apple's files
/// are private implementation details. No account credentials or mail contents
/// are read. Run off the main thread and only for a directory the user chose.
public enum MailIndexReader {
    private static let reminderFile = "EMUbiquitouslyPersistedDictionary-com.apple.mail.remindMe.plist"

    private enum Message: Hashable {
        case hash(Int64), global(Int64), row(Int64)
    }

    public static func read(mailData: URL) throws -> MailReminderCount {
        guard mailData.isFileURL, ["", "localhost"].contains(mailData.host ?? "") else {
            throw MailIndexError.unavailable
        }
        let directory = mailData.resolvingSymlinksInPath()
        let keys = try reminderKeys(at: directory.appendingPathComponent(reminderFile))
        // Preserve the physical path. On Darwin, file URLs may turn /private/var
        // back into a symlink, which SQLite correctly rejects with NOFOLLOW.
        guard let resolved = realpath(directory.path, nil) else { throw MailIndexError.unavailable }
        defer { free(resolved) }
        let path = String(cString: resolved) + "/Envelope Index"
        var handle: OpaquePointer?
        let result = sqlite3_open_v2(path, &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOFOLLOW, nil)
        defer { sqlite3_close(handle) }
        guard result == SQLITE_OK, let db = handle else { throw MailIndexError.unavailable }
        sqlite3_busy_timeout(db, 1_000)
        let begin = "PRAGMA trusted_schema=OFF; PRAGMA query_only=ON; BEGIN;"
        guard sqlite3_exec(db, begin, nil, nil, nil) == SQLITE_OK else { throw failure(db) }
        // Check the physical tables and fields in the same snapshot as the
        // counts. A view or generated replacement can otherwise confirm zero.
        try rows(db, """
            SELECT (SELECT count(*) FROM pragma_table_list
                    WHERE schema='main' AND type='table'
                      AND name COLLATE NOCASE IN ('messages','message_global_data')),
                   (SELECT count(*) FROM pragma_table_xinfo('messages', 'main')
                    WHERE hidden=0 AND name COLLATE NOCASE IN ('message_id','global_message_id','deleted','flags')),
                   (SELECT count(*) FROM pragma_table_xinfo('message_global_data', 'main')
                    WHERE hidden=0 AND name='read_later_date' COLLATE NOCASE)
            """) { row in
            guard try integer(row, 0) == 2, try integer(row, 1) == 4, try integer(row, 2) == 1 else {
                throw MailIndexError.unsupportedIndex
            }
        }

        // Closing the read-only connection ends the read transaction.
        var messages = Set<Message>()
        let dated = """
            SELECT m.message_id, m.global_message_id, m.ROWID, g.read_later_date, m.deleted, m.flags
            FROM main.message_global_data g JOIN main.messages m ON m.global_message_id = g.ROWID
            WHERE g.read_later_date > 0 OR g.read_later_date < 0
            """
        try rows(db, dated) { row in
            guard try isActive(row, deleted: 4, flags: 5) else { return }
            guard [SQLITE_INTEGER, SQLITE_FLOAT].contains(sqlite3_column_type(row, 3)) else {
                throw MailIndexError.unsupportedIndex
            }
            let hash = try integer(row, 0)
            let global = try integer(row, 1)
            if hash != 0 { messages.insert(.hash(hash)) }
            else if global > 0 { messages.insert(.global(global)) }
            else { messages.insert(.row(try integer(row, 2))) }
        }
        guard let keys else {
            guard !messages.isEmpty else { throw MailIndexError.missingReminderMetadata }
            return MailReminderCount(count: messages.count, missingReminderFile: true, unmatchedReminders: 0)
        }

        // Keys are signed 64-bit message hashes, not row IDs. Bind them as
        // integers, in batches below SQLite's historical variable limit.
        let ids = Array(keys)
        for offset in stride(from: 0, to: ids.count, by: 400) {
            let batch = ids[offset...].prefix(400)
            let placeholders = Array(repeating: "?", count: batch.count).joined(separator: ",")
            let matching = """
                SELECT message_id, deleted, flags FROM main.messages
                WHERE message_id IN (\(placeholders))
                """
            try rows(db, matching, parameters: batch) { row in
                guard try isActive(row, deleted: 1, flags: 2) else { return }
                messages.insert(.hash(try integer(row, 0)))
            }
        }
        let unmatched = keys.lazy.filter { !messages.contains(.hash($0)) }.count
        return MailReminderCount(count: messages.count, missingReminderFile: false, unmatchedReminders: unmatched)
    }

    private static func reminderKeys(at url: URL) throws -> Set<Int64>? {
        let data: Data
        do {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true else {
                throw MailIndexError.invalidReminderFile
            }
            data = try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return nil
        } catch let error as MailIndexError { throw error }
        catch { throw MailIndexError.unavailable }

        typealias Dictionary = [String: Any]
        guard let root = try? PropertyListSerialization.propertyList(from: data, format: nil) as? Dictionary,
              let entries = (root["data"] ?? root) as? Dictionary else {
            throw MailIndexError.invalidReminderFile
        }
        func deleted(_ entry: Dictionary) -> Bool {
            (entry["deleted"] as? Bool) == true || (entry["isDeleted"] as? Bool) == true
        }
        var keys = Set<Int64>()
        for (name, raw) in entries {
            guard let id = Int64(name), let entry = raw as? Dictionary else {
                throw MailIndexError.invalidReminderFile
            }
            guard id != 0, !deleted(entry) else { continue }
            guard let payload = (entry["value"] ?? entry) as? Dictionary else {
                throw MailIndexError.invalidReminderFile
            }
            if !payload.isEmpty && !deleted(payload) { keys.insert(id) }
        }
        return keys
    }

    // SQLite's bitwise operators coerce nonnumeric text to zero, and WHERE
    // silently drops NULL. Neither is evidence of a valid deletion state.
    private static func isActive(_ row: OpaquePointer, deleted: Int32, flags: Int32) throws -> Bool {
        try integer(row, deleted) == 0 && (integer(row, flags) & 2) == 0
    }

    private static func integer(_ row: OpaquePointer, _ index: Int32) throws -> Int64 {
        guard sqlite3_column_type(row, index) == SQLITE_INTEGER else { throw MailIndexError.unsupportedIndex }
        return sqlite3_column_int64(row, index)
    }

    private static func rows(_ db: OpaquePointer, _ sql: String, parameters: ArraySlice<Int64> = [],
                             visit: (OpaquePointer) throws -> Void) throws {
        var prepared: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &prepared, nil) == SQLITE_OK, let statement = prepared else {
            throw failure(db)
        }
        defer { sqlite3_finalize(statement) }
        for (index, id) in parameters.enumerated() {
            guard sqlite3_bind_int64(statement, Int32(index + 1), id) == SQLITE_OK else { throw failure(db) }
        }
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: try visit(statement)
            case SQLITE_DONE: return
            default: throw failure(db)
            }
        }
    }

    private static func failure(_ db: OpaquePointer) -> MailIndexError {
        switch sqlite3_errcode(db) {
        case SQLITE_BUSY, SQLITE_LOCKED: return .busy
        case SQLITE_ERROR, SQLITE_CORRUPT, SQLITE_NOTADB, SQLITE_SCHEMA: return .unsupportedIndex
        default: return .unavailable
        }
    }
}
