import Foundation
import XCTest
@testable import MailCore

final class MailboxRouteTests: XCTestCase {
    func testMailboxPickerOrderAndDestinations() {
        let routes = MailboxRoute.allCases
        XCTAssertEqual(routes.map(\.title), ["Drafts", "Inbox", "Unread"])
        XCTAssertEqual(routes.map { $0.widgetURL.absoluteString }, [
            "inboxrelay://drafts", "inboxrelay://inbox", "inboxrelay://unread"
        ])
    }

    func testEachActiveLinkHasItsOwnRouteAndOneShotLaunch() throws {
        XCTAssertEqual(Set(MailboxRoute.allCases.map(\.widgetURL)).count, 3)
        for route in MailboxRoute.allCases {
            let open = try XCTUnwrap(MailboxRoute(widgetURL: route.widgetURL))
            XCTAssertEqual(open, route)
            var queue = MailboxQueue()
            queue.enqueue(open)
            XCTAssertNil(queue.take(active: false))
            XCTAssertEqual(queue.take(active: true), route)
            XCTAssertNil(queue.take(active: true))
        }
    }

    func testRetiredRemindMeLinksAndShortcutCallbacksAreIgnored() throws {
        for path in ["remindme", "remindMe/", "setup/remindMe", "setup/remindMe?errorMessage=missing"] {
            let url = try XCTUnwrap(URL(string: "inboxrelay://" + path))
            XCTAssertNil(MailboxRoute(widgetURL: url))
            XCTAssertNil(MailboxRoute(failedShortcut: url))
        }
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

    func testSetupNamesMatchThePerMailboxShortcuts() throws {
        for route in MailboxRoute.allCases {
            for (mode, prefix) in [(MailboxMode.mobile, "Mail"), (.individual, "InboxRelay ")] {
                let name = try XCTUnwrap(route.individualShortcutName(mode))
                XCTAssertEqual(name, prefix + route.title)
                let url = try XCTUnwrap(route.shortcut(mode))
                let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
                XCTAssertEqual(items?.first { $0.name == "name" }?.value, name)
            }
            for mode: MailboxMode in [.appleMail, .counts, .bundled] {
                XCTAssertNil(route.individualShortcutName(mode))
            }
        }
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
        XCTAssertTrue(MailboxRoute.drafts.shortcut(.mobile)!.absoluteString.contains("name=MailDrafts&"))
        XCTAssertTrue(MailboxRoute.drafts.shortcut(.counts)!.absoluteString.contains("text=Drafts&"))
        XCTAssertTrue(MailboxRoute.unread.shortcut(.individual)!.absoluteString.contains("name=InboxRelay%20Unread&"))
    }
}
