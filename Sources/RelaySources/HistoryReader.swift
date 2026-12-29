import ArchiveEngine
import ArchiveProbe
import CSQLite
import Foundation

/// Paginate one explicitly selected store. Use the returned cursor only within
/// this pass. Later scans start at zero to catch edits and delayed iCloud sync.
public enum HistoryReader {
    public static func scan(kind: ArchiveKind, database: URL, since: Date, after: Int64, limit: Int) throws -> HistoryPage {
        guard after >= 0, limit > 0, since.timeIntervalSinceReferenceDate.isFinite else {
            throw ArchiveProbeError.unsupportedSchema
        }
        return try ArchiveProbe.withDatabase(database) { db in
            let store = HistoryStore(db: db)
            let query: HistoryQuery
            switch kind {
            case .message: query = try store.messages()
            case .call: query = try store.calls()
            case .voicemail: query = try store.voicemail()
            }
            return try store.read(query, since: since, after: after, limit: min(limit, 500))
        }
    }
}

struct HistoryQuery {
    let sql: String
    let decode: (HistoryRow) -> HistoryRecord?
}

struct HistoryStore {
    let db: OpaquePointer

    // All table and column identifiers come from fixed adapter definitions.
    func columns(_ table: String, requiring required: Set<String> = []) throws -> Set<String> {
        let sql = """
            SELECT lower(c.name), c.hidden
            FROM pragma_table_list AS t, pragma_table_xinfo('\(table)', 'main') AS c
            WHERE t.schema='main' AND t.type='table' AND t.name='\(table)' COLLATE NOCASE
            """
        var columns = Set<String>()
        try rows(sql) { stmt in
            guard let raw = sqlite3_column_text(stmt, 0) else { throw ArchiveProbeError.unsupportedSchema }
            let name = String(cString: raw)
            guard name != "_rowid_" else { throw ArchiveProbeError.unsupportedSchema }
            if sqlite3_column_int(stmt, 1) == 0 { columns.insert(name) }
            else if ["zissensitive", "zdatedeleted", "zmailboxtype", "date_retracted", "is_deleted"].contains(name) {
                throw ArchiveProbeError.unsupportedSchema
            }
        }
        guard required.isSubset(of: columns) else { throw ArchiveProbeError.unsupportedSchema }
        return columns
    }

    func read(_ query: HistoryQuery, since: Date, after: Int64, limit: Int) throws -> HistoryPage {
        let sql = query.sql + " ORDER BY m._rowid_ LIMIT ?3"
        var records: [HistoryRecord] = []
        var skipped = 0, last = after, hasMore = false
        try rows(sql, bind: { stmt in
            sqlite3_bind_int64(stmt, 1, after) == SQLITE_OK &&
            sqlite3_bind_double(stmt, 2, since.timeIntervalSinceReferenceDate) == SQLITE_OK &&
            sqlite3_bind_int(stmt, 3, Int32(limit + 1)) == SQLITE_OK
        }) { stmt in
            if records.count + skipped == limit { hasMore = true; return }
            let row = HistoryRow(stmt: stmt)
            guard let key = row.int(0), key > last else { throw ArchiveProbeError.unsupportedSchema }
            last = key
            if let value = query.decode(row), value.date >= since { records.append(value) }
            else { skipped += 1 }
        }
        return HistoryPage(records: records, next: hasMore ? last : nil, skipped: skipped)
    }

    private func rows(_ sql: String, bind: (OpaquePointer) -> Bool = { _ in true },
                      row: (OpaquePointer) throws -> Void) throws {
        var value: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &value, nil) == SQLITE_OK, let stmt = value else {
            throw ArchiveProbe.failure(db)
        }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_stmt_readonly(stmt) == 1, bind(stmt) else { throw ArchiveProbeError.unsupportedSchema }
        while true {
            switch sqlite3_step(stmt) {
            case SQLITE_ROW: try row(stmt)
            case SQLITE_DONE: return
            default: throw ArchiveProbe.failure(db)
            }
        }
    }
}

struct HistoryRow {
    let stmt: OpaquePointer

    func int(_ i: Int32) -> Int64? {
        sqlite3_column_type(stmt, i) == SQLITE_INTEGER ? sqlite3_column_int64(stmt, i) : nil
    }
    func bool(_ i: Int32) -> Bool? {
        guard let n = int(i), n == 0 || n == 1 else { return nil }
        return n == 1
    }
    func number(_ i: Int32) -> Double? {
        guard [SQLITE_INTEGER, SQLITE_FLOAT].contains(sqlite3_column_type(stmt, i)) else { return nil }
        let n = sqlite3_column_double(stmt, i)
        return n.isFinite ? n : nil
    }
    func date(_ i: Int32) -> Date? {
        guard let seconds = number(i), seconds > 0, seconds < Date.distantFuture.timeIntervalSinceReferenceDate
        else { return nil }
        return Date(timeIntervalSinceReferenceDate: seconds)
    }
    func text(_ i: Int32, max: Int32 = 4096) -> String? {
        guard sqlite3_column_type(stmt, i) == SQLITE_TEXT, let raw = sqlite3_column_text(stmt, i) else { return nil }
        let n = sqlite3_column_bytes(stmt, i)
        guard n > 0, n <= max,
              let result = String(bytes: UnsafeBufferPointer(start: raw, count: Int(n)), encoding: .utf8),
              !result.contains("\0"), !result.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        return result
    }
    func blob(_ i: Int32, max: Int32 = 2_097_152) -> Data? {
        guard sqlite3_column_type(stmt, i) == SQLITE_BLOB else { return nil }
        let n = sqlite3_column_bytes(stmt, i)
        guard n > 0, n <= max, let raw = sqlite3_column_blob(stmt, i) else { return nil }
        return Data(bytes: raw, count: Int(n))
    }
}

extension Set where Element == String {
    /// Keep column positions stable when an OS version lacks optional fields.
    func select(_ name: String, in table: String = "m", fallback: String = "NULL") -> String {
        contains(name.lowercased()) ? "\(table).\(name)" : fallback
    }
}
