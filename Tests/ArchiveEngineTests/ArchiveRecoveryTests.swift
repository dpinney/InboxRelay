import ArchiveEngine
import ArchiveLedger
import Foundation
import XCTest

private actor RecoveryMailbox: ArchiveDestination {
    nonisolated let accountID = "synthetic"
    private(set) var searches: [ArchiveEvent] = []
    private(set) var writes: [ArchiveEvent] = []
    private var mail: Set<ArchiveEvent> = []
    private var offline = false

    func remove(_ event: ArchiveEvent) { mail.remove(event) }
    func setOffline(_ flag: Bool) { offline = flag }
    func resetSearches() { searches.removeAll() }

    func contains(_ event: ArchiveEvent) throws -> Bool {
        if offline { throw URLError(.notConnectedToInternet) }
        searches.append(event)
        return mail.contains(event)
    }

    func store(_ item: ArchiveItem) -> ArchiveLedger.Outcome {
        writes.append(item.event)
        mail.insert(item.event)
        return .confirmed
    }
}

final class ArchiveRecoveryTests: XCTestCase {
    private let start = Date(timeIntervalSinceReferenceDate: 710_000_000)
    private let store = URL(fileURLWithPath: "/synthetic/example.sqlite")
    private var plan: ArchivePlan { ArchivePlan(inputs: [.message: store], since: start) }
    private var now: Date { start.addingTimeInterval(20 * 86_400) }

    private func temporary() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func row(_ offset: Int, kind: ArchiveKind = .message) -> HistoryRecord {
        HistoryRecord(kind: kind, sourceID: String(offset), conversationID: "test",
                      date: start.addingTimeInterval(Double(offset)), outgoing: false,
                      correspondent: "Example", title: "Example", body: "Example")
    }

    private func worker(_ rows: [HistoryRecord]) -> ArchiveWorker {
        ArchiveWorker { kind, _, since, _, _ in
            HistoryPage(records: rows.filter { $0.kind == kind && $0.date >= since }, next: nil, skipped: 0)
        }
    }

    func testWakeIncludesNewHistoryAndDelayedSweepFindsOldSync() async throws {
        var policy = ArchiveScanPolicy()
        let root = temporary(), mailbox = RecoveryMailbox()
        let first = policy.begin(plan, at: now)
        XCTAssertEqual(first, plan)
        let baseline = try await worker([row(1)]).run(first, root: root, expectedAccount: "synthetic",
                                                     destination: mailbox)
        policy.finish(baseline, began: now, full: true)
        let wake = now.addingTimeInterval(7 * 3600)
        policy.didWake(at: wake)
        let immediate = policy.begin(plan, at: wake)
        XCTAssertEqual(immediate.since, now.addingTimeInterval(-86_400))
        // An event came in while the Mac slept. An older one synced late.
        let history = worker([row(-1), row(1), row(2), row(20 * 86_400 + 600)])
        let quick = try await history.run(immediate, root: root, expectedAccount: "synthetic", destination: mailbox)
        XCTAssertEqual(quick.imported, 1)
        policy.finish(quick, began: wake, full: false)
        policy.didWake(at: wake.addingTimeInterval(100))
        XCTAssertEqual(policy.sweepDue, wake.addingTimeInterval(600))
        XCTAssertGreaterThan(policy.begin(plan, at: wake.addingTimeInterval(599)).since, start)
        let later = wake.addingTimeInterval(600)
        let sweep = policy.begin(plan, at: later)
        XCTAssertEqual(sweep, plan)
        let recovered = try await history.run(sweep, root: root, expectedAccount: "synthetic", destination: mailbox)
        policy.finish(recovered, began: later, full: true)
        XCTAssertEqual(recovered.imported, 1)
        XCTAssertEqual(recovered.sources[.message]?.imported, 1)
        XCTAssertEqual(recovered.totals?.archived, 3)
        XCTAssertTrue(recovered.pendingBySource.isEmpty)
        XCTAssertNil(policy.sweepDue)
        XCTAssertEqual(policy.lastFullPass, later)
        let attempts = await mailbox.writes
        XCTAssertEqual(Set(attempts).count, 3)
        XCTAssertEqual(attempts.count, 3)
    }

    func testFailedSweepCannotBeLostToTimerOrClockRollback() async throws {
        var policy = ArchiveScanPolicy()
        let success = try await worker([]).preview(plan)
        let failed = try await ArchiveWorker { _, _, _, _, _ in throw CocoaError(.fileReadUnknown) }.preview(plan)
        policy.finish(success, began: now, full: true)
        XCTAssertEqual(policy.begin(plan, at: now.addingTimeInterval(100), manual: true), plan)
        // No finish call when connection fails before scanning.
        XCTAssertEqual(policy.begin(plan, at: now.addingTimeInterval(200)), plan)
        policy.finish(failed, began: now.addingTimeInterval(200), full: true)
        XCTAssertEqual(policy.lastFullPass, now)
        XCTAssertEqual(policy.begin(plan, at: now.addingTimeInterval(300)), plan)
        policy.finish(success, began: now.addingTimeInterval(300), full: true)
        XCTAssertEqual(policy.begin(plan, at: now.addingTimeInterval(250)), plan)
        policy.finish(success, began: now.addingTimeInterval(250), full: true)
        XCTAssertEqual(policy.begin(plan, at: now.addingTimeInterval(250 + 86_400)), plan)
    }

