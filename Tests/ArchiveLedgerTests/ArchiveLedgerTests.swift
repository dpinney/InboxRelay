import ArchiveLedger
import CSQLite
import Foundation
import XCTest

final class ArchiveLedgerTests: XCTestCase {
    private func temporaryDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func claim(_ ledger: ArchiveLedger) async throws -> ArchiveLedger.Attempt {
        let next = try await ledger.claimNext()
        return try XCTUnwrap(next)
    }

    @discardableResult
    private func fixture(_ directory: URL, _ sql: String) throws -> Int32 {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("archive-ledger.sqlite3")
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open(file.path, &db) == SQLITE_OK,
              sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
        return sqlite3_changes(db)
    }

    func testExistingTruncatedOrMissingTableCannotBecomeAFreshLedger() async throws {
        for truncate in [true, false] {
            let directory = temporaryDirectory()
            let ledger = try ArchiveLedger(directory: directory)
            try await ledger.enqueue(ArchiveEvent(source: .call, id: UUID()))
            await ledger.close()
            let file = directory.appendingPathComponent("archive-ledger.sqlite3")
            if truncate { try Data().write(to: file) }
            else { try fixture(directory, "DROP TABLE events") }
            let before = try Data(contentsOf: file)
            XCTAssertThrowsError(try ArchiveLedger(directory: directory)) { error in
                XCTAssertEqual(error as? ArchiveLedger.Failure, .corruptRecord)
            }
            XCTAssertThrowsError(try ArchiveLedger.recentConfirmed(in: directory, for: [.call]))
            XCTAssertEqual(try Data(contentsOf: file), before)
        }
    }

    func testRebuiltTableWithoutAUniqueEventKeyCannotResume() throws {
        let directory = temporaryDirectory()
        try fixture(directory, """
            CREATE TABLE events(position INTEGER PRIMARY KEY, kind TEXT NOT NULL,
              event_id TEXT NOT NULL, stage TEXT NOT NULL, ticket TEXT, UNIQUE(kind,event_id,stage));
            CREATE UNIQUE INDEX only_done ON events(kind,event_id) WHERE stage='archived';
            """)
        XCTAssertThrowsError(try ArchiveLedger(directory: directory)) { error in
            XCTAssertEqual(error as? ArchiveLedger.Failure, .corruptRecord)
        }
    }

    func testLegacyUpgradePreservesEveryStageAcrossAFullPage() async throws {
        let directory = temporaryDirectory()
        let page = (0..<128).map { _ in ArchiveEvent(source: .message, id: UUID()) }
        let rows = page.enumerated().map { offset, event in
            let stage = [0: "queued", 63: "writing", 127: "reconcile"][offset] ?? "archived"
            let ticket = stage == "writing" || stage == "reconcile" ? "'\(UUID().uuidString)'" : "NULL"
            return "('message','\(event.id.uuidString)','\(stage)',\(ticket))"
        }
        try fixture(directory, """
            CREATE TABLE events(position INTEGER PRIMARY KEY, kind TEXT NOT NULL,
              event_id TEXT NOT NULL, stage TEXT NOT NULL, ticket TEXT, UNIQUE(kind,event_id));
            CREATE INDEX work_queue ON events(stage,position);
            INSERT INTO events(kind,event_id,stage,ticket) VALUES \(rows.joined(separator: ","));
            """)
        for _ in 0..<2 {
            let ledger = try ArchiveLedger(directory: directory)
            let confirmed = try await ledger.confirmed(in: page + [page[1], page[127]])
            let held = try await ledger.awaitingReconciliation()
            let queued = try await ledger.prepare(page[0])
            XCTAssertEqual(confirmed, Set(page).subtracting([page[0], page[63], page[127]]))
            XCTAssertEqual(held.map(\.event), [page[63], page[127]])
            XCTAssertTrue(queued)
            await ledger.close()
        }
    }

    func testInvalidIDsCannotRequeueAnArchivedOrUnacknowledgedCopy() async throws {
        let id = try XCTUnwrap(UUID(uuidString: "ABCDEF00-ABCD-4030-8000-000000000000"))
        for value in ["lower(event_id)", "event_id || char(0) || 'suffix'", "replace(event_id,'A','G')",
                      "CAST(event_id AS BLOB)", "replace(event_id,'-','0')"] {
            let directory = temporaryDirectory()
            let ledger = try ArchiveLedger(directory: directory)
            for source in [ArchiveEvent.Source.message, .call] {
                let event = ArchiveEvent(source: source, id: id)
                try await ledger.enqueue(event)
                let attempt = try await ledger.claim(event)
                try await ledger.finish(attempt, source == .message ? .confirmed : .ambiguous)
            }
            await ledger.close()
            try fixture(directory, "UPDATE events SET event_id=\(value)")
            XCTAssertThrowsError(try ArchiveLedger.recentConfirmed(in: directory, for: [.message]), value)
            XCTAssertThrowsError(try ArchiveLedger(directory: directory), value) { error in
                XCTAssertEqual(error as? ArchiveLedger.Failure, .corruptRecord)
            }
        }
    }

