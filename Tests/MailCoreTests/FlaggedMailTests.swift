import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import MailCore

final class FlaggedMailTests: XCTestCase {
    typealias Object = [String: Any]

    private func read(flags: Bool, extra: [Any], retry: Bool = false) async throws -> Counts {
        var requests = 0
        var rounds = 0
        let result = try await Fastmail.fetch(token: "fixture", includeFlagged: flags) { request in
            requests += 1
            let url = try XCTUnwrap(request.url)
            func reply(_ object: Object) throws -> (Data, URLResponse) {
                let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
                return (try JSONSerialization.data(withJSONObject: object), response)
            }
            guard let data = request.httpBody else {
                return try reply(["apiUrl": "https://api.fastmail.com/jmap/api/",
                                  "primaryAccounts": ["urn:ietf:params:jmap:mail": "account"]])
            }
            let envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? Object)
            let calls = try XCTUnwrap(envelope["methodCalls"] as? [[Any]])
            if calls.first?[2] as? String == "unique" {
                XCTAssertTrue(retry)
                XCTAssertEqual(calls.count, 1)
                return try reply(["methodResponses": [["Email/query", ["accountId": "account", "total": 99], "unique"]]])
            }
            rounds += 1
            XCTAssertEqual(calls.first?[0] as? String, "Mailbox/get")
            XCTAssertEqual(calls.count, flags ? 2 : 1)
            if flags {
                let flag = try XCTUnwrap(calls.last)
                XCTAssertEqual(flag[0] as? String, "Email/query")
                XCTAssertEqual(flag[2] as? String, "flags")
                let arguments = try XCTUnwrap(flag[1] as? Object)
                XCTAssertEqual(arguments["accountId"] as? String, "account")
                XCTAssertEqual(arguments["limit"] as? Int, 0)
                XCTAssertEqual(arguments["calculateTotal"] as? Bool, true)
                XCTAssertEqual(arguments["collapseThreads"] as? Bool, false)
                XCTAssertEqual(arguments["filter"] as? [String: String], ["hasKeyword": "$flagged"])
            }
            let boxes: [Object] = [
                ["role": "inbox", "id": "i", "totalEmails": 10, "unreadEmails": 3],
                ["role": "drafts", "id": "d", "totalEmails": 7, "unreadEmails": retry && rounds == 1 ? 1 : 0]
            ]
            let primary: [Any] = ["Mailbox/get", ["accountId": "account", "list": boxes], "counts"]
            let secondary: [Any] = retry && rounds == 1
                ? [["Email/query", ["accountId": "account", "total": 33], "flags"]] : extra
            return try reply(["methodResponses": [primary] + secondary])
        }
        XCTAssertEqual(requests, retry ? 4 : 2)
        XCTAssertEqual([result.inbox, result.drafts, result.unread], [10, 7, 3])
        return result
    }

    func testOnlyOptedInDevicesRequestFlagsAndUseOneRoundTripAfterDiscovery() async throws {
        for n in [0, 9, 800_000] {
            let reply: [Any] = [["Email/query", ["accountId": "account", "total": n], "flags"]]
            let ordinary = try await read(flags: false, extra: reply)
            XCTAssertNil(ordinary.flagged)
            let enabled = try await read(flags: true, extra: reply)
            XCTAssertEqual(MailSnapshot(mail: enabled, reminder: nil).flagged, n)
        }
    }

    func testMalformedOrMismatchedFlagReplyCannotHideGoodTotals() async throws {
        let examples: [[Any]] = [
            [], [NSNull()], [["error", ["type": "rateLimit"], "flags"]],
            [["Email/query", ["accountId": "account", "total": "9"], "flags"]],
            [["Email/query", ["accountId": "account", "total": -1], "flags"]],
            [["Email/query", ["accountId": "account", "total": 9_007_199_254_740_992], "flags"]],
            [["Email/query", ["accountId": "another", "total": 3], "flags"]],
            [["Email/query", ["accountId": "account", "total": 3], "different"]],
            [["Email/query", ["accountId": "account", "total": 3], "flags"], ["error", [:], "flags"]]
        ]
        for example in examples {
            let counts = try await read(flags: true, extra: example)
            XCTAssertNil(counts.flagged)
        }
    }

    func testInconsistentUnreadRefetchesWholeSnapshot() async throws {
        let latest = try await read(flags: true, extra: [["Email/query", ["accountId": "account", "total": 6], "flags"]], retry: true)
        XCTAssertEqual(latest.flagged, 6)
    }

    func testEarlierCacheDecodesAndPreservesUnavailableState() throws {
        let data = Data(#"{"inbox":3,"drafts":0,"unread":1,"asOf":600000000}"#.utf8)
        let before = try JSONDecoder().decode(Counts.self, from: data)
        XCTAssertNil(before.flagged)
        XCTAssertEqual(before.inbox, 3)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(before)) as? Object)
        XCTAssertNil(object["flagged"])
        XCTAssertNil(MailSnapshot(mail: nil, reminder: nil).flagged)
    }
}