    func testSleepingThroughASweepStillAllowsDelayedSyncAfterSecondWake() async throws {
        let complete = try await worker([]).preview(plan)
        var policy = ArchiveScanPolicy()
        policy.finish(complete, began: now, full: true)
        policy.didWake(at: now.addingTimeInterval(60))
        let nextWake = now.addingTimeInterval(3600)
        policy.didWake(at: nextWake)
        // A pass already running when sleep began can finish after wake.
        policy.finish(complete, began: now.addingTimeInterval(180), full: true)
        XCTAssertEqual(policy.begin(plan, at: nextWake), plan)
        policy.finish(complete, began: nextWake, full: true)
        XCTAssertEqual(policy.sweepDue, nextWake.addingTimeInterval(600))
        XCTAssertGreaterThan(policy.begin(plan, at: nextWake.addingTimeInterval(120)).since, plan.since)
        XCTAssertEqual(policy.begin(plan, at: nextWake.addingTimeInterval(600)), plan)
    }

    func testInactiveQueueSurvivesANarrowerPlanWithoutEndlessFullScans() async throws {
        let root = temporary(), mailbox = RecoveryMailbox()
        let history = worker([row(1), row(2, kind: .call)])
        let directory = ArchiveWorker.directory(root: root, account: "synthetic")
        let ledger = try ArchiveLedger(directory: directory)
        for record in [row(1), row(2, kind: .call)] {
            try await ledger.enqueue(ArchiveItem(accountID: "synthetic", record: record).event)
        }
        await ledger.close()
        let limited = ArchivePlan(inputs: [.message: store], since: start.addingTimeInterval(120))
        var policy = ArchiveScanPolicy()
        let scan = try await history.run(limited, root: root, expectedAccount: "synthetic", destination: mailbox)
        XCTAssertTrue(scan.complete)
        XCTAssertTrue(scan.needsAttention)
        XCTAssertEqual(scan.pendingBySource[.call]?.queued, 1)
        XCTAssertEqual(scan.pendingBySource[.message]?.queued, 1)
        XCTAssertEqual(scan.imported, 0)
        policy.finish(scan, began: now, full: true)
        XCTAssertGreaterThan(policy.begin(limited, at: now.addingTimeInterval(120)).since, limited.since)
        XCTAssertEqual(policy.begin(limited, at: now.addingTimeInterval(86_400)), limited)
        let restored = ArchivePlan(inputs: [.message: store, .call: store], since: start)
        let result = try await history.run(restored, root: root, expectedAccount: "synthetic", destination: mailbox)
        XCTAssertEqual(result.imported, 2)
        XCTAssertEqual(result.totals?.queued, 0)
    }

    func testShorterWindowCannotMaskSkippedHistoricalRows() async throws {
        var policy = ArchiveScanPolicy()
        let gap = try await ArchiveWorker { _, _, _, _, _ in
            HistoryPage(records: [], next: nil, skipped: 2)
        }.preview(plan)
        policy.finish(gap, began: now, full: true)
        let short = policy.begin(plan, at: now.addingTimeInterval(120))
        XCTAssertGreaterThan(short.since, start)
        let clean = try await worker([]).preview(short)
        policy.finish(clean, began: now.addingTimeInterval(120), full: false)
        XCTAssertEqual(policy.skippedOnFullPass, [.message: 2])
        policy.finish(clean, began: now.addingTimeInterval(240), full: true)
        XCTAssertTrue(policy.skippedOnFullPass.isEmpty)
    }

