import ArchiveEngine
import ArchiveLedger
import Foundation
import XCTest

private actor Destination: ArchiveDestination {
    nonisolated let accountID = "account"
    var entries: [ArchiveItem] = []
    var imported: Set<ArchiveEvent> = []
    var result: ArchiveLedger.Outcome = .confirmed
    var offline = false

    func contains(_ event: ArchiveEvent) async throws -> Bool {
        if offline { throw URLError(.notConnectedToInternet) }
        return imported.contains(event)
    }

    func store(_ item: ArchiveItem) async -> ArchiveLedger.Outcome {
        entries.append(item)
        if case .confirmed = result { imported.insert(item.event) }
        return result
    }

    func accept(_ event: ArchiveEvent) { imported.insert(event) }
    func setOffline(_ value: Bool) { offline = value }
    func respond(_ outcome: ArchiveLedger.Outcome) { result = outcome }
    func attempts() -> Int { entries.count }
}

final class ArchiveWorkerTests: XCTestCase {
    private let time = Date(timeIntervalSince1970: 1_700_000_000)
    private let store = URL(fileURLWithPath: "/example/chat.db")
    private var plan: ArchivePlan { ArchivePlan(inputs: [.message: store], since: time) }

    private func temporary() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func row(_ id: String, offset: Int = 0) -> HistoryRecord {
        HistoryRecord(kind: .message, sourceID: id, conversationID: "group", date: time.addingTimeInterval(Double(offset)),
                      outgoing: offset > 0, correspondent: "Example", title: "SMS", body: "Sample text", incomplete: offset > 0)
    }

    func testIdentifiersAreStableScopedAndHideSourceDetails() {
        let first = ArchiveItem(accountID: "account", record: row("one"))
        let again = ArchiveItem(accountID: "account", record: row("one"))
        let second = ArchiveItem(accountID: "account", record: row("two"))
        let other = ArchiveItem(accountID: "another", record: row("one"))
        XCTAssertEqual(first.event, again.event)
        XCTAssertEqual(first.event.messageID, "<message.27ae057d-ddcb-8064-af4f-6a4d00364a31@inboxrelay.invalid>")
        XCTAssertNotEqual(first.event, second.event)
        XCTAssertEqual(first.threadID, second.threadID)
        XCTAssertNotEqual(first.threadID, other.threadID)
        XCTAssertNotEqual(first.event, other.event)
        XCTAssertFalse(first.event.messageID.contains("one"))
    }

    func testPreviewAndReplayAcrossPagesIncludeLateSync() async throws {
        let root = temporary()
        let destination = Destination()
        let first = [row("old", offset: -1), row("one")]
        let second = [row("two", offset: 1), row("three", offset: 5)]
        let worker = ArchiveWorker(batchSize: 2) { _, _, _, cursor, _ in
            cursor == 0 ? HistoryPage(records: first, next: 13, skipped: 1)
                : HistoryPage(records: second, next: nil, skipped: 0)
        }
        let preview = try await worker.preview(plan)
        XCTAssertEqual(preview.sources[.message]?.incoming, 1)
        XCTAssertEqual(preview.sources[.message]?.outgoing, 2)
        XCTAssertEqual(preview.sources[.message]?.incomplete, 2)
        XCTAssertEqual(preview.sources[.message]?.skipped, 2)
        XCTAssertNil(preview.totals)
        let partial = try await worker.run(plan, root: root, expectedAccount: "account", destination: destination)
        XCTAssertFalse(partial.complete)
        XCTAssertEqual(partial.imported, 2)
        let full = try await worker.run(plan, root: root, expectedAccount: "account", destination: destination)
        XCTAssertTrue(full.complete)
        XCTAssertEqual(full.imported, 1)
        XCTAssertEqual(full.totals?.archived, 3)
        let late = [row("one"), row("late")]
        let another = ArchiveWorker { _, _, _, _, _ in HistoryPage(records: late, next: nil, skipped: 0) }
        let replay = try await another.run(plan, root: root, expectedAccount: "account", destination: destination)
        XCTAssertEqual(replay.imported, 1)
        XCTAssertEqual(replay.totals?.archived, 4)
        let count = await destination.attempts()
        XCTAssertEqual(count, 4)
    }
}

extension ArchiveWorkerTests {
    private func one() -> ArchiveWorker {
        let single = row("one")
        return ArchiveWorker { _, _, _, _, _ in HistoryPage(records: [single], next: nil, skipped: 0) }
    }

