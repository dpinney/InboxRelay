import ArchiveEngine
import ArchiveLedger
import Foundation
import XCTest

/// Reproducible adversarial inputs. Never read any actual message store.
/// Each seed changes page order, visibility, timing of faults and batch size.
private struct ScenarioRNG: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return state ^ (state >> 29)
    }
}

private actor IntermittentMailbox: ArchiveDestination {
    nonisolated let accountID = "synthetic"
    private var rng: ScenarioRNG
    private var entries = Set<ArchiveEvent>()
    private var indexLag = [ArchiveEvent: Int]()
    private var failedOnce = Set<ArchiveEvent>()
    private var repeatedWrites = 0
    private var faults = true
    private let jitter: UInt64

    init(seed: UInt64, jitter: UInt64) {
        self.rng = ScenarioRNG(state: seed)
        self.jitter = jitter
    }

    private func delay() async {
        if jitter > 0 {
            try? await Task.sleep(nanoseconds: UInt64.random(in: 0...jitter, using: &rng) * 1_000_000)
        }
    }

    func contains(_ event: ArchiveEvent) async throws -> Bool {
        await delay()
        if faults, rng.next().isMultiple(of: 13) { throw URLError(.timedOut) }
        if let skips = indexLag[event], skips > 0 {
            indexLag[event] = skips - 1
            return false
        }
        return entries.contains(event)
    }

    func store(_ item: ArchiveItem) async -> ArchiveLedger.Outcome {
        await delay()
        let fault = faults ? rng.next() % 7 : 6
        if fault == 0 && failedOnce.insert(item.event).inserted { return .failedBeforeWrite }
        if !entries.insert(item.event).inserted { repeatedWrites += 1 }
        if fault == 1 {
            // Server accepted the message but the response was lost, and
            // search hasn't indexed the copy yet.
            indexLag[item.event] = Int(rng.next() % 4) + 1
            return .ambiguous
        }
        return .confirmed
    }

    func restoreNetwork() { faults = false }
    func summary() -> (Set<ArchiveEvent>, Int) { (entries, repeatedWrites) }
    func remove(_ event: ArchiveEvent) { entries.remove(event) }
}

final class ArchiveRecoveryStressTests: XCTestCase {
    private enum Violation: Error { case failed(seed: UInt64, step: String) }

