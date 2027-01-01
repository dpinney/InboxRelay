import CSQLite
import Foundation

/// One immutable event, identified consistently across source rescans.
/// Supply an opaque, account-scoped UUID. Never generate it afresh on each scan.
public struct ArchiveEvent: Hashable, Sendable {
    public enum Source: String, Sendable { case message, call, voicemail }

    public let source: Source
    public let id: UUID

    public init(source: Source, id: UUID) {
        self.source = source
        self.id = id
    }

    /// Reuse this exact Message-ID on every attempt and when checking the destination.
    public var messageID: String {
        "<\(source.rawValue).\(id.uuidString.lowercased())@inboxrelay.invalid>"
    }
}

/// A durable work queue for one local writer. Callers fetch content from the
/// original source by ID. No message content or recipient details belong here.
public actor ArchiveLedger {
    public struct Attempt: Equatable, Sendable {
        public let event: ArchiveEvent
        fileprivate let ticket: UUID
    }

    public enum Outcome: Sendable {
        case confirmed
        /// Use only if the write never started or the server explicitly refused it.
        case failedBeforeWrite
        /// Includes a timeout after submission or a response that could not be verified.
        case ambiguous
        /// Explicit permanent rejection of one item. Avoid automatic replays.
        case requiresReview
    }

    public enum Reconciliation: Sendable {
        case found
        /// An inconclusive search or delayed indexing does not establish absence.
        case confirmedAbsent
    }

    public enum Failure: Error, Equatable {
        case invalidDirectory, closed, corruptRecord, staleAttempt, writerBusy
        case sqlite(Int32)
    }

    private let store: LedgerStore

    /// Use a dedicated, private, local directory. Do not synchronize the SQLite files.
    public init(directory: URL) throws {
        guard directory.isFileURL else { throw Failure.invalidDirectory }
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        store = try LedgerStore(path: Self.path(in: directory))
    }

    private static func path(in directory: URL) throws -> String {
        guard directory.isFileURL else { throw Failure.invalidDirectory }
        // macOS temporary directories may use /var as an alias for /private/var.
        // Resolve the selected directory while refusing symlinks at the database file.
        guard let resolved = realpath(directory.path, nil) else { throw Failure.invalidDirectory }
        defer { free(resolved) }
        // Foundation can standardize /private/var back to the /var symlink.
        return String(cString: resolved) + "/archive-ledger.sqlite3"
    }

    public func close() { store.close() }

    /// Replaying a source scan is safe even after an event has been archived.
    @discardableResult
    public func enqueue(_ event: ArchiveEvent) throws -> Bool {
        try store.execute("""
            INSERT INTO events(kind, event_id, stage) VALUES(?, ?, 'queued')
            ON CONFLICT(kind, event_id) DO NOTHING
            """, [event.source.rawValue, event.id.uuidString]) == 1
    }

    /// The claim commits before the caller receives the event. Only one write
    /// may be outstanding. No actor suspension occurs between selection and claim.
    public func claimNext() throws -> Attempt? {
        if try store.hasActiveWriter() { throw Failure.writerBusy }
        guard let event = try store.firstQueued() else { return nil }
        return try claim(event)
    }

    /// A scan rereads private content from the selected source. A missing
    /// source row must never cause a different event to be submitted in its place.
    public func prepare(_ event: ArchiveEvent) throws -> Bool {
        if try store.hasActiveWriter() { throw Failure.writerBusy }
        if let state = try store.stage(of: event) { return state == "queued" }
        return try enqueue(event)
    }

    /// Read one page without allocating any new work. Only confirmed rows
    /// can be skipped. Every other event still goes through prepare and claim.
    public func confirmed(in page: [ArchiveEvent]) throws -> Set<ArchiveEvent> {
        if try store.hasActiveWriter() { throw Failure.writerBusy }
        var result = Set<ArchiveEvent>()
        for event in page where try store.stage(of: event) == "archived" {
            result.insert(event)
        }
        return result
    }

    public func claim(_ event: ArchiveEvent) throws -> Attempt {
        if try store.hasActiveWriter() { throw Failure.writerBusy }
        let claim = Attempt(event: event, ticket: UUID())
        guard try store.execute("""
            UPDATE events SET stage='writing', ticket=?
            WHERE kind=? AND event_id=? AND stage='queued'
            """, [claim.ticket.uuidString, event.source.rawValue, event.id.uuidString]) == 1
        else { throw Failure.staleAttempt }
        return claim
    }

    public func finish(_ claim: Attempt, _ outcome: Outcome) throws {
        switch outcome {
        case .confirmed: try transition(claim, from: "writing", to: "archived")
        case .failedBeforeWrite: try transition(claim, from: "writing", to: "queued")
        case .ambiguous, .requiresReview: try transition(claim, from: "writing", to: "reconcile")
        }
    }

    /// Includes interrupted claims recovered when opening the ledger.
    public func awaitingReconciliation() throws -> [Attempt] {
        try store.interrupted()
    }

    public func reconcile(_ claim: Attempt, _ result: Reconciliation) throws {
        switch result {
        case .found: try transition(claim, from: "reconcile", to: "archived")
        case .confirmedAbsent: try transition(claim, from: "reconcile", to: "queued")
        }
    }

    public struct Totals: Equatable, Sendable {
        public let archived: Int
        public let queued: Int
        public let uncertain: Int
    }

    public struct Pending: Equatable, Sendable {
        public let queued: Int
        public let uncertain: Int
    }

    public func totals() throws -> Totals { try store.totals() }

    public func pendingBySource() throws -> [ArchiveEvent.Source: Pending] { try store.pendingBySource() }

    /// Bounded diagnostic sample, in reverse ledger order, not message-date
    /// order. Open an existing ledger read-only, without creating an empty
    /// replacement or running crash recovery on a pending submission.
    public static func recentConfirmed(in directory: URL, for sources: Set<ArchiveEvent.Source>) throws
        -> [ArchiveEvent.Source: [ArchiveEvent]] {
        let reader = try LedgerStore(path: path(in: directory), inspectOnly: true)
        defer { reader.close() }
        var events: [ArchiveEvent.Source: [ArchiveEvent]] = [:]
        for source in sources {
            events[source] = try reader.recentConfirmed(for: source)
        }
        return events
    }

    private func transition(_ claim: Attempt, from: String, to: String) throws {
        // Rotate a retry to the back so one inaccessible event cannot block the backlog.
        let changes = try store.execute("""
            UPDATE events SET stage=?,
                ticket=CASE WHEN ?='reconcile' THEN ticket ELSE NULL END,
                position=CASE WHEN ?='queued' THEN (SELECT MAX(position)+1 FROM events) ELSE position END
            WHERE kind=? AND event_id=? AND ticket=? AND stage=?
            """, [to, to, to, claim.event.source.rawValue, claim.event.id.uuidString, claim.ticket.uuidString, from])
        guard changes == 1 else { throw Failure.staleAttempt }
    }
}

