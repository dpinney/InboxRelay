import ArchiveEngine
import ArchiveLedger
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import ArchiveFastmail

final class ArchiveFastmailTests: XCTestCase {
    private func example(_ kind: ArchiveKind = .message, outgoing: Bool = false) -> ArchiveItem {
        let record = HistoryRecord(
            kind: kind, sourceID: outgoing ? "outbound" : "inbound", conversationID: "chat-key",
            date: Date(timeIntervalSince1970: 1_704_067_200), outgoing: outgoing,
            correspondent: "Group 🎨" + String(repeating: "山", count: 16) + "\r\nBcc: fake@example.invalid",
            title: kind == .message ? "iMessage" : kind == .call ? "Missed call" : "Voicemail",
            body: "Text with 💬 Unicode\n\nFrom: fake@example.invalid\rLast line", incomplete: true
        )
        return ArchiveItem(accountID: "primary", record: record)
    }

    func testFractionalSecondsNeverMoveAnArchiveIntoTheNextYear() throws {
        let event = HistoryRecord(kind: .message, sourceID: "year-end", conversationID: "chat",
                                  date: Date(timeIntervalSince1970: 1_798_761_599.99999),
                                  outgoing: false, correspondent: "Group", title: "SMS", body: "Hello")
        let message = try XCTUnwrap(ArchiveMessage(ArchiveItem(accountID: "primary", record: event)))
        XCTAssertEqual(message.receivedAt, "2026-12-31T23:59:59Z")
        let text = String(decoding: message.bytes, as: UTF8.self)
        XCTAssertTrue(text.hasPrefix("Date: Thu, 31 Dec 2026 23:59:59 +0000\r\n"))
        let payload = try XCTUnwrap(text.components(separatedBy: "\r\n\r\n").last)
        let body = try XCTUnwrap(Data(base64Encoded: payload, options: .ignoreUnknownCharacters))
        XCTAssertTrue(String(decoding: body, as: UTF8.self).contains(" · 2026-12-31T23:59:59Z\r\n"))
    }

