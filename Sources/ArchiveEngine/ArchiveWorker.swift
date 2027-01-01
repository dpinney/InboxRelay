import ArchiveLedger
import Foundation

public struct ArchivePlan: Codable, Equatable, Sendable {
    public let inputs: [ArchiveKind: URL]
    public let since: Date

    public init(inputs: [ArchiveKind: URL], since: Date) {
        self.inputs = inputs
        self.since = since
    }
}

public struct SourceReport: Equatable, Sendable {
    public internal(set) var incoming = 0
    public internal(set) var outgoing = 0
    public internal(set) var incomplete = 0
    public internal(set) var skipped = 0
    public internal(set) var unavailable = false
    public internal(set) var limited = false
    public internal(set) var interrupted = false
    public internal(set) var newest: Date?
    public internal(set) var imported = 0
    public internal(set) var matched = 0
    public var total: Int { incoming + outgoing }
}

public struct ArchiveReport: Sendable {
    public internal(set) var sources: [ArchiveKind: SourceReport] = [:]
    public internal(set) var imported = 0
    public internal(set) var matched = 0
    public internal(set) var destinationFailed = false
    public internal(set) var totals: ArchiveLedger.Totals?
    public internal(set) var pendingBySource: [ArchiveKind: ArchiveLedger.Pending] = [:]
    /// Keep the ticket the user reviewed. Consecutive attempts have the
    /// same Message-ID but require separate confirmations.
    public internal(set) var review: [ArchiveLedger.Attempt] = []
    /// Exhausting the local pages doesn't imply every row was readable or
    /// every delivery succeeded. Report those two conditions separately.
    public var complete: Bool {
        !destinationFailed && !sources.isEmpty &&
        !sources.values.contains { $0.unavailable || $0.limited }
    }
    public var needsAttention: Bool {
        destinationFailed || !review.isEmpty || sources.values.contains { $0.unavailable || $0.skipped > 0 }
            || ((totals?.queued ?? 0) > 0 && !sources.values.contains { $0.limited })
    }
}

/// A bounded batch on one Mac. Pages contain private text and live only in
/// memory. Local state records opaque event IDs. Rescans are intentionally
/// inclusive so late sync, long sleeps and new revisions can be caught.
public struct ArchiveWorker: Sendable {
    public typealias Reader = @Sendable (ArchiveKind, URL, Date, Int64, Int) throws -> HistoryPage
    public enum Failure: Error, Equatable {
        case invalidPlan, wrongAccount, missingReview
    }

    private let read: Reader
    private let batchSize: Int

    public init(batchSize: Int = 40, read: @escaping Reader) {
        self.batchSize = max(1, batchSize)
        self.read = read
    }

    public func preview(_ plan: ArchivePlan) async throws -> ArchiveReport {
        try await scan(plan, destination: nil, ledger: nil)
    }

    public static func directory(root: URL, account: String) -> URL {
        root.appendingPathComponent(ArchiveItem.identifier(["ledger", account]).uuidString, isDirectory: true)
    }

    /// Retry an ambiguous import only when the user has checked that exact
    /// Message-ID in Fastmail. Even then the next pass performs a fresh lookup.
    public static func retryAfterReview(_ attempt: ArchiveLedger.Attempt, root: URL, account: String) async throws {
        try Task.checkCancellation()
        let ledger = try ArchiveLedger(directory: directory(root: root, account: account))
        do {
            // The ledger checks the held stage and this exact ticket in a
            // single update. Looking up a new ticket by event would let a
            // stale confirmation release a later, unreviewed submission.
            try Task.checkCancellation()
            try await ledger.reconcile(attempt, .confirmedAbsent)
            await ledger.close()
        } catch ArchiveLedger.Failure.staleAttempt {
            await ledger.close()
            throw Failure.missingReview
        } catch {
            await ledger.close()
            throw error
        }
    }

    public func run(_ plan: ArchivePlan, root: URL, expectedAccount: String,
                    destination: any ArchiveDestination) async throws -> ArchiveReport {
        guard !expectedAccount.isEmpty, expectedAccount == destination.accountID else { throw Failure.wrongAccount }
        let ledger = try ArchiveLedger(directory: Self.directory(root: root, account: expectedAccount))
        do {
            let result = try await scan(plan, destination: destination, ledger: ledger)
            await ledger.close()
            return result
        } catch {
            await ledger.close()
            throw error
        }
    }

