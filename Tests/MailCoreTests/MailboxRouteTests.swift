import Foundation
import XCTest
@testable import MailCore

final class MailboxRouteTests: XCTestCase {
    func testMailboxPickerOrderAndDestinations() {
        let routes = MailboxRoute.allCases
        XCTAssertEqual(routes.map(\.title), ["Drafts", "Inbox", "Remind Me", "Unread"])
        XCTAssertEqual(routes.map { $0.widgetURL.absoluteString }, [
            "inboxrelay://drafts", "inboxrelay://inbox", "inboxrelay://remindme", "inboxrelay://unread"
        ])
    }

    func testEachTileHasItsOwnRouteAndOneShotLaunch() throws {
        XCTAssertEqual(Set(MailboxRoute.allCases.map(\.widgetURL)).count, 4)
        for route in MailboxRoute.allCases {
            let open = try XCTUnwrap(MailboxRoute(widgetURL: route.widgetURL))
            XCTAssertEqual(open, route)
            var queue = MailboxQueue()
            queue.enqueue(open)
            XCTAssertNil(queue.take(active: false))
            XCTAssertEqual(queue.take(active: true), route)
            XCTAssertNil(queue.take(active: true))
        }
        XCTAssertEqual(MailboxRoute(widgetURL: URL(string: "inboxrelay://remindMe/")!), .remindMe)
    }

    func testStrictInputAndNoCallbackLoop() {
        for suffix in ["inbox?name=Other", "inbox/drafts", "me@inbox", "inbox#link", "drafts:123", "mail", ""] {
            XCTAssertNil(MailboxRoute(widgetURL: URL(string: "inboxrelay://" + suffix)!))
        }
        for route in MailboxRoute.allCases {
            let url = URL(string: route.failureURL.absoluteString + "?errorMessage=inboxrelay%3A%2F%2Fdrafts")!
            XCTAssertEqual(MailboxRoute(failedShortcut: url), route)
            XCTAssertNil(MailboxRoute(widgetURL: url))
        }
        XCTAssertNil(MailboxRoute(failedShortcut: URL(string: "other://setup/drafts")!))
    }

    func testShortcutNamesInputsAndErrors() throws {
        for route in MailboxRoute.allCases {
            let url = try XCTUnwrap(route.shortcut(.bundled))
            let parts = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
            XCTAssertEqual(parts.scheme, "shortcuts")
            XCTAssertEqual(parts.host, "x-callback-url")
            XCTAssertEqual(parts.path, "/run-shortcut")
            let items = Dictionary(uniqueKeysWithValues: parts.queryItems!.map { ($0.name, $0.value!) })
            XCTAssertEqual(items, ["name":"InboxRelay Mail", "input":"text", "text":route.title,
                                   "x-error":route.failureURL.absoluteString])
            XCTAssertNil(route.shortcut(.appleMail))
        }
        XCTAssertNil(MailboxRoute.remindMe.shortcut(.counts))
        XCTAssertNil(MailboxRoute.remindMe.shortcut(.mobile))
        XCTAssertTrue(MailboxRoute.drafts.shortcut(.mobile)!.absoluteString.contains("name=MailDrafts&"))
        XCTAssertTrue(MailboxRoute.drafts.shortcut(.counts)!.absoluteString.contains("text=Drafts&"))
        XCTAssertTrue(MailboxRoute.remindMe.shortcut(.individual)!.absoluteString.contains("name=InboxRelay%20Remind%20Me&"))
    }
}