    func testMalformedStageSourceOrTicketRejectsRecoveryBeforeChangingAnyClaims() async throws {
        for change in ["stage='unknown'", "stage='archived'", "kind='call' || char(0)", "ticket=NULL",
                       "ticket='abcdef00-abcd-4030-8000-000000000000'", "ticket=ticket || char(0)"] {
            let directory = temporaryDirectory()
            let ledger = try ArchiveLedger(directory: directory)
            let event = ArchiveEvent(source: .call, id: UUID())
            try await ledger.enqueue(event)
            let interrupted = try await ledger.claim(event)
            await ledger.close()
            try fixture(directory, """
                PRAGMA ignore_check_constraints=ON;
                INSERT INTO events(kind,event_id,stage,ticket)
                    VALUES('call','\(UUID().uuidString)','reconcile','\(UUID().uuidString)');
                UPDATE events SET \(change) WHERE stage='reconcile';
                """)
            XCTAssertThrowsError(try ArchiveLedger(directory: directory), change) { error in
                XCTAssertEqual(error as? ArchiveLedger.Failure, .corruptRecord)
            }
            let removed = try fixture(directory, "DELETE FROM events WHERE stage<>'writing'")
            XCTAssertEqual(removed, 1)
            let repaired = try ArchiveLedger(directory: directory)
            let recovered = try await repaired.awaitingReconciliation()
            XCTAssertEqual(recovered, [interrupted])
            await repaired.close()
        }
    }

    func testPageSkipsOnlyConfirmedEventsAndNeverEnqueuesAnything() async throws {
        let ledger = try ArchiveLedger(directory: temporaryDirectory())
        let done = ArchiveEvent(source: .message, id: UUID())
        let unknown = ArchiveEvent(source: .call, id: done.id)
        let pending = ArchiveEvent(source: .message, id: UUID())
        let review = ArchiveEvent(source: .voicemail, id: UUID())
        for event in [done, pending, review] { try await ledger.enqueue(event) }
        let first = try await ledger.claim(done)
        do {
            _ = try await ledger.confirmed(in: [done, pending])
            XCTFail("Read through an active writer")
        } catch ArchiveLedger.Failure.writerBusy {}
        try await ledger.finish(first, .confirmed)
        let second = try await ledger.claim(review)
        try await ledger.finish(second, .ambiguous)
        let before = try await ledger.totals()
        let page = try await ledger.confirmed(in: [pending, done, review, unknown, done])
        let after = try await ledger.totals()
        XCTAssertEqual(page, [done])
        XCTAssertEqual(after, before)
        XCTAssertEqual(after.queued, 1)
        XCTAssertEqual(after.uncertain, 1)
        await ledger.close()
    }

    func testRescanningLargeBacklogAcrossRestarts() async throws {
        let directory = temporaryDirectory()
        let initial = try ArchiveLedger(directory: directory)
        let events = (0..<90).map { _ in ArchiveEvent(source: .message, id: UUID()) }
        for event in events {
            let inserted = try await initial.enqueue(event)
            XCTAssertTrue(inserted)
        }
        for event in events.prefix(40) {
            let pending = try await claim(initial)
            XCTAssertEqual(pending.event, event)
            try await initial.finish(pending, .confirmed)
        }
        await initial.close()

        let resumed = try ArchiveLedger(directory: directory)
        for event in events.reversed() {
            let inserted = try await resumed.enqueue(event)
            XCTAssertFalse(inserted)
        }
        for event in events.dropFirst(40) {
            let pending = try await claim(resumed)
            XCTAssertEqual(pending.event, event)
            try await resumed.finish(pending, .confirmed)
        }
        let last = try await resumed.claimNext()
        XCTAssertNil(last)
        await resumed.close()
    }

    func testCrashAfterSubmissionNeedsReconciliationBeforeRetry() async throws {
        let directory = temporaryDirectory()
        let original = try ArchiveLedger(directory: directory)
        let event = ArchiveEvent(source: .voicemail, id: UUID())
        try await original.enqueue(event)
        let interrupted = try await claim(original)
        // Simulate disappearing after submission but before the local acknowledgement.
        await original.close()

        let reopened = try ArchiveLedger(directory: directory)
        let recovered = try await reopened.awaitingReconciliation()
        XCTAssertEqual(recovered, [interrupted])
        let premature = try await reopened.claimNext()
        XCTAssertNil(premature)
        do {
            try await reopened.finish(interrupted, .failedBeforeWrite)
            XCTFail("The interrupted attempt must require reconciliation")
        } catch ArchiveLedger.Failure.staleAttempt {}
        try await reopened.reconcile(interrupted, .found)
        let duplicated = try await reopened.enqueue(event)
        XCTAssertFalse(duplicated)
        let more = try await reopened.claimNext()
        XCTAssertNil(more)
        await reopened.close()
    }