    private func scan(_ plan: ArchivePlan, destination: (any ArchiveDestination)?,
                      ledger: ArchiveLedger?) async throws -> ArchiveReport {
        guard !plan.inputs.isEmpty, plan.since.timeIntervalSinceReferenceDate.isFinite,
              plan.inputs.values.allSatisfy({ $0.isFileURL && ["", "localhost"].contains($0.host ?? "") })
        else { throw Failure.invalidPlan }
        var report = ArchiveReport()
        var reconciled: [ArchiveEvent.Source: Int] = [:]
        // Resolve interrupted imports even if the source has since disappeared.
        if let ledger, let destination {
            for attempt in try await ledger.awaitingReconciliation() {
                try Task.checkCancellation()
                let found: Bool
                do { found = try await destination.contains(attempt.event) }
                catch { report.destinationFailed = true; break }
                if found {
                    try await ledger.reconcile(attempt, .found)
                    report.matched += 1
                    reconciled[attempt.event.source, default: 0] += 1
                }
            }
        }

        for kind in ArchiveKind.allCases {
            guard let file = plan.inputs[kind], !report.destinationFailed else { continue }
            var stats = SourceReport()
            stats.matched = reconciled[kind.source, default: 0]
            var cursor: Int64 = 0
            var deliveries = 0
            pages: while true {
                try Task.checkCancellation()
                let page: HistoryPage
                do {
                    page = try read(kind, file, plan.since, cursor, 128)
                } catch {
                    if error is CancellationError { throw error }
                    stats.unavailable = true
                    break
                }
                guard page.skipped >= 0, page.next.map({ $0 > cursor }) ?? true else {
                    stats.unavailable = true
                    break
                }
                stats.skipped += page.skipped
                // Most rows on a full rescan already have confirmed copies.
                // Use one actor hop per page, and derive conversation IDs only
                // for actual deliveries. Preserve serial claims within a page.
                let events = destination.map { target in
                    page.records.map { ArchiveItem.event(accountID: target.accountID, record: $0) }
                }
                var confirmed = Set<ArchiveEvent>()
                if let ledger, let events, events.count >= 8 {
                    confirmed = try await ledger.confirmed(in: events)
                }
                for (offset, record) in page.records.enumerated() {
                    try Task.checkCancellation()
                    guard record.kind == kind, !record.sourceID.isEmpty,
                          record.date.timeIntervalSinceReferenceDate.isFinite, record.date >= plan.since,
                          record.date <= Date().addingTimeInterval(300) else {
                        stats.skipped += 1
                        continue
                    }
                    if record.outgoing { stats.outgoing += 1 } else { stats.incoming += 1 }
                    stats.newest = max(stats.newest ?? record.date, record.date)
                    if record.incomplete { stats.incomplete += 1 }
                    guard let destination, let ledger, let event = events?[offset] else { continue }
                    guard !confirmed.contains(event), try await ledger.prepare(event) else { continue }
                    if deliveries >= batchSize {
                        stats.limited = true
                        break pages
                    }
                    deliveries += 1
                    let present: Bool
                    do { present = try await destination.contains(event) }
                    catch { report.destinationFailed = true; break pages }
                    // Delay the "writing" marker until the read-only preflight
                    // succeeds. Dying during a search cannot create an email.
                    try Task.checkCancellation()
                    let claim = try await ledger.claim(event)
                    if present {
                        try await ledger.finish(claim, .confirmed)
                        report.matched += 1
                        stats.matched += 1
                        continue
                    }
                    let item = ArchiveItem(accountID: destination.accountID, event: event, record: record)
                    let outcome = await destination.store(item)
                    try await ledger.finish(claim, outcome)
                    switch outcome {
                    case .confirmed:
                        report.imported += 1
                        stats.imported += 1
                    case .requiresReview: continue
                    case .ambiguous, .failedBeforeWrite:
                        report.destinationFailed = true
                        break pages
                    }
                }
                guard let next = page.next else { break }
                cursor = next
            }
            stats.interrupted = report.destinationFailed
            report.sources[kind] = stats
        }
        try Task.checkCancellation()
        if let ledger {
            let totals = try await ledger.totals()
            report.totals = totals
            if totals.queued > 0 || totals.uncertain > 0 {
                let pending = try await ledger.pendingBySource()
                for kind in ArchiveKind.allCases { report.pendingBySource[kind] = pending[kind.source] }
            }
            report.review = try await ledger.awaitingReconciliation()
        }
        return report
    }
}
