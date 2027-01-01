import ArchiveEngine
@testable import ArchiveFastmail
import CSQLite
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import RelaySources
import XCTest

final class PipelineTests: XCTestCase {
    func testSpotCheckFindsMovedUnreadCopyAndLeavesDeletedMailAlone() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let plan = try sources(root)
        let server = MailStore()
        let writer = try await server.connect()
        let worker = ArchiveWorker { try HistoryReader.scan(kind: $0, database: $1, since: $2, after: $3, limit: $4) }
        _ = try await worker.run(plan, root: root, expectedAccount: "account", destination: writer)
        let copies = await server.copies
        let moved = try XCTUnwrap(copies.first { $0.text.contains("Morning 🌞") })
        let deleted = try XCTUnwrap(copies.first { $0.text.contains("Missed call") })
        await server.moveToInboxAsUnread(moved)
        await server.remove(deleted)
        let before = await server.copies
        let check = try await ArchiveVerification.verify(plan, root: root, expectedAccount: "account",
                                                         destination: writer)
        XCTAssertEqual(check.sources[.message]?.found, 2)
        XCTAssertEqual(check.sources[.call]?.found, 1)
        XCTAssertEqual(check.sources[.voicemail]?.found, 1)
        XCTAssertEqual(check.missing.map(\.messageID), [deleted.messageID])
        let replay = try await worker.run(plan, root: root, expectedAccount: "account", destination: writer)
        XCTAssertEqual(replay.imported, 0)
        let after = await server.copies
        XCTAssertEqual(before, after)
    }

    func testHistoryThroughImportedMailAndSecondScan() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let plan = try sources(root)
        let server = MailStore()
        let worker = ArchiveWorker { try HistoryReader.scan(kind: $0, database: $1, since: $2, after: $3, limit: min(1, $4)) }
        let preview = try await worker.preview(plan)
        XCTAssertTrue(preview.complete)
        XCTAssertEqual(preview.sources[.message]?.total, 2)
        XCTAssertEqual(preview.sources[.call]?.total, 2)
        XCTAssertEqual(preview.sources[.voicemail]?.total, 1)

        let writer = try await server.connect()
        let first = try await worker.run(plan, root: root, expectedAccount: "account", destination: writer)
        XCTAssertTrue(first.complete)
        XCTAssertEqual(first.imported, 5)
        XCTAssertEqual(first.totals?.archived, 5)

        // Inspect the stored RFC 5322 content, independently of the input records.
        let copies = await server.copies
        XCTAssertEqual(copies.count, 5)
        XCTAssertEqual(Set(copies.map(\.messageID)).count, 5)
        XCTAssertTrue(copies.allSatisfy { $0.mailbox == "archive" && $0.seen })
        let incoming = try XCTUnwrap(copies.first { $0.text.contains("Morning 🌞") })
        let outgoing = try XCTUnwrap(copies.first { $0.text.contains("Good morning!") })
        XCTAssertEqual(incoming.received, "2024-01-01T00:00:00Z")
        XCTAssertEqual(incoming.reference, outgoing.reference)
        XCTAssertTrue(copies.contains { $0.text.contains("Missed call") })
        XCTAssertTrue(copies.contains { $0.text.contains("0:02:03") })
        XCTAssertTrue(copies.contains { $0.text.contains("Synthetic transcript") })

        // Open the same ledger again, then simulate a replacement Mac with
        // no ledger. Both must leave the remote message count unchanged.
        let next = try await worker.run(plan, root: root, expectedAccount: "account", destination: writer)
        XCTAssertEqual(next.imported, 0)
        XCTAssertEqual(next.matched, 0)
        XCTAssertEqual(next.totals?.archived, 5)
        // Simulate a legacy unread Inbox copy before rebuilding the local ledger.
        await server.moveToInboxAsUnread(incoming)
        let existing = await server.copies
        let fresh = try await worker.run(plan, root: root.appendingPathComponent("new"),
                                         expectedAccount: "account", destination: writer)
        XCTAssertEqual(fresh.matched, 5)
        XCTAssertEqual(fresh.imported, 0)
        let final = await server.copies
        XCTAssertEqual(final, existing)
    }

    func testImportAcceptedJustBeforeConnectionLoss() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let plan = try sources(root)
        let server = MailStore(dropFirstReceipt: true)
        let worker = ArchiveWorker { try HistoryReader.scan(kind: $0, database: $1, since: $2, after: $3, limit: $4) }
        let first = try await worker.run(plan, root: root, expectedAccount: "account",
                                         destination: server.connect())
        XCTAssertTrue(first.destinationFailed)
        XCTAssertEqual(first.totals?.uncertain, 1)
        let retry = try await worker.run(plan, root: root, expectedAccount: "account",
                                         destination: server.connect())
        XCTAssertEqual(retry.matched, 1)
        XCTAssertEqual(retry.imported, 4)
        XCTAssertEqual(retry.totals?.uncertain, 0)
        let copies = await server.copies
        XCTAssertEqual(copies.count, 5)
        XCTAssertEqual(Set(copies.map(\.messageID)).count, 5)
        XCTAssertTrue(copies.allSatisfy { $0.mailbox == "archive" && $0.seen })
    }

    private func sources(_ root: URL) throws -> ArchivePlan {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        func database(_ name: String, _ sql: String) throws -> URL {
            let file = root.appendingPathComponent(name)
            var db: OpaquePointer?
            defer { sqlite3_close(db) }
            guard sqlite3_open(file.path, &db) == SQLITE_OK, sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK
            else { throw CocoaError(.fileWriteUnknown) }
            return file
        }
        let messages = try database("messages.sqlite", """
            CREATE TABLE message(guid TEXT, date INTEGER, is_from_me INTEGER, service TEXT, text TEXT);
            INSERT INTO message VALUES ('one',725760000000000000,0,'iMessage','Morning 🌞'),
                ('two',725760001000000000,1,'SMS','Good morning!'),
                ('older',700000000000000000,0,'SMS','Outside window');
            CREATE TABLE chat(guid TEXT, chat_identifier TEXT);
            INSERT INTO chat VALUES('chat-fixture','Example');
            CREATE TABLE chat_message_join(chat_id INTEGER, message_id INTEGER);
            INSERT INTO chat_message_join VALUES(1,1),(1,2),(1,3);
            """)
        let calls = try database("calls.sqlite", """
            CREATE TABLE ZCALLRECORD(Z_PK INTEGER PRIMARY KEY, ZUNIQUE_ID TEXT, ZDATE REAL, ZDURATION REAL,
                                     ZORIGINATED INTEGER, ZANSWERED INTEGER, ZADDRESS TEXT);
            INSERT INTO ZCALLRECORD VALUES(1,'call-a',725760002,0,0,0,'Example'),(2,'call-b',725760003,123,1,1,'Example');
            """)
        let transcript = try NSKeyedArchiver.archivedData(withRootObject: ["transcriptionString": "Synthetic transcript"],
                                                            requiringSecureCoding: true)
        let hex = transcript.map { String(format: "%02x", $0) }.joined()
        let voicemail = try database("voicemail.sqlite", """
            CREATE TABLE ZSTOREDMESSAGE(Z_PK INTEGER PRIMARY KEY, ZRECORDUUID TEXT, ZDATECREATED REAL,
                                        ZMESSAGETYPE INTEGER, ZFROM TEXT, ZDURATION REAL, ZTRANSCRIPT BLOB);
            INSERT INTO ZSTOREDMESSAGE VALUES(1,'vm-a',725760004,0,'Example',15,X'\(hex)');
            """)
        return ArchivePlan(inputs: [.message: messages, .call: calls, .voicemail: voicemail],
                           since: Date(timeIntervalSinceReferenceDate: 725760000))
    }
}