    func testAmbiguousWriteRetriesOnlyAfterVerifiedAbsence() async throws {
        let directory = temporaryDirectory()
        let ledger = try ArchiveLedger(directory: directory)
        let id = try XCTUnwrap(UUID(uuidString: "BCA6AC2B-F8FE-4593-AC98-99A85F430F16"))
        let event = ArchiveEvent(source: .call, id: id)
        try await ledger.enqueue(event)
        let uncertain = try await claim(ledger)
        try await ledger.finish(uncertain, .ambiguous)
        let next = try await ledger.claimNext()
        XCTAssertNil(next)
        try await ledger.reconcile(uncertain, .confirmedAbsent)
        let retried = try await claim(ledger)
        XCTAssertNotEqual(retried, uncertain)
        XCTAssertEqual(retried.event.messageID, "<call.bca6ac2b-f8fe-4593-ac98-99a85f430f16@inboxrelay.invalid>")
        XCTAssertEqual(retried.event.messageID, uncertain.event.messageID)
        do {
            try await ledger.finish(uncertain, .confirmed)
            XCTFail("A late response must not complete a newer attempt")
        } catch ArchiveLedger.Failure.staleAttempt {}
        try await ledger.finish(retried, .confirmed)
        await ledger.close()
    }

    func testFailedPreflightRotatesWithoutDroppingAnEvent() async throws {
        let directory = temporaryDirectory()
        let ledger = try ArchiveLedger(directory: directory)
        let id = UUID()
        let first = ArchiveEvent(source: .message, id: id)
        let second = ArchiveEvent(source: .call, id: id)
        XCTAssertNotEqual(first.messageID, second.messageID)
        try await ledger.enqueue(first)
        try await ledger.enqueue(second)
        let failed = try await claim(ledger)
        try await ledger.finish(failed, .failedBeforeWrite)
        let available = try await claim(ledger)
        XCTAssertEqual(available.event, second)
        try await ledger.finish(available, .confirmed)
        let retry = try await claim(ledger)
        XCTAssertEqual(retry.event, first)
        try await ledger.finish(retry, .confirmed)
        await ledger.close()
    }

    func testPrepareReadsCurrentStateAndDoesNotShareBindingsAcrossEvents() async throws {
        let directory = temporaryDirectory()
        let ledger = try ArchiveLedger(directory: directory)
        let id = UUID()
        let first = ArchiveEvent(source: .message, id: id)
        let otherSource = ArchiveEvent(source: .call, id: id)
        let otherID = ArchiveEvent(source: .message, id: UUID())
        let firstReady = try await ledger.prepare(first)
        XCTAssertTrue(firstReady)
        let pending = try await ledger.claim(first)
        do {
            _ = try await ledger.prepare(otherID)
            XCTFail("A new lookup must notice an active claim")
        } catch ArchiveLedger.Failure.writerBusy {}
        try await ledger.finish(pending, .ambiguous)
        for _ in 0..<8 {
            let held = try await ledger.prepare(first)
            let ready = try await ledger.prepare(otherSource)
            let another = try await ledger.prepare(otherID)
            XCTAssertFalse(held)
            XCTAssertTrue(ready)
            XCTAssertTrue(another)
        }
        try await ledger.reconcile(pending, .confirmedAbsent)
        let retry = try await ledger.prepare(first)
        XCTAssertTrue(retry)
        let replay = try await ledger.claim(first)
        try await ledger.finish(replay, .confirmed)
        let duplicate = try await ledger.prepare(first)
        XCTAssertFalse(duplicate)
        let totals = try await ledger.totals()
        XCTAssertEqual(totals.archived, 1)
        XCTAssertEqual(totals.queued, 2)
        XCTAssertEqual(totals.uncertain, 0)
        await ledger.close()
    }

    func testClosingAfterRescanReleasesStatementsAndTheWriterLock() async throws {
        let directory = temporaryDirectory()
        let event = ArchiveEvent(source: .voicemail, id: UUID())
        let original = try ArchiveLedger(directory: directory)
        _ = try await original.prepare(event)
        let attempt = try await original.claim(event)
        try await original.finish(attempt, .confirmed)
        _ = try await original.prepare(event)
        await original.close()
        await original.close()
        do {
            _ = try await original.prepare(event)
            XCTFail("A closed ledger must not reuse a statement")
        } catch ArchiveLedger.Failure.closed {}
        let reopened = try ArchiveLedger(directory: directory)
        let duplicate = try await reopened.prepare(event)
        XCTAssertFalse(duplicate)
        await reopened.close()
    }

    func testSecondWriterCannotStealLiveClaim() async throws {
        let directory = temporaryDirectory()
        let ledger = try ArchiveLedger(directory: directory)
        try await ledger.enqueue(ArchiveEvent(source: .message, id: UUID()))
        let pending = try await claim(ledger)
        XCTAssertThrowsError(try ArchiveLedger(directory: directory)) { error in
            XCTAssertEqual(error as? ArchiveLedger.Failure, .writerBusy)
        }
        do {
            _ = try await ledger.claimNext()
            XCTFail("Concurrent submissions should be rejected")
        } catch ArchiveLedger.Failure.writerBusy {}
        try await ledger.finish(pending, .confirmed)
        await ledger.close()
        let next = try ArchiveLedger(directory: directory)
        let pendingReview = try await next.awaitingReconciliation()
        XCTAssertTrue(pendingReview.isEmpty)
        await next.close()
    }
}