    func testMessageBytesAreStableAndPlainText() throws {
        let incoming = example()
        let outgoing = example(outgoing: true)
        let original = try XCTUnwrap(ArchiveMessage(incoming))
        XCTAssertEqual(original.bytes, ArchiveMessage(incoming)?.bytes)
        XCTAssertEqual(original.receivedAt, "2024-01-01T00:00:00Z")
        let text = String(decoding: original.bytes, as: UTF8.self)
        XCTAssertTrue(text.utf8.allSatisfy { $0 < 128 })
        let parts = text.components(separatedBy: "\r\n\r\n")
        XCTAssertEqual(parts.count, 2)
        let headers = parts[0]
        XCTAssertTrue(headers.contains("Date: Mon, 01 Jan 2024 00:00:00 +0000"))
        XCTAssertTrue(headers.contains("Message-ID: " + incoming.event.messageID))
        XCTAssertTrue(headers.contains("To: Me <me@inboxrelay.invalid>"))
        XCTAssertTrue(headers.contains("Content-Type: text/plain; charset=utf-8"))
        XCTAssertFalse(headers.contains("Bcc:"))
        XCTAssertFalse(headers.contains("fake@example.invalid"))
        XCTAssertFalse(headers.contains("chat-key"))
        XCTAssertFalse(headers.contains("inbound"))
        XCTAssertFalse(headers.contains("Text with"))
        XCTAssertTrue(text.components(separatedBy: "\r\n").allSatisfy { $0.utf8.count <= 78 })
        let body = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(parts.last), options: .ignoreUnknownCharacters))
        let decoded = String(decoding: body, as: UTF8.self)
        XCTAssertTrue(decoded.contains("Partial copy"))
        XCTAssertTrue(decoded.hasSuffix("Text with 💬 Unicode\r\n\r\nFrom: fake@example.invalid\r\nLast line"))
        let other = String(decoding: try XCTUnwrap(ArchiveMessage(outgoing)).bytes, as: UTF8.self)
        XCTAssertTrue(other.contains("From: Me <me@inboxrelay.invalid>"))
        XCTAssertFalse(other.contains(incoming.event.messageID))
        let parent = "<thread.\(incoming.threadID.uuidString.lowercased())@inboxrelay.invalid>"
        for copy in [text, other] {
            XCTAssertTrue(copy.contains("References: " + parent))
            XCTAssertTrue(copy.contains("In-Reply-To: " + parent))
        }
    }

    func testBothDirectionsImportDirectlyIntoArchiveAsRead() async throws {
        for kind in ArchiveKind.allCases {
            for outgoing in [true, false] {
                let item = example(kind, outgoing: outgoing)
                let service = Fixture(.normal, item)
                let archive = try await service.connect()
                XCTAssertEqual(archive.username, "owner@example.invalid")
                XCTAssertEqual(archive.accountID, "primary")
                let found = try await archive.contains(item.event)
                XCTAssertFalse(found)
                guard case .confirmed = await archive.store(item) else { return XCTFail("Expected an import") }
                let methods = await service.methods
                XCTAssertEqual(methods, ["Session", "Mailbox/get", "Email/query", "Upload", "Email/import"])
            }
        }
    }

    func testQueryRequiresExactHeaderAndValidAccount() async throws {
        let item = example()
        for mode in [Mode.match, .fuzzy] {
            let fixture = Fixture(mode, item)
            let archive = try await fixture.connect()
            let found = try await archive.contains(item.event)
            XCTAssertEqual(found, mode == .match)
            let methods = await fixture.methods
            XCTAssertEqual(methods.suffix(2), ["Email/query", "Email/get"])
        }
        for mode in [Mode.incompleteSearch, .wrongAccount] {
            let archive = try await Fixture(mode, item).connect()
            do {
                _ = try await archive.contains(item.event)
                XCTFail("Expected an unverified search to throw")
            } catch FastmailArchive.Failure.invalidReply {}
        }
    }

    func testUnverifiedMessageIDsStayQueuedUntilAnExactMatch() async throws {
        let item = example()
        let worker = ArchiveWorker { _, _, _, _, _ in
            HistoryPage(records: [item.record], next: nil, skipped: 0)
        }
        let plan = ArchivePlan(inputs: [.message: URL(fileURLWithPath: "/example/chat.db")], since: item.record.date)
        for mode in [Mode.omittedHeader, .nullHeader, .emptyHeader, .blankHeader, .wrappedHeader, .multipleHeaders, .conflictingResult] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let fixture = Fixture(mode, item)
            let archive = try await fixture.connect()
            let first = try await worker.run(plan, root: root, expectedAccount: "primary", destination: archive)
            XCTAssertTrue(first.destinationFailed, "\(mode)")
            XCTAssertEqual(first.totals?.queued, 1)
            let methods = await fixture.methods
            XCTAssertEqual(methods, ["Session", "Mailbox/get", "Email/query", "Email/get"])

            let verified = try await Fixture(.match, item).connect()
            let retry = try await worker.run(plan, root: root, expectedAccount: "primary", destination: verified)
            XCTAssertEqual(retry.matched, 1)
            XCTAssertEqual(retry.imported, 0)
            XCTAssertEqual(retry.totals?.archived, 1)
        }
    }

    func testUnusableArchiveNeverFallsBackToInboxOrSent() async throws {
        for mode in [Mode.noArchive, .twoArchives, .conflictingID, .invalidID, .noRead, .noAdd, .noSeen] {
            let fixture = Fixture(mode, example())
            do {
                _ = try await fixture.connect()
                XCTFail("Unexpected access for \(mode)")
            } catch FastmailArchive.Failure.mailboxes {}
            let methods = await fixture.methods
            XCTAssertEqual(methods, ["Session", "Mailbox/get"])
        }
    }

    func testDiscoveryAndPermissionFailuresPreventUploads() async throws {
        for mode in [Mode.unsafeUpload, .readOnly, .unauthorized] {
            let fixture = Fixture(mode, example())
            do {
                _ = try await fixture.connect()
                XCTFail("Unexpected access")
            } catch let error as FastmailArchive.Failure {
                XCTAssertFalse(error.localizedDescription.contains("private"))
            }
            let methods = await fixture.methods
            XCTAssertFalse(methods.contains("Upload"))
        }
    }

    func testWritesMustBeScopedAndUnambiguous() async throws {
        let item = example()
        let foreign = ArchiveItem(accountID: "elsewhere", record: item.record)
        let fixture = Fixture(.normal, item)
        let archive = try await fixture.connect()
        guard case .failedBeforeWrite = await archive.store(foreign) else { return XCTFail("Wrong account") }
        let methods = await fixture.methods
        XCTAssertFalse(methods.contains("Upload"))
        for mode in [Mode.uploadTimeout, .wrongBlob, .quota] {
            let service = Fixture(mode, item)
            let client = try await service.connect()
            guard case .failedBeforeWrite = await client.store(item) else { return XCTFail("Expected safe retry") }
            let steps = await service.methods
            XCTAssertEqual(steps.contains("Email/import"), mode == .quota)
        }
        for mode in [Mode.importTimeout, .wrongTag, .duplicateMismatch, .duplicateUnverified] {
            let client = try await Fixture(mode, item).connect()
            guard case .ambiguous = await client.store(item) else { return XCTFail("Expected reconciliation") }
        }
        let rejected = try await Fixture(.invalidEmail, item).connect()
        guard case .requiresReview = await rejected.store(item) else { return XCTFail("Expected a held item") }
        let duplicate = try await Fixture(.duplicate, item).connect()
        guard case .confirmed = await duplicate.store(item) else { return XCTFail("Missing duplicate") }
    }
}

