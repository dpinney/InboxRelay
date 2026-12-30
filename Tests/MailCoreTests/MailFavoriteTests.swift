#if os(macOS)
import CoreGraphics
import XCTest
@testable import MailCore

final class MailFavoriteTests: XCTestCase {
    func testOnlyRemindMeUsesTheFavoriteAndRetainsAnExplicitShortcut() throws {
        for mode in [MailboxMode.appleMail, .counts] {
            XCTAssertEqual(MailboxRoute.allCases.filter { MailFavorite.handles($0, mode: mode) }, [.remindMe])
        }
        XCTAssertFalse(MailFavorite.handles(.remindMe, mode: .individual))
        XCTAssertFalse(MailFavorite.handles(.remindMe, mode: .bundled))
        XCTAssertEqual(MailFavorite.bundleID, "com.apple.mail")
    }

    func testCommandFiveWithoutPostingToAnyApplication() throws {
        let keys = try XCTUnwrap(MailFavorite.keyPair())
        XCTAssertEqual(keys.down.type, .keyDown)
        XCTAssertEqual(keys.up.type, .keyUp)
        for key in [keys.down, keys.up] {
            XCTAssertEqual(key.getIntegerValueField(.keyboardEventKeycode), 23)
            XCTAssertEqual(key.flags, .maskCommand)
        }
    }

    func testNoPostingOnLostFocusPermissionFailureOrExtraModifiers() {
        func allowed(_ pid: pid_t, _ front: pid_t?, _ id: String? = "com.apple.mail",
                     granted: Bool = true, held: CGEventFlags = []) -> Bool {
            MailFavorite.canPost(to: pid, frontPID: front, bundleID: id, allowed: granted, held: held)
        }
        XCTAssertTrue(allowed(42, 42))
        XCTAssertFalse(allowed(0, 0))
        XCTAssertFalse(allowed(42, nil))
        XCTAssertFalse(allowed(42, 43))
        XCTAssertFalse(allowed(42, 42, nil))
        XCTAssertFalse(allowed(42, 42, "com.apple.TextEdit"))
        XCTAssertFalse(allowed(42, 42, granted: false))
        for modifier in [CGEventFlags.maskControl, .maskShift, .maskAlternate] {
            XCTAssertFalse(allowed(42, 42, held: modifier))
        }
    }
}
#endif