private final class LedgerStore {
    typealias Failure = ArchiveLedger.Failure
    private var connection: OpaquePointer?
    // The ledger actor serializes these two fixed, read-only lookups. Reuse
    // the SQL programs during a rescan, never their bindings or results.
    private var lookups: [String: OpaquePointer] = [:]

    init(path: String, inspectOnly: Bool = false) throws {
        var db: OpaquePointer?
        let mode = inspectOnly ? SQLITE_OPEN_READONLY : (SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
        let flags = mode | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_NOFOLLOW
        let status = sqlite3_open_v2(path, &db, flags, nil)
        guard status == SQLITE_OK, let db else {
            sqlite3_close_v2(db)
            throw Failure.sqlite(status)
        }
        if inspectOnly {
            let result = sqlite3_exec(db, "PRAGMA trusted_schema=OFF; PRAGMA query_only=ON; BEGIN;", nil, nil, nil)
            guard result == SQLITE_OK, sqlite3_db_readonly(db, "main") == 1 else {
                sqlite3_close_v2(db)
                throw Failure.invalidDirectory
            }
            connection = db
            return
        }
        // Hold the exclusive lock between commits. A second process must fail
        // before crash recovery can touch another worker's pending write.
        let schema = """
            PRAGMA locking_mode=EXCLUSIVE;
            PRAGMA journal_mode=DELETE;
            PRAGMA synchronous=FULL;
            BEGIN EXCLUSIVE;
            CREATE TABLE IF NOT EXISTS events(
                position INTEGER PRIMARY KEY,
                kind TEXT NOT NULL CHECK(kind IN ('message','call','voicemail')),
                event_id TEXT NOT NULL,
                stage TEXT NOT NULL CHECK(stage IN ('queued','writing','reconcile','archived')),
                ticket TEXT,
                UNIQUE(kind, event_id),
                CHECK((stage IN ('writing','reconcile')) = (ticket IS NOT NULL))
            );
            CREATE INDEX IF NOT EXISTS work_queue ON events(stage, position);
            UPDATE events SET stage='reconcile' WHERE stage='writing';
            COMMIT;
            """
        let setup = sqlite3_exec(db, schema, nil, nil, nil)
        guard setup == SQLITE_OK else {
            sqlite3_close_v2(db)
            if setup == SQLITE_BUSY || setup == SQLITE_LOCKED { throw Failure.writerBusy }
            throw Failure.sqlite(setup)
        }
        connection = db
    }

    deinit { close() }

    func close() {
        for statement in lookups.values { sqlite3_finalize(statement) }
        lookups.removeAll()
        if let connection { sqlite3_close_v2(connection) }
        connection = nil
    }

    private func query<T>(_ sql: String, _ values: [String] = [], reuse: Bool = false,
                          row: (OpaquePointer) throws -> T) throws -> [T] {
        guard let connection else { throw Failure.closed }
        let statement: OpaquePointer
        if reuse, let cached = lookups[sql] {
            statement = cached
        } else {
            var prepared: OpaquePointer?
            let result = sqlite3_prepare_v2(connection, sql, -1, &prepared, nil)
            guard result == SQLITE_OK, let prepared else { throw Failure.sqlite(result) }
            statement = prepared
            if reuse { lookups[sql] = prepared }
        }
        defer {
            if reuse {
                sqlite3_reset(statement)
                sqlite3_clear_bindings(statement)
            } else {
                sqlite3_finalize(statement)
            }
        }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (index, value) in values.enumerated() {
            let bound = sqlite3_bind_text(statement, Int32(index + 1), value, -1, transient)
            guard bound == SQLITE_OK else { throw Failure.sqlite(bound) }
        }
        var rows = [T]()
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: rows.append(try row(statement))
            case SQLITE_DONE: return rows
            default: throw Failure.sqlite(sqlite3_errcode(connection))
            }
        }
    }

    func execute(_ sql: String, _ values: [String]) throws -> Int32 {
        guard let connection else { throw Failure.closed }
        let _: [Void] = try query(sql, values) { _ in throw Failure.corruptRecord }
        return sqlite3_changes(connection)
    }

    func hasActiveWriter() throws -> Bool {
        try !query("SELECT 1 FROM events WHERE stage='writing' LIMIT 1", reuse: true) { _ in true }.isEmpty
    }

    func stage(of event: ArchiveEvent) throws -> String? {
        try query("SELECT stage FROM events WHERE kind=? AND event_id=?",
                  [event.source.rawValue, event.id.uuidString], reuse: true) { row in
            guard let text = sqlite3_column_text(row, 0) else { throw Failure.corruptRecord }
            return String(cString: text)
        }.first
    }

    // All-time totals use the covering work_queue index. Group only outstanding
    // rows by source so large archives do not need a table lookup per old copy.
    func totals() throws -> ArchiveLedger.Totals {
        let counts = try query("""
            SELECT (SELECT count(*) FROM events WHERE stage='archived'),
                   (SELECT count(*) FROM events WHERE stage='queued'),
                   (SELECT count(*) FROM events WHERE stage IN ('writing','reconcile'))
            """) { row in
            ArchiveLedger.Totals(archived: Int(sqlite3_column_int64(row, 0)),
                                 queued: Int(sqlite3_column_int64(row, 1)),
                                 uncertain: Int(sqlite3_column_int64(row, 2)))
        }
        guard let count = counts.first else { throw Failure.corruptRecord }
        return count
    }

    func pendingBySource() throws -> [ArchiveEvent.Source: ArchiveLedger.Pending] {
        let counts = try query("""
            SELECT kind, count(CASE WHEN stage='queued' THEN 1 END),
                   count(CASE WHEN stage IN ('writing','reconcile') THEN 1 END)
            FROM events WHERE stage IN ('queued','writing','reconcile') GROUP BY kind
            """) { row in
            guard let raw = sqlite3_column_text(row, 0),
                  let source = ArchiveEvent.Source(rawValue: String(cString: raw))
            else { throw Failure.corruptRecord }
            return (source, ArchiveLedger.Pending(queued: Int(sqlite3_column_int64(row, 1)),
                                                 uncertain: Int(sqlite3_column_int64(row, 2))))
        }
        return Dictionary(uniqueKeysWithValues: counts)
    }

    func recentConfirmed(for source: ArchiveEvent.Source) throws -> [ArchiveEvent] {
        try query("""
            SELECT kind,event_id FROM events WHERE stage='archived' AND kind=?
            ORDER BY position DESC LIMIT 5
            """, [source.rawValue], row: event)
    }

    func firstQueued() throws -> ArchiveEvent? {
        try query("SELECT kind,event_id FROM events WHERE stage='queued' ORDER BY position LIMIT 1",
                  row: event).first
    }

    func interrupted() throws -> [ArchiveLedger.Attempt] {
        try query("SELECT kind,event_id,ticket FROM events WHERE stage='reconcile' ORDER BY position") { row in
            guard let text = sqlite3_column_text(row, 2), let ticket = UUID(uuidString: String(cString: text))
            else { throw Failure.corruptRecord }
            return ArchiveLedger.Attempt(event: try event(row), ticket: ticket)
        }
    }

    private func event(_ row: OpaquePointer) throws -> ArchiveEvent {
        guard let kind = sqlite3_column_text(row, 0), let value = sqlite3_column_text(row, 1),
              let source = ArchiveEvent.Source(rawValue: String(cString: kind)),
              let id = UUID(uuidString: String(cString: value))
        else { throw Failure.corruptRecord }
        return ArchiveEvent(source: source, id: id)
    }
}
