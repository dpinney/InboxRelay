import ArchiveEngine
import Foundation
import XCTest

final class ArchiveStopTests: XCTestCase {
    private let files = FileManager.default
    private func temporary() -> URL {
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    func testFailedKeychainPauseSurvivesRestartAndOnlyBlocksThatApproval() throws {
        let root = temporary(), approval = UUID()
        let account = "private-account@example.invalid"
        func lock(_ account: String, _ approval: UUID?, _ edition: String = "testflight") -> ArchiveStop {
            ArchiveStop(root: root, edition: edition, account: account, approval: approval)
        }
        let current = lock(account, approval)
        XCTAssertFalse(current.blocksLaunch)
        XCTAssertFalse(files.fileExists(atPath: root.path))
        let failure = current.pause {
            // Even a crash at this point leaves an effective local stop.
            XCTAssertTrue(lock(account, approval).blocksLaunch)
            throw CocoaError(.fileWriteNoPermission)
        }
        XCTAssertEqual(failure, .localOnly)
        XCTAssertTrue(lock(account, approval).blocksLaunch)
        XCTAssertFalse(lock(account, UUID()).blocksLaunch)
        XCTAssertFalse(lock("other", approval).blocksLaunch)
        XCTAssertFalse(lock(account, approval, "development").blocksLaunch)
        let directory = root.appendingPathComponent("Pauses")
        let marker = try XCTUnwrap(files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)
        XCTAssertNotNil(UUID(uuidString: marker.lastPathComponent))
        XCTAssertFalse(marker.path.contains(account))
        XCTAssertEqual(try Data(contentsOf: marker).count, 0)
        current.retire()
        XCTAssertFalse(lock(account, approval).blocksLaunch)
    }

    func testLegacyWriterKeepsRunningUntilThereIsAnExplicitStop() {
        let root = temporary()
        let original = ArchiveStop(root: root, edition: "development", account: "sample", approval: nil)
        XCTAssertFalse(original.blocksLaunch)
        XCTAssertNil(original.pause {})
        let restored = ArchiveStop(root: root, edition: "development", account: "sample", approval: nil)
        XCTAssertTrue(restored.blocksLaunch)
        let restarted = ArchiveStop(root: root, edition: "development", account: "sample", approval: UUID())
        XCTAssertFalse(restarted.blocksLaunch)
        XCTAssertTrue(restarted.place())
        original.retire()
        XCTAssertTrue(restarted.blocksLaunch)
    }

    func testFailedLocalStopStillAttemptsKeychainAndReportsDoubleFailure() throws {
        let file = temporary()
        try Data([1]).write(to: file)
        let stop = ArchiveStop(root: file, edition: "test", account: "sample", approval: nil)
        var attempts = 0
        XCTAssertNil(stop.pause { attempts += 1 })
        XCTAssertEqual(stop.pause {
            attempts += 1
            throw CocoaError(.fileWriteNoPermission)
        }, .sessionOnly)
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(try Data(contentsOf: file), Data([1]))
    }

    func testRetainTheChosenStartOnlyForUnchangedInputsOrSubsets() {
        let date = Date(timeIntervalSince1970: 1_770_000_000)
        let messages = URL(fileURLWithPath: "/sample/chat.db")
        let calls = URL(fileURLWithPath: "/sample/CallHistory.storedata")
        let selected: [ArchiveKind: URL] = [.message: messages, .call: calls]
        let subset: [ArchiveKind: URL] = [.message: messages]
        XCTAssertEqual(ArchivePlan.retainedStart(date, from: selected, to: selected), date)
        XCTAssertEqual(ArchivePlan.retainedStart(date, from: selected, to: subset), date)
        XCTAssertNil(ArchivePlan.retainedStart(nil, from: selected, to: subset))
        XCTAssertNil(ArchivePlan.retainedStart(date, from: selected, to: [:]))
        XCTAssertNil(ArchivePlan.retainedStart(date, from: subset, to: selected))
        XCTAssertNil(ArchivePlan.retainedStart(date, from: selected,
                                              to: [.message: URL(fileURLWithPath: "/other/chat.db")]))
    }
}