    private func exercise(_ seed: UInt64, jitter: UInt64, largePages: Bool = false) async throws -> Int {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var rng = ScenarioRNG(state: seed)
        let epoch = Date(timeIntervalSince1970: 1_700_000_000)
        let kinds = ArchiveKind.allCases
        let plan = ArchivePlan(inputs: Dictionary(uniqueKeysWithValues: kinds.map {
            ($0, root.appendingPathComponent($0.rawValue + ".fixture"))
        }), since: epoch)
        let mailbox = IntermittentMailbox(seed: rng.next(), jitter: jitter)
        let batch = largePages ? 40 : Int.random(in: 2...11, using: &rng)
        var all: [ArchiveKind: [HistoryRecord]] = [:]
        var expected = Set<ArchiveEvent>()
        for kind in kinds {
            let count = Int.random(in: largePages ? 129...257 : 5...25, using: &rng)
            for id in 0..<count {
                let row = HistoryRecord(kind: kind, sourceID: String(id), conversationID: String(id % 3),
                    date: epoch.addingTimeInterval(Double(rng.next() % 1000)),
                    outgoing: rng.next().isMultiple(of: 2), correspondent: "Sample",
                    title: "Fixture", body: "Synthetic \(id)", incomplete: id % 5 == 0)
                all[kind, default: []].append(row)
                expected.insert(ArchiveItem(accountID: mailbox.accountID, record: row).event)
            }
        }
        let deliveryCount = expected.count
        // Reopen the real SQLite ledger on every pass. The early passes
        // provide incomplete, unordered and overlapping pages.
        var drained = false
        for pass in 0..<30 {
            if pass == 5 { await mailbox.restoreNetwork() }
            var input = all
            for kind in kinds {
                input[kind]?.shuffle(using: &rng)
                if pass < 5 { input[kind]?.removeLast(Int(rng.next() % 5)) }
                if let duplicate = input[kind]?.first { input[kind]?.append(duplicate) }
            }
            let missing = pass < 3 ? kinds.randomElement(using: &rng) : nil
            let width = largePages
                ? [7, 8, 9, 39, 40, 41, 127, 128][pass % 8]
                : Int.random(in: 1...8, using: &rng)
            if largePages {
                // Repeat one event within a page and one across its boundary.
                for kind in kinds {
                    guard var rows = input[kind], rows.count >= width else { continue }
                    rows.insert(rows[0], at: 1)
                    rows.insert(rows[width - 1], at: width)
                    input[kind] = rows
                }
            }
            let snapshot = input
            let worker = ArchiveWorker(batchSize: batch) { kind, _, _, cursor, _ in
                if kind == missing { throw CocoaError(.fileReadNoPermission) }
                let rows = snapshot[kind] ?? []
                let end = min(Int(cursor) + width, rows.count)
                return HistoryPage(records: Array(rows[Int(cursor)..<end]),
                                   next: end < rows.count ? Int64(end) : nil, skipped: 0)
            }
            let report = try await worker.run(plan, root: root, expectedAccount: mailbox.accountID, destination: mailbox)
            let (actual, repeats) = await mailbox.summary()
            guard repeats == 0, actual.isSubset(of: expected) else {
                throw Violation.failed(seed: seed, step: "duplicate or unexpected write, pass \(pass)")
            }
            if pass >= 5, report.complete, report.review.isEmpty, report.totals?.queued == 0 {
                guard actual == expected, report.totals?.archived == deliveryCount else {
                    throw Violation.failed(seed: seed, step: "false completion")
                }
                drained = true
                break
            }
        }
        guard drained else { throw Violation.failed(seed: seed, step: "queue never drained") }

        // Delete one known, recent copy per source. Neither a verification
        // nor a complete replay is allowed to silently restore those copies.
        let directory = ArchiveWorker.directory(root: root, account: mailbox.accountID)
        let samples = try ArchiveLedger.recentConfirmed(in: directory, for: [.call, .voicemail, .message])
        var removed = Set<ArchiveEvent>()
        for sample in samples.values {
            if let event = sample.first {
                removed.insert(event)
                expected.remove(event)
                await mailbox.remove(event)
            }
        }
        let verification = try await ArchiveVerification.verify(plan, root: root,
            expectedAccount: mailbox.accountID, destination: mailbox)
        guard removed.count == kinds.count, Set(verification.missing) == removed else {
            throw Violation.failed(seed: seed, step: "verification missed a gap")
        }
        let replay = ArchiveWorker { [all] kind, _, _, _, _ in
            HistoryPage(records: all[kind] ?? [], next: nil, skipped: 0)
        }
        let result = try await replay.run(plan, root: root, expectedAccount: mailbox.accountID, destination: mailbox)
        let (final, duplicates) = await mailbox.summary()
        guard result.imported == 0, final == expected, duplicates == 0 else {
            throw Violation.failed(seed: seed, step: "deleted copy resurrected")
        }
        return deliveryCount
    }

    func testReplayAcrossProductionBatchAndPageBoundaries() async throws {
        _ = try await exercise(731, jitter: 0, largePages: true)
    }

    func testRecoveryWithUnstableSyncAndAmbiguousWrites() async throws {
        let env = ProcessInfo.processInfo.environment
        let first = UInt64(env["RELAY_FIRST_SEED"] ?? "") ?? 1
        let seconds = min(UInt64(env["RELAY_STRESS_SECONDS"] ?? "") ?? 0, 43_200)
        let jitter = min(UInt64(env["RELAY_JITTER_MS"] ?? "") ?? 0, 1000)
        let largePages = env["RELAY_STRESS_LARGE"] == "1"
        let start = ProcessInfo.processInfo.systemUptime
        var iterations: UInt64 = 0
        var events = 0
        var last = start
        repeat {
            try Task.checkCancellation()
            events += try await exercise(first &+ iterations, jitter: jitter, largePages: largePages)
            iterations += 1
            let now = ProcessInfo.processInfo.systemUptime
            if seconds > 0, now - last >= 60 {
                let line = "seconds=\(Int(now - start)) seeds=\(iterations) events=\(events) last=\(first &+ iterations - 1)\n"
                FileHandle.standardOutput.write(Data(line.utf8))
                last = now
            }
        } while iterations < 3 || ProcessInfo.processInfo.systemUptime - start < Double(seconds)
        print("Verified \(iterations) recovery scenarios, \(events) distinct synthetic records, start seed \(first).")
    }
}
