import Foundation
import XCTest
@testable import MailCore

final class RelayContinuityTests: XCTestCase {
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testRefreshOnActivationAndWhileOpen() {
        let policy = MailRefreshPolicy()
        func due(_ age: Double?, activating: Bool = true, connected: Bool = true) -> Bool {
            policy.shouldRefresh(connected: connected, mailDate: age.map { now.addingTimeInterval(-$0) },
                                 activating: activating, now: now)
        }
        XCTAssertFalse(due(nil, connected: false))
        XCTAssertTrue(due(nil))
        XCTAssertFalse(due(59))
        XCTAssertTrue(due(60))
        XCTAssertFalse(due(899, activating: false))
        XCTAssertTrue(due(900, activating: false))
        XCTAssertFalse(due(-60))
        XCTAssertTrue(due(-3600))
    }

    func testActivationDoesNotHammerOfflineServiceOrFreezeAfterClockChange() {
        var policy = MailRefreshPolicy()
        policy.recordAttempt(at: now)
        for seconds in [0.0, 10, 59, 60, -7200] {
            XCTAssertEqual(policy.shouldRefresh(connected: true, mailDate: nil, activating: true,
                                                now: now.addingTimeInterval(seconds)),
                           seconds < 0 || seconds >= 60)
        }
    }

    func testCancelledRequestDoesNotConsumeForegroundRefresh() {
        var policy = MailRefreshPolicy()
        let old = now.addingTimeInterval(-180)
        policy.recordAttempt(at: now)
        XCTAssertFalse(policy.due(connected: true, mailDate: old, activating: true, busy: true, now: now))
        policy.cancelled()
        XCTAssertTrue(policy.due(connected: true, mailDate: old, activating: false, busy: false, now: now))
        policy.recordAttempt(at: now)
        XCTAssertFalse(policy.due(connected: true, mailDate: old, activating: true, busy: false, now: now))
        XCTAssertTrue(policy.due(connected: true, mailDate: old, activating: false, busy: false,
                                 now: now.addingTimeInterval(60)))
    }

    func testNewWidgetReadingSatisfiesDeferredActivation() {
        var policy = MailRefreshPolicy()
        policy.recordAttempt(at: now)
        XCTAssertFalse(policy.due(connected: true, mailDate: nil, activating: true, busy: true, now: now))
        XCTAssertFalse(policy.due(connected: true, mailDate: now, activating: false, busy: false, now: now))
        XCTAssertFalse(policy.due(connected: true, mailDate: now, activating: false, busy: false,
                                  now: now.addingTimeInterval(61)))
        XCTAssertTrue(policy.due(connected: true, mailDate: now, activating: false, busy: false,
                                 now: now.addingTimeInterval(900)))
    }

    func testArchiveCheckInIsMinimalAndExpiresWithoutAnotherUpdate() throws {
        for state in [RelayCheckIn.State.checked, .catchingUp, .needsAttention, .paused] {
            let reading = RelayCheckIn(state: state, asOf: now)
            let data = try JSONEncoder().encode(reading)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(Set(json.keys), ["state", "asOf"])
            XCTAssertEqual(RelayCheckIn.decode(data, now: now), reading)
            XCTAssertFalse(reading.isStale(at: now.addingTimeInterval(599)))
            XCTAssertTrue(reading.isStale(at: now.addingTimeInterval(600)))
            XCTAssertTrue(reading.isStale(at: now.addingTimeInterval(-120)))
            XCTAssertNil(RelayCheckIn.decode(data, now: now.addingTimeInterval(-120)))
        }
        XCTAssertNil(RelayCheckIn.decode(nil))
        XCTAssertNil(RelayCheckIn.decode(Data("invalid".utf8)))
        XCTAssertNil(RelayCheckIn.decode(Data(repeating: 0, count: 257)))
        let futureState = Data(#"{"state":"start","asOf":800000000}"#.utf8)
        XCTAssertNil(RelayCheckIn.decode(futureState, now: now))
    }
}