private enum Mode {
    case normal, unsafeUpload, readOnly, unauthorized, match, fuzzy, incompleteSearch
    case noArchive, twoArchives, conflictingID, invalidID, noRead, noAdd, noSeen
    case wrongAccount, uploadTimeout, wrongBlob, quota, importTimeout, wrongTag, duplicate, duplicateMismatch
    case duplicateUnverified, invalidEmail
    case omittedHeader, nullHeader, emptyHeader, blankHeader, wrappedHeader, multipleHeaders, conflictingResult
}

/// Every HTTP request is intercepted in memory. No login, server or file credentials.
private actor Fixture {
    typealias Object = [String: Any]
    let mode: Mode
    let item: ArchiveItem
    var methods: [String] = []

    init(_ mode: Mode, _ item: ArchiveItem) {
        self.mode = mode
        self.item = item
    }

    func connect() async throws -> FastmailArchive {
        try await FastmailArchive.connect(token: "fixture") { request in try await self.respond(request) }
    }

    private func respond(_ request: URLRequest) throws -> (Data, URLResponse) {
        let url = try XCTUnwrap(request.url)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Cache-Control"), "no-store")
        func reply(_ object: Object, _ status: Int = 200) throws -> (Data, URLResponse) {
            let http = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil))
            return (try JSONSerialization.data(withJSONObject: object), http)
        }
        if request.httpMethod == "GET" {
            methods.append("Session")
            XCTAssertEqual(url.absoluteString, "https://api.fastmail.com/jmap/session")
            if mode == .unauthorized { return try reply(["error": "private server message"], 401) }
            let host = mode == .unsafeUpload ? "api.fastmail.com@untrusted.invalid" : "api.fastmail.com"
            return try reply([
                "apiUrl": "https://regional.api.fastmail.com/jmap/api/",
                "uploadUrl": "https://\(host)/jmap/upload/{accountId}/",
                "username": "owner@example.invalid",
                "primaryAccounts": ["urn:ietf:params:jmap:mail": "primary"],
                "accounts": ["primary": ["isPersonal": true, "isReadOnly": mode == .readOnly]]
            ])
        }
        let bytes = try XCTUnwrap(request.httpBody)
        if request.value(forHTTPHeaderField: "Content-Type") == "message/rfc822" {
            methods.append("Upload")
            XCTAssertEqual(url.absoluteString, "https://api.fastmail.com/jmap/upload/primary/")
            XCTAssertEqual(bytes, ArchiveMessage(item)?.bytes)
            if mode == .uploadTimeout { throw URLError(.timedOut) }
            return try reply(["accountId": mode == .wrongBlob ? "different" : "primary",
                              "blobId": "fixture_blob", "size": bytes.count], 201)
        }
        XCTAssertEqual(url.absoluteString, "https://regional.api.fastmail.com/jmap/api/")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        let requestJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? Object)
        XCTAssertEqual(requestJSON["using"] as? [String], ["urn:ietf:params:jmap:core", "urn:ietf:params:jmap:mail"])
        let calls = try XCTUnwrap(requestJSON["methodCalls"] as? [[Any]])
        XCTAssertEqual(calls.count, 1)
        let call = try XCTUnwrap(calls.first)
        let method = try XCTUnwrap(call[0] as? String)
        methods.append(method)
        let args = try XCTUnwrap(call[1] as? Object)
        XCTAssertEqual(args["accountId"] as? String, "primary")
        var payload: Object = ["accountId": "primary"]
        var tag = try XCTUnwrap(call[2] as? String)
        switch method {
        case "Mailbox/get":
            let rights = ["mayReadItems": true, "mayAddItems": true, "maySetSeen": true]
            var list: [Object] = [
                ["id": "inbox-id", "role": "inbox", "myRights": rights],
                ["id": "sent-id", "role": "sent", "myRights": rights]
            ]
            let archiveRights = ["mayReadItems": mode != .noRead, "mayAddItems": mode != .noAdd,
                                 "maySetSeen": mode != .noSeen]
            let id = mode == .conflictingID ? "inbox-id" : mode == .invalidID ? "" : "archive-id"
            if mode != .noArchive {
                list.append(["id": id, "role": "archive", "myRights": archiveRights])
            }
            if mode == .twoArchives {
                list.append(["id": "second-id", "role": "archive", "myRights": rights])
            }
            payload["list"] = list
        case "Email/query":
            let filter = try XCTUnwrap(args["filter"] as? Object)
            // Legacy copies can be in Inbox, Sent or a folder chosen by the user.
            XCTAssertEqual(filter.count, 1)
            XCTAssertEqual(filter["header"] as? [String], ["Message-ID", item.event.messageID])
            let ids = mode == .normal ? [] : ["one"]
            payload["ids"] = ids
            payload["total"] = mode == .incompleteSearch ? 2 : ids.count
        case "Email/get":
            XCTAssertEqual(args["properties"] as? [String], ["id", "messageId"])
            XCTAssertEqual(args["ids"] as? [String], ["one"])
            if mode == .wrongAccount { payload["accountId"] = "different" }
            if mode == .duplicateUnverified { return try reply([:], 429) }
            let raw = String(item.event.messageID.dropFirst().dropLast())
            let id = mode == .fuzzy || mode == .duplicateMismatch ? "prefix." + raw : raw
            var candidate: Object = ["id": "one"]
            switch mode {
            case .conflictingResult:
                candidate["messageId"] = [id]
                payload["notFound"] = ["one"]
            case .omittedHeader: break
            case .nullHeader: candidate["messageId"] = NSNull()
            case .emptyHeader: candidate["messageId"] = [String]()
            case .blankHeader: candidate["messageId"] = [" "]
            case .wrappedHeader: candidate["messageId"] = [item.event.messageID]
            case .multipleHeaders: candidate["messageId"] = [id, "other@example.invalid"]
            default: candidate["messageId"] = [id]
            }
            payload["list"] = [candidate]
        case "Email/import":
            let copies = try XCTUnwrap(args["emails"] as? [String: Object])
            XCTAssertEqual(copies.count, 1)
            let copy = try XCTUnwrap(copies["copy"])
            XCTAssertEqual(copy["mailboxIds"] as? [String: Bool], ["archive-id": true])
            XCTAssertEqual(copy["keywords"] as? [String: Bool], ["$seen": true])
            XCTAssertEqual(copy["receivedAt"] as? String, "2024-01-01T00:00:00Z")
            XCTAssertEqual(copy["blobId"] as? String, "fixture_blob")
            switch mode {
            case .importTimeout: throw URLError(.timedOut)
            case .wrongTag: tag = "unrelated"
            case .duplicate, .duplicateMismatch, .duplicateUnverified:
                payload["notCreated"] = ["copy": ["type": "alreadyExists", "existingId": "one"]]
            case .invalidEmail: payload["notCreated"] = ["copy": ["type": "invalidEmail"]]
            case .quota: payload["notCreated"] = ["copy": ["type": "overQuota"]]
            default: payload["created"] = ["copy": ["id": "new"]]
            }
        default: XCTFail("Unexpected method")
        }
        return try reply(["methodResponses": [[method, payload, tag]]])
    }
}