    func testWrongDestinationCannotEvenCreateAnArchive() async throws {
        let root = temporary()
        do {
            _ = try await one().run(plan, root: root, expectedAccount: "another", destination: Destination())
            XCTFail("Writer account changed")
        } catch ArchiveWorker.Failure.wrongAccount {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }

    func testNoBlindRetryOfAnUncertainSubmission() async throws {
        let root = temporary()
        let destination = Destination()
        await destination.respond(.ambiguous)
        let worker = one()
        let initial = try await worker.run(plan, root: root, expectedAccount: "account", destination: destination)
        let lost = try XCTUnwrap(initial.review.first)
        await destination.respond(.confirmed)
        let followUp = try await worker.run(plan, root: root, expectedAccount: "account", destination: destination)
        XCTAssertEqual(followUp.review, [lost])
        let before = await destination.attempts()
        XCTAssertEqual(before, 1)
        try await ArchiveWorker.retryAfterReview(lost, root: root, account: "account")
        // The user checked, but the original appears during the last preflight.
        await destination.accept(lost.event)
        let retried = try await worker.run(plan, root: root, expectedAccount: "account", destination: destination)
        XCTAssertEqual(retried.matched, 1)
        XCTAssertTrue(retried.review.isEmpty)
        let after = await destination.attempts()
        XCTAssertEqual(after, 1)
    }

    func testStaleReviewCannotReleaseANewerAmbiguousAttemptForTheSameEvent() async throws {
        let root = temporary(), destination = Destination()
        let worker = one()
        await destination.respond(.ambiguous)
        let first = try await worker.run(plan, root: root, expectedAccount: "account", destination: destination)
        let prior = try XCTUnwrap(first.review.first)
        try await ArchiveWorker.retryAfterReview(prior, root: root, account: "account")
        let second = try await worker.run(plan, root: root, expectedAccount: "account", destination: destination)
        let current = try XCTUnwrap(second.review.first)
        XCTAssertEqual(prior.event, current.event)
        XCTAssertNotEqual(prior, current)

        // A confirmation dialog from the first attempt is still open.
        do {
            try await ArchiveWorker.retryAfterReview(prior, root: root, account: "account")
            XCTFail("A previous review cannot approve the second attempt")
        } catch ArchiveWorker.Failure.missingReview {}
        await destination.respond(.confirmed)
        let held = try await worker.run(plan, root: root, expectedAccount: "account", destination: destination)
        XCTAssertEqual(held.review, [current])
        XCTAssertEqual(held.totals?.uncertain, 1)
        XCTAssertEqual(held.totals?.queued, 0)
        let before = await destination.attempts()
        XCTAssertEqual(before, 2)

        try await ArchiveWorker.retryAfterReview(current, root: root, account: "account")
        let recovered = try await worker.run(plan, root: root, expectedAccount: "account", destination: destination)
        XCTAssertTrue(recovered.review.isEmpty)
        XCTAssertEqual(recovered.imported, 1)
        XCTAssertEqual(recovered.totals?.archived, 1)
    }

    func testReviewCannotReopenACopyConfirmedByAnotherPass() async throws {
        let root = temporary(), destination = Destination()
        let worker = one()
        await destination.respond(.ambiguous)
        let first = try await worker.run(plan, root: root, expectedAccount: "account", destination: destination)
        let attempt = try XCTUnwrap(first.review.first)
        await destination.accept(attempt.event)
        let verified = try await worker.run(plan, root: root, expectedAccount: "account", destination: destination)
        XCTAssertEqual(verified.matched, 1)
        XCTAssertTrue(verified.review.isEmpty)
        do {
            try await ArchiveWorker.retryAfterReview(attempt, root: root, account: "account")
            XCTFail("Confirmed copies must stay confirmed")
        } catch ArchiveWorker.Failure.missingReview {}
        let replay = try await worker.run(plan, root: root, expectedAccount: "account", destination: destination)
        XCTAssertEqual(replay.totals?.archived, 1)
        XCTAssertEqual(replay.totals?.queued, 0)
        XCTAssertEqual(replay.matched, 0)
        let writes = await destination.attempts()
        XCTAssertEqual(writes, 1)
    }

    func testOfflinePreflightAndRefusedUploadAreRetryable() async throws {
        let root = temporary()
        let destination = Destination()
        let worker = one()
        await destination.setOffline(true)
        let offline = try await worker.run(plan, root: root, expectedAccount: "account", destination: destination)
        XCTAssertTrue(offline.destinationFailed)
        XCTAssertEqual(offline.totals?.queued, 1)
        let attempts = await destination.attempts()
        XCTAssertEqual(attempts, 0)
        await destination.setOffline(false)
        await destination.respond(.failedBeforeWrite)
        let refused = try await worker.run(plan, root: root, expectedAccount: "account", destination: destination)
        XCTAssertEqual(refused.totals?.queued, 1)
        XCTAssertEqual(refused.totals?.uncertain, 0)
        await destination.respond(.confirmed)
        let recovered = try await worker.run(plan, root: root, expectedAccount: "account", destination: destination)
        XCTAssertEqual(recovered.totals?.queued, 0)
        XCTAssertEqual(recovered.totals?.archived, 1)
    }

    func testUnavailableStoreDoesNotHideOtherSources() async throws {
        let item = row("one")
        let worker = ArchiveWorker { kind, _, _, _, _ in
            switch kind {
            case .call: throw CocoaError(.fileReadNoPermission)
            case .message: return HistoryPage(records: [item], next: nil, skipped: 0)
            case .voicemail: return HistoryPage(records: [], next: 0, skipped: 0)
            }
        }
        let selected = ArchivePlan(inputs: [.message: store, .call: store, .voicemail: store], since: time)
        let result = try await worker.preview(selected)
        XCTAssertFalse(result.complete)
        XCTAssertEqual(result.sources[.message]?.total, 1)
        XCTAssertTrue(result.sources[.call]?.unavailable == true)
        XCTAssertTrue(result.sources[.voicemail]?.unavailable == true)
    }
}