    func testVerificationDoesNotCreateALedgerOrChangeAnInterruptedClaim() async throws {
        let root = temporary(), mailbox = RecoveryMailbox()
        do {
            _ = try await ArchiveVerification.verify(plan, root: root, expectedAccount: "synthetic", destination: mailbox)
            XCTFail("Verification cannot replace a missing ledger with an empty one")
        } catch ArchiveLedger.Failure.invalidDirectory {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        let directory = ArchiveWorker.directory(root: root, account: "synthetic")
        let ledger = try ArchiveLedger(directory: directory)
        let interrupted = ArchiveEvent(source: .message, id: UUID())
        try await ledger.enqueue(interrupted)
        let claim = try await ledger.claim(interrupted)
        await ledger.close()
        let file = directory.appendingPathComponent("archive-ledger.sqlite3")
        let before = try Data(contentsOf: file)
        let check = try await ArchiveVerification.verify(plan, root: root, expectedAccount: "synthetic",
                                                         destination: mailbox)
        XCTAssertEqual(check.sources[.message]?.checked, 0)
        let queries = await mailbox.searches
        XCTAssertTrue(queries.isEmpty)
        XCTAssertEqual(try Data(contentsOf: file), before)
        let writer = try ArchiveLedger(directory: directory)
        let held = try await writer.awaitingReconciliation()
        XCTAssertEqual(held, [claim])
        await writer.close()
    }

    func testVerificationChecksOnlyRecentConfirmedIDsAndDoesNotRestoreDeletedMail() async throws {
        let root = temporary(), mailbox = RecoveryMailbox()
        let selected = ArchivePlan(inputs: [.message: store, .call: store], since: start)
        let rows = (0..<7).map { row($0) } + [row(8, kind: .call)]
        let history = worker(rows)
        let result = try await history.run(selected, root: root, expectedAccount: "synthetic", destination: mailbox)
        XCTAssertEqual(result.imported, 8)
        let events = await mailbox.writes
        let removed = try XCTUnwrap(events.dropFirst(4).first)
        await mailbox.remove(removed)
        // Simulate an additional interrupted submission and a pending one.
        let ledger = try ArchiveLedger(directory: ArchiveWorker.directory(root: root, account: "synthetic"))
        let interrupted = ArchiveEvent(source: .message, id: UUID())
        try await ledger.enqueue(interrupted)
        let claim = try await ledger.claim(interrupted)
        try await ledger.finish(claim, .ambiguous)
        try await ledger.enqueue(ArchiveEvent(source: .call, id: UUID()))
        let before = try await ledger.totals()
        await ledger.close()
        await mailbox.resetSearches()
        let check = try await ArchiveVerification.verify(plan, root: root, expectedAccount: "synthetic",
                                                         destination: mailbox)
        let queries = await mailbox.searches
        XCTAssertEqual(queries, Array(events.dropLast().suffix(5).reversed()))
        XCTAssertEqual(check.sources[.message]?.found, 4)
        XCTAssertEqual(check.sources[.message]?.checked, 5)
        XCTAssertEqual(check.missing, [removed])
        XCTAssertNil(check.sources[.call])
        let repeatScan = try await history.run(selected, root: root, expectedAccount: "synthetic", destination: mailbox)
        XCTAssertEqual(repeatScan.imported, 0)
        XCTAssertEqual(repeatScan.review, [interrupted])
        XCTAssertEqual(repeatScan.totals, before)
        XCTAssertEqual(repeatScan.pendingBySource[.message]?.uncertain, 1)
        XCTAssertEqual(repeatScan.pendingBySource[.call]?.queued, 1)
        XCTAssertTrue(repeatScan.needsAttention)
        let after = await mailbox.writes
        XCTAssertEqual(after, events)
    }

    func testVerificationRefusesWrongAccountAndOfflineResults() async throws {
        let root = temporary(), mailbox = RecoveryMailbox()
        do {
            _ = try await ArchiveVerification.verify(plan, root: root, expectedAccount: "other", destination: mailbox)
            XCTFail("An unrecognized account cannot be checked")
        } catch ArchiveWorker.Failure.wrongAccount {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        _ = try await worker([row(0)]).run(plan, root: root, expectedAccount: "synthetic", destination: mailbox)
        await mailbox.setOffline(true)
        do {
            _ = try await ArchiveVerification.verify(plan, root: root, expectedAccount: "synthetic", destination: mailbox)
            XCTFail("A failed lookup must never count as missing mail")
        } catch let error as URLError { XCTAssertEqual(error.code, .notConnectedToInternet) }
        await mailbox.setOffline(false)
        let retry = try await ArchiveVerification.verify(plan, root: root, expectedAccount: "synthetic",
                                                         destination: mailbox)
        XCTAssertEqual(retry.sources[.message]?.found, 1)
        XCTAssertTrue(retry.missing.isEmpty)
    }

    func testInterruptedSourceAndUnscannedSourceAreNotShownAsEmpty() async throws {
        let root = temporary(), mailbox = RecoveryMailbox()
        let selected = ArchivePlan(inputs: [.message: store, .call: store], since: start)
        await mailbox.setOffline(true)
        let result = try await worker([row(0)]).run(selected, root: root, expectedAccount: "synthetic",
                                                   destination: mailbox)
        XCTAssertTrue(result.needsAttention)
        XCTAssertEqual(result.sources[.message]?.interrupted, true)
        XCTAssertNil(result.sources[.call])
        XCTAssertEqual(result.pendingBySource[.message]?.queued, 1)
    }

    func testScanUsesNewestValidDateAndReportsSkippedRows() async throws {
        let records = [row(100), row(9), row(0), row(200, kind: .voicemail)]
        let probe = ArchiveWorker { _, _, _, _, _ in HistoryPage(records: records, next: nil, skipped: 2) }
        let result = try await probe.preview(plan)
        XCTAssertTrue(result.complete)
        XCTAssertTrue(result.needsAttention)
        XCTAssertEqual(result.sources[.message]?.newest, start.addingTimeInterval(100))
        XCTAssertEqual(result.sources[.message]?.skipped, 3)
    }
}
