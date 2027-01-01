import ArchiveLedger
import Foundation

/// The approved plan remains the earliest possible boundary. Short checks
/// overlap by a day. A wake also requests a second, deeper check after sync
/// has had time to deliver older history. No cursor survives an app restart.
public struct ArchiveScanPolicy: Sendable {
    private var lastPass: Date?
    public private(set) var lastFullPass: Date?
    public private(set) var sweepDue: Date?
    private var fullPassRequired = true
    private static let day: TimeInterval = 86_400

    public init() {}

    public mutating func didWake(at now: Date) {
        let due = now.addingTimeInterval(600)
        // Repeated wake notifications must not postpone a pending sweep.
        sweepDue = min(sweepDue ?? due, due)
    }

    public mutating func begin(_ plan: ArchivePlan, at now: Date, manual: Bool = false) -> ArchivePlan {
        guard !manual, !fullPassRequired, let lastPass, let lastFullPass,
              now >= lastPass, now >= lastFullPass, now.timeIntervalSince(lastFullPass) < Self.day,
              sweepDue.map({ $0 > now }) ?? true else {
            // Persist the intent across errors, including a failed connection
            // before the first page and an interrupted manual check.
            fullPassRequired = true
            return plan
        }
        return ArchivePlan(inputs: plan.inputs, since: max(plan.since, lastPass.addingTimeInterval(-Self.day)))
    }

    public mutating func finish(_ result: ArchiveReport, began: Date, full: Bool) {
        guard result.complete else {
            if full || (result.totals?.queued ?? 0) > 0 { fullPassRequired = true }
            return
        }
        lastPass = began
        if full {
            lastFullPass = began
            if let due = sweepDue, due <= began { sweepDue = nil }
        }
        fullPassRequired = (result.totals?.queued ?? 0) > 0
    }
}

/// A separate, user-requested spot check of prior acknowledgements. Deleted
/// mail and indexing lag both yield a miss. Neither authorizes a new write.
public struct ArchiveVerification: Sendable {
    public struct Sample: Equatable, Sendable {
        public fileprivate(set) var found = 0
        public fileprivate(set) var notFound: [ArchiveEvent] = []
        public var checked: Int { found + notFound.count }
    }

    public let sources: [ArchiveKind: Sample]
    public let asOf: Date
    public var missing: [ArchiveEvent] { ArchiveKind.allCases.flatMap { sources[$0]?.notFound ?? [] } }

    public static func verify(_ plan: ArchivePlan, root: URL, expectedAccount: String,
                              destination: any ArchiveDestination) async throws -> Self {
        guard !expectedAccount.isEmpty, destination.accountID == expectedAccount else {
            throw ArchiveWorker.Failure.wrongAccount
        }
        guard !plan.inputs.isEmpty else { throw ArchiveWorker.Failure.invalidPlan }
        try Task.checkCancellation()
        let ledger = try ArchiveLedger(directory: ArchiveWorker.directory(root: root, account: expectedAccount))
        var selected: [ArchiveKind: [ArchiveEvent]] = [:]
        do {
            for kind in ArchiveKind.allCases where plan.inputs[kind] != nil {
                selected[kind] = try await ledger.recentConfirmed(for: kind.source)
            }
            // Don't hold the exclusive lock for the duration of network calls.
            await ledger.close()
        } catch {
            await ledger.close()
            throw error
        }
        var results: [ArchiveKind: Sample] = [:]
        for kind in ArchiveKind.allCases {
            guard let events = selected[kind] else { continue }
            var sample = Sample()
            for event in events {
                try Task.checkCancellation()
                if try await destination.contains(event) { sample.found += 1 }
                else { sample.notFound.append(event) }
            }
            results[kind] = sample
        }
        try Task.checkCancellation()
        return Self(sources: results, asOf: Date())
    }
}
