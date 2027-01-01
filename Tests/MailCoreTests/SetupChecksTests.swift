import Foundation
import XCTest
@testable import MailCore

final class SetupChecksTests: XCTestCase {
    private let sample = Date(timeIntervalSince1970: 1_800_000_000)

    func testProtectedCredentialsNeverLookLikeAFirstInstall() {
        var setup = MailSetup()
        setup.inspect(mailDate: nil) { throw MailFailure(message: "Unlock the device to access Keychain.") }
        XCTAssertEqual(setup.access, .unavailable(.unlock))
        XCTAssertFalse(setup.canEnterToken)
        setup.inspect(mailDate: nil) { throw CocoaError(.fileReadNoPermission) }
        XCTAssertEqual(setup.access, .unavailable(.storage))
        XCTAssertFalse(setup.canEnterToken)
        setup.inspect(mailDate: sample) { true }
        XCTAssertTrue(setup.connected)
        XCTAssertTrue(setup.canEnterToken)
    }

    func testInitialFailureStaysVisibleUntilFixedOrDismissed() {
        var setup = MailSetup()
        setup.failed(MailFailure(message: "Check JMAP token"), testingToken: true)
        setup.inspect(mailDate: nil) { false }
        XCTAssertEqual(setup.access, .absent)
        XCTAssertEqual(setup.tokenIssue, .credentials)
        XCTAssertTrue(setup.canEnterToken)
        setup.succeeded(connectedNewToken: true)
        setup.inspect(mailDate: sample) { true }
        XCTAssertTrue(setup.connected)
        XCTAssertNil(setup.tokenIssue)
    }

    func testUnreadableRecordRequiresExplicitRemovalBeforeSetup() {
        var setup = MailSetup()
        setup.inspect(mailDate: nil) { throw MailFailure(message: "Unable to read the saved Keychain item.") }
        XCTAssertEqual(setup.access, .unavailable(.unreadable))
        XCTAssertFalse(setup.canEnterToken)
        setup.inspect(mailDate: nil) { false }
        XCTAssertEqual(setup.access, .absent)
        XCTAssertTrue(setup.canEnterToken)
    }

    func testReplacementFailureDoesNotBreakSavedToken() {
        var setup = MailSetup()
        setup.inspect(mailDate: sample) { true }
        setup.failed(MailFailure(message: "Check mail access"), testingToken: true)
        XCTAssertTrue(setup.connected)
        XCTAssertNil(setup.connectionIssue)
        XCTAssertEqual(setup.tokenIssue, .credentials)
        setup.succeeded(connectedNewToken: false)
        XCTAssertEqual(setup.tokenIssue, .credentials)
        setup.clearTokenIssue()
        XCTAssertNil(setup.tokenIssue)
    }

    func testOnlyNewerWidgetDataClearsARefreshFailure() {
        var setup = MailSetup()
        setup.inspect(mailDate: sample) { true }
        setup.failed(MailFailure(message: "Offline"), testingToken: false)
        for stale in [nil, sample.addingTimeInterval(-5), sample] {
            setup.inspect(mailDate: stale) { true }
            XCTAssertEqual(setup.connectionIssue, .offline)
        }
        setup.inspect(mailDate: sample.addingTimeInterval(1)) { true }
        XCTAssertNil(setup.connectionIssue)
        setup.failed(MailFailure(message: "Check mailboxes"), testingToken: false)
        setup.inspect(mailDate: nil) { false }
        XCTAssertNil(setup.connectionIssue)
    }

    func testRecoveryAdviceNeverEchoesRawErrors() {
        let examples: [(String, MailSetup.Issue)] = [
            ("Fastmail rate limit", .rateLimit), ("Unread timeout", .timeout),
            ("Counts TLS", .network), ("Session DNS", .network), ("Counts changed", .changed),
            ("Keychain unavailable (-123).", .storage), ("Check mailboxes", .mailboxes),
            ("Session HTTP 502", .service), ("server text /private/sensitive", .service)
        ]
        for (message, expected) in examples {
            XCTAssertEqual(MailSetup.Issue(MailFailure(message: message)), expected)
        }
        let error = NSError(domain: "test", code: 0, userInfo: [NSLocalizedDescriptionKey: "private text"])
        XCTAssertEqual(MailSetup.Issue(error), .service)
    }

    func testPlatformFallbacksKeepSupportedShortcutMethods() {
        for mac in [true, false] {
            for saved in ["", "future", MailboxMode.bundled.rawValue, MailboxMode.appleMail.rawValue] {
                XCTAssertEqual(MailboxMode.resolve(saved, forMac: mac), mac ? .appleMail : .bundled)
            }
            for method in [MailboxMode.counts, .individual] {
                XCTAssertEqual(MailboxMode.resolve(method.rawValue, forMac: mac), method)
            }
            XCTAssertEqual(MailboxMode.resolve("mobile", forMac: mac), mac ? .appleMail : .mobile)
        }
    }
}
