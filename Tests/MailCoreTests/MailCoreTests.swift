import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import MailCore

final class MailCoreTests: XCTestCase {
    func testPrivatePayloadAndIndependentDates() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let mail = Counts(inbox: 12, drafts: 4, unread: 6, asOf: now)
        let summary = ReminderSummary(count: 3, asOf: now.addingTimeInterval(-7200), partial: false)
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(summary)) as! [String: Any]
        XCTAssertEqual(Set(json.keys), ["count", "asOf", "partial"])
        let card = MailSnapshot(mail: mail, reminder: summary, now: now)
        XCTAssertEqual(card.mailDate, now)
        XCTAssertEqual(card.reminderDate, summary.asOf)
        XCTAssertNil(MailSnapshot(mail: mail, reminder: nil).reminderCount)
        XCTAssertNil(MailSnapshot(mail: nil, reminder: summary).unread)
        XCTAssertEqual(ReminderSummary(count: 0, asOf: now, partial: true).replacing(summary, now: now), summary)
        XCTAssertEqual(ReminderSummary(count: 0, asOf: now, partial: false).replacing(summary, now: now)?.count, 0)
        XCTAssertNil(ReminderSummary(count: -1, asOf: now, partial: false).replacing(nil, now: now))
        XCTAssertNil(ReminderSummary(count: 1, asOf: now.addingTimeInterval(600), partial: false).replacing(nil, now: now))
    }

    func testClockCorrectionDoesNotFreezeMailCounts() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let first = Counts(inbox: 4, drafts: 1, unread: 0, asOf: now.addingTimeInterval(7200))
        let refreshed = Counts(inbox: 7, drafts: 2, unread: 3, asOf: now)
        XCTAssertNil(first.replacing(nil, now: now))
        XCTAssertEqual(refreshed.replacing(first, now: now), refreshed)
        XCTAssertEqual(first.replacing(refreshed, now: now), refreshed)
        XCTAssertNil(first.replacing(first, now: now))
    }

    func testMailCountsKeepNewerReadingsAndAllowOneMinuteOfSkew() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let current = Counts(inbox: 6, drafts: 2, unread: 2, asOf: now)
        let newer = Counts(inbox: 7, drafts: 1, unread: 1, asOf: now.addingTimeInterval(60))
        let tied = Counts(inbox: 8, drafts: 1, unread: 1, asOf: now)
        XCTAssertEqual(newer.replacing(nil, now: now), newer)
        XCTAssertEqual(current.replacing(newer, now: now), newer)
        XCTAssertEqual(tied.replacing(current, now: now), tied)
        XCTAssertEqual(newer.replacing(current, now: now.addingTimeInterval(-1)), current)
    }

    private func response(_ request: URLRequest, _ body: Any) throws -> (Data, URLResponse) {
        (try JSONSerialization.data(withJSONObject: body),
         HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }

    func testOnlyMetadataAndDeduplicatedUnread() async throws {
        var requests = 0
        let result = try await Fastmail.fetch(token: "fixture") { req in
            requests += 1
            XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"), "Bearer fixture")
            if req.httpMethod == "GET" {
                XCTAssertEqual(req.url?.host, "api.fastmail.com")
                return try self.response(req, ["apiUrl":"https://example.api.fastmail.com/jmap/api/",
                    "primaryAccounts":["urn:ietf:params:jmap:mail":"account"]] as [String:Any])
            }
            XCTAssertEqual(req.url?.host, "example.api.fastmail.com")
            let json = try JSONSerialization.jsonObject(with: req.httpBody!) as! [String: Any]
            let call = (json["methodCalls"] as! [[Any]])[0]
            let args = call[1] as! [String: Any]
            XCTAssertEqual(args["accountId"] as? String, "account")
            var payload: [String:Any] = ["accountId":"account"]
            if requests == 2 {
                XCTAssertEqual(call[0] as? String, "Mailbox/get")
                XCTAssertEqual(args["properties"] as? [String], ["id","role","totalEmails","unreadEmails"])
                payload["list"] = [["role":"inbox","id":"i","totalEmails":7,"unreadEmails":4],
                                   ["role":"drafts","id":"d","totalEmails":3,"unreadEmails":2]]
            } else {
                XCTAssertEqual(call[0] as? String, "Email/query")
                XCTAssertEqual(args["limit"] as? Int, 0)
                XCTAssertEqual(args["calculateTotal"] as? Bool, true)
                payload["total"] = 5
            }
            return try self.response(req, ["methodResponses":[[call[0],payload,call[2]]]])
        }
        XCTAssertEqual(requests, 3)
        XCTAssertEqual([result.inbox,result.drafts,result.unread],[7,3,5])
    }

    func testRejectUntrustedDiscovery() async throws {
        for url in ["https://api.fastmail.com.example.com/jmap/api/", "http://api.fastmail.com/jmap/api/",
                    "https://name@api.fastmail.com/jmap/api/", "https://api.fastmail.com/other"] {
            var requests = 0
            do {
                _ = try await Fastmail.fetch(token: "fixture") { req in
                    requests += 1
                    return try self.response(req, ["apiUrl":url,
                        "primaryAccounts":["urn:ietf:params:jmap:mail":"account"]] as [String:Any])
                }
                XCTFail("Unsafe API address")
            } catch let error as MailFailure {
                XCTAssertEqual(error.message,"Check API address")
            }
            XCTAssertEqual(requests,1)
        }
    }
}
