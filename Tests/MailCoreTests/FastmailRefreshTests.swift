import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import MailCore

final class FastmailRefreshTests: XCTestCase {
    func testNewDeliveryReReadsBothCountsAndUsesMailboxTimestamp() async throws {
        let fixture = Fixture(totals: [6, 5])
        let counts = try await fixture.fetch()
        XCTAssertEqual(fixture.methods, ["Session", "Mailbox/get", "Email/query", "Mailbox/get", "Email/query"])
        XCTAssertEqual([counts.inbox, counts.drafts, counts.unread], [10, 3, 5])
        XCTAssertLessThanOrEqual(counts.asOf, try XCTUnwrap(fixture.mailboxDates.last))
        XCTAssertGreaterThanOrEqual(counts.asOf, try XCTUnwrap(fixture.mailboxDates.first))
    }

    func testReadDuringRefreshCanEliminateNeedForSecondQuery() async throws {
        let fixture = Fixture(totals: [1], clearDrafts: true)
        let counts = try await fixture.fetch()
        XCTAssertEqual(fixture.methods, ["Session", "Mailbox/get", "Email/query", "Mailbox/get"])
        XCTAssertEqual([counts.inbox, counts.drafts, counts.unread], [10, 3, 4])
    }

    func testNeverPublishConflictingCountsOrRetryErrors() async throws {
        let failures: [([Int], String, Int)] = [
            ([8, 1], "Counts changed", 5), ([-1], "Unread format", 3), ([], "Fastmail rate limit", 3)
        ]
        for (totals, message, requests) in failures {
            let fixture = Fixture(totals: totals)
            do {
                _ = try await fixture.fetch()
                XCTFail("Inconsistent or unverifiable counts")
            } catch let error as MailFailure {
                XCTAssertEqual(error.message, message)
            }
            XCTAssertEqual(fixture.methods.count, requests)
        }
    }

    // Intercept every request, including session discovery. No network access.
    private final class Fixture {
        var totals: [Int]
        let clearDrafts: Bool
        var methods: [String] = []
        var mailboxDates: [Date] = []

        init(totals: [Int], clearDrafts: Bool = false) {
            self.totals = totals
            self.clearDrafts = clearDrafts
        }

        func fetch() async throws -> Counts {
            try await Fastmail.fetch(token: "fixture") { request in
                typealias Object = [String: Any]
                let url = try XCTUnwrap(request.url)
                func reply(_ body: Object, _ status: Int = 200) throws -> (Data, URLResponse) {
                    let http = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil,
                                                             headerFields: nil))
                    return (try JSONSerialization.data(withJSONObject: body), http)
                }
                guard let data = request.httpBody else {
                    self.methods.append("Session")
                    return try reply(["apiUrl": "https://api.fastmail.com/jmap/api/",
                                      "primaryAccounts": ["urn:ietf:params:jmap:mail": "account"]])
                }
                let envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? Object)
                let calls = try XCTUnwrap(envelope["methodCalls"] as? [[Any]])
                let call = try XCTUnwrap(calls.first)
                let method = try XCTUnwrap(call[0] as? String)
                self.methods.append(method)
                var payload: Object = ["accountId": "account"]
                if method == "Mailbox/get" {
                    self.mailboxDates.append(Date())
                    let first = self.mailboxDates.count == 1
                    let boxes: [Object] = [
                        ["role": "inbox", "id": "i", "totalEmails": first ? 9 : 10, "unreadEmails": first ? 3 : 4],
                        ["role": "drafts", "id": "d", "totalEmails": 3, "unreadEmails": !first && self.clearDrafts ? 0 : 2]
                    ]
                    payload["list"] = boxes
                } else {
                    XCTAssertEqual(method, "Email/query")
                    guard !self.totals.isEmpty else { return try reply([:], 429) }
                    payload["total"] = self.totals.removeFirst()
                }
                return try reply(["methodResponses": [[method, payload, call[2]]]])
            }
        }
    }
}