/// In-memory Fastmail responses. The store deliberately permits duplicate IDs
/// so a duplicate upload is observable rather than hidden by the mock.
private actor MailStore {
    struct Copy: Sendable, Equatable {
        let messageID, reference, text: String
        var mailbox: String
        let received: String
        var seen: Bool
    }
    typealias JSON = [String: Any]
    let dropFirstReceipt: Bool
    private var pending: Data?
    private(set) var copies = [Copy]()

    init(dropFirstReceipt: Bool = false) { self.dropFirstReceipt = dropFirstReceipt }

    func remove(_ copy: Copy) {
        copies.removeAll { $0 == copy }
    }

    func moveToInboxAsUnread(_ copy: Copy) {
        guard let index = copies.firstIndex(of: copy) else { return XCTFail("Missing copy") }
        copies[index].mailbox = "inbox"
        copies[index].seen = false
    }

    func connect() async throws -> FastmailArchive {
        try await FastmailArchive.connect(token: "fixture") { request in try await self.respond(request) }
    }

    private func respond(_ request: URLRequest) throws -> (Data, URLResponse) {
        let url = try XCTUnwrap(request.url)
        func response(_ payload: JSON) throws -> (Data, URLResponse) {
            let http = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
            return (try JSONSerialization.data(withJSONObject: payload), http)
        }
        if request.httpMethod == "GET" {
            return try response([
                "apiUrl": "https://api.fastmail.com/jmap/api/", "uploadUrl": "https://api.fastmail.com/jmap/upload/{accountId}/",
                "primaryAccounts": ["urn:ietf:params:jmap:mail": "account"], "username": "owner@example.invalid",
                "accounts": ["account": ["isPersonal": true, "isReadOnly": false]]
            ])
        }
        let bytes = try XCTUnwrap(request.httpBody)
        if request.value(forHTTPHeaderField: "Content-Type") == "message/rfc822" {
            pending = bytes
            return try response(["accountId": "account", "size": bytes.count, "blobId": "upload"])
        }
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? JSON)
        let call = try XCTUnwrap((json["methodCalls"] as? [[Any]])?.first)
        let method = try XCTUnwrap(call[0] as? String)
        let args = try XCTUnwrap(call[1] as? JSON)
        var result: JSON = ["accountId": "account"]
        switch method {
        case "Mailbox/get":
            let rights = ["mayReadItems": true, "mayAddItems": true, "maySetSeen": true]
            result["list"] = [["role": "archive", "id": "archive", "myRights": rights] as JSON]
        case "Email/query":
            let filter = try XCTUnwrap(args["filter"] as? JSON)
            let header = try XCTUnwrap(filter["header"] as? [String])
            XCTAssertNil(filter["inMailbox"])
            let ids = copies.indices.filter { copies[$0].messageID == header.last }.map(String.init)
            result["ids"] = ids
            result["total"] = ids.count
        case "Email/get":
            let ids = try XCTUnwrap(args["ids"] as? [String])
            result["list"] = try ids.map { id -> JSON in
                let index = try XCTUnwrap(Int(id))
                return ["id": id, "messageId": [String(copies[index].messageID.dropFirst().dropLast())]]
            }
        case "Email/import":
            let email = try XCTUnwrap((args["emails"] as? [String: JSON])?["copy"])
            let raw = String(decoding: try XCTUnwrap(pending), as: UTF8.self)
            pending = nil
            let parts = raw.components(separatedBy: "\r\n\r\n")
            func header(_ name: String) throws -> String {
                let prefix = name + ": "
                let line = try XCTUnwrap(parts[0].components(separatedBy: "\r\n").first { $0.hasPrefix(prefix) })
                return String(line.dropFirst(prefix.count))
            }
            let body = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(parts.last), options: .ignoreUnknownCharacters))
            let boxes = try XCTUnwrap(email["mailboxIds"] as? [String: Bool])
            let flags = try XCTUnwrap(email["keywords"] as? [String: Bool])
            XCTAssertEqual(boxes, ["archive": true])
            XCTAssertEqual(flags, ["$seen": true])
            let id = String(copies.count)
            copies.append(Copy(messageID: try header("Message-ID"), reference: try header("References"),
                               text: String(decoding: body, as: UTF8.self),
                               mailbox: try XCTUnwrap(boxes.first(where: { $0.value })?.key),
                               received: try XCTUnwrap(email["receivedAt"] as? String), seen: flags["$seen"] == true))
            if dropFirstReceipt && copies.count == 1 { throw URLError(.networkConnectionLost) }
            result["created"] = ["copy": ["id": id]]
        default: XCTFail("Unexpected JMAP method")
        }
        return try response(["methodResponses": [[method, result, call[2]]]])
    }
}
