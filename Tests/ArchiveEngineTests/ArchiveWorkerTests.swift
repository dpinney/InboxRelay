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
