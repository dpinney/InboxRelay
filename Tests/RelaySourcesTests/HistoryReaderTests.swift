import ArchiveEngine
import ArchiveProbe
import CSQLite
import Foundation
@testable import RelaySources
import XCTest

final class HistoryReaderTests: XCTestCase {
    private let since = Date(timeIntervalSinceReferenceDate: 800_000_000)
    private func store(_ sql: String, wal: Bool = false) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("history.sqlite")
        var pointer: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &pointer), SQLITE_OK)
        let db = try XCTUnwrap(pointer)
        if wal {
            addTeardownBlock { sqlite3_close(db) }
            XCTAssertEqual(sqlite3_exec(db, "PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0;", nil, nil, nil),
                           SQLITE_OK)
        }
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK, String(cString: sqlite3_errmsg(db)))
        if !wal { sqlite3_close(db) }
        return url
    }

    private func scan(_ kind: ArchiveKind, _ file: URL, after: Int64 = 0, limit: Int = 16) throws -> HistoryPage {
        try HistoryReader.scan(kind: kind, database: file, since: since, after: after, limit: limit)
    }

    private func hex(_ data: Data) -> String {
        "x'" + data.map { String(format: "%02x", $0) }.joined() + "'"
    }

    private func attributed(_ message: String) -> Data {
        var data = Data([4, 11]) + Data("streamtyped".utf8) + Data([0x81, 0xe8, 3])
        data += Data("NSMutableAttributedString".utf8) + Data([0x84, 8]) + Data("NSString".utf8)
        data += Data([1, 0x85, 0x84, 1, 0x2b])
        let n = message.utf8.count
        if n < 128 { data.append(UInt8(n)) }
        else {
            let width = n < 32768 ? 2 : 4
            data.append(width == 2 ? 0x81 : 0x82)
            for i in 0..<width { data.append(UInt8(truncatingIfNeeded: n >> (8 * i))) }
        }
        return data + Data(message.utf8) + Data([0x86, 0x84]) + Data("metadata".utf8)
    }

    func testTypedTextLengthsAndMalformedPayloads() {
        for n in [1, 128, 1024, 32768] {
            let content = String(repeating: "📨", count: n)
            let data = attributed(content)
            XCTAssertEqual(MessageText.decode(data), content)
            XCTAssertNil(MessageText.decode(data.dropLast(11)))
        }
        XCTAssertNil(MessageText.decode(Data("unrelated NSString text".utf8)))
        XCTAssertNil(MessageText.decode(attributed("a\0b")))
    }

    func testSyncedMessagesAndGroupMetadata() throws {
        let long = String(repeating: "🐈", count: 120)
        let file = try store("""
            CREATE TABLE message (ROWID INTEGER PRIMARY KEY, guid, date, is_from_me, service, handle_id,
                text, attributedBody, associated_message_type, date_edited, date_retracted);
            CREATE TABLE handle (id);
            INSERT INTO handle VALUES ('guest@example.invalid');
            CREATE TABLE chat (guid, chat_identifier, display_name, style);
            INSERT INTO chat VALUES ('group-id','chat123','Art Class',43), ('one-id','guest@example.invalid',NULL,45);
            CREATE TABLE chat_message_join (chat_id, message_id, PRIMARY KEY (chat_id,message_id)) WITHOUT ROWID;
            INSERT INTO chat_message_join VALUES (1,1),(1,2),(1,3),(2,3),(2,4),(2,5);
            CREATE TABLE message_attachment_join (message_id, attachment_id);
            INSERT INTO message_attachment_join VALUES (2,1),(2,2);
            INSERT INTO message VALUES
               (1,'abc',800000000000000000,0,'iMessage',1,NULL,\(hex(attributed(long))),0,7,0),
               (2,'def',800000001000000000,1,'iMessage',0,'Caption',NULL,0,0,0),
               (3,'ghi',800000002000000000,0,'iMessage',1,NULL,NULL,2000,0,0),
               (4,'xyz',800000003000000000,1,'SMS',0,'Outgoing',NULL,0,0,0),
               (5,'jkl',800000004000000000,0,'iMessage',1,'Private text',NULL,0,0,25),
               (6,'deleted',800000005000000000,0,'iMessage',1,'Orphaned row',NULL,0,0,0);
            """, wal: true)
        let items = try scan(.message, file).records
        XCTAssertEqual(items.map(\.sourceID), ["abc/edit-7","def","ghi","xyz","jkl/retracted-25"])
        let first = try XCTUnwrap(items.first)
        XCTAssertEqual(first.correspondent, "Art Class")
        XCTAssertTrue(first.isGroupMessage)
        XCTAssertEqual(first.groupSender, "guest@example.invalid")
        XCTAssertNil(items[1].groupSender)
        XCTAssertFalse(items[3].isGroupMessage)
        XCTAssertEqual(first.body, "From guest@example.invalid\n\n" + long)
        XCTAssertFalse(first.incomplete)
        XCTAssertEqual(first.date, since)
        XCTAssertEqual(items.prefix(3).map(\.conversationID), ["group-id", "group-id", "group-id"])
        let attachment = try XCTUnwrap(items.first(where: { $0.sourceID == "def" }))
        XCTAssertTrue(attachment.outgoing && attachment.incomplete && attachment.body.contains("2 attachments omitted"))
        XCTAssertTrue(items.contains { $0.title.contains("Reaction") && $0.body.contains("Love") })
        XCTAssertTrue(items.contains { $0.title == "SMS" && $0.outgoing && $0.correspondent == "guest@example.invalid" })
        XCTAssertFalse(items.contains { $0.body.contains("Private text") })
    }

    func testMessageVersionsAcceptNumericStorageAndSkipUnreadableFlags() throws {
        let file = try store("""
            CREATE TABLE message (guid, date, is_from_me, text, attributedBody, subject, date_edited, date_retracted);
            INSERT INTO message VALUES
                ('sent',800000000,1,'Normal',NULL,NULL,NULL,NULL),
                ('gone',800000001,0,'Old',\(hex(attributed("Old"))),'Private subject',0,25.0),
                ('fractional',800000002,1,'Old',NULL,NULL,0,25.5),
                ('edit',800000003,0,'Old',\(hex(attributed("Current"))),NULL,7.5,0.0),
                ('precise',800000004,1,'Old',NULL,NULL,0,800000004000000001),
                ('bad',800000005,1,'Old',NULL,NULL,0,'unreadable'),
                ('invalid',800000006,0,'Old',NULL,NULL,-1,0),
                ('last',800000007,1,'Last',NULL,NULL,0.0,0.0);
            """)
        let page = try scan(.message, file)
        XCTAssertEqual(page.skipped, 2)
        XCTAssertEqual(page.records.map(\.sourceID), [
            "sent", "gone/retracted-25", "fractional/retracted-25.5",
            "edit/edit-7.5", "precise/retracted-800000004000000001", "last"
        ])
        XCTAssertFalse(page.records.contains { $0.body.contains("Old") || $0.body.contains("Private subject") })
        XCTAssertTrue(page.records.contains { $0.sourceID == "edit/edit-7.5" && $0.body.contains("Current") })
    }

    func testPageCursorAdvancesOverSkippedRowsAndHonorsCutoff() throws {
        let file = try store("""
            CREATE TABLE message (guid, date, is_from_me, text, is_sent, is_spam);
            INSERT INTO message VALUES ('old',799999999,0,'old',0,0),
                ('a',800000001,1,'first',1,0), ('b',800000002,2,'malformed',1,0),
                (NULL,800000003,0,'no guid',0,0), ('unsent',800000004,1,'excluded',0,0),
                ('c',800000005,0,NULL,0,0), ('spam',800000006,0,'skip',1,1);
            """)
        let first = try scan(.message, file, limit: 2)
        XCTAssertEqual(first.records.map(\.sourceID), ["a"])
        XCTAssertEqual(first.skipped, 1)
        XCTAssertEqual(first.next, 3)
        let skipped = try scan(.message, file, after: XCTUnwrap(first.next), limit: 1)
        XCTAssertTrue(skipped.records.isEmpty)
        XCTAssertEqual(skipped.skipped, 1)
        let last = try scan(.message, file, after: XCTUnwrap(skipped.next))
        XCTAssertEqual(last.records.map(\.sourceID), ["c/unavailable"])
        XCTAssertTrue(try XCTUnwrap(last.records.first).incomplete)
        XCTAssertNil(last.next)
    }

    func testCallMetadataAndReadOnlyAccess() throws {
        let file = try store("""
            CREATE TABLE ZCALLRECORD (Z_PK INTEGER PRIMARY KEY, ZUNIQUE_ID, ZDATE, ZDURATION, ZORIGINATED, ZANSWERED, ZADDRESS);
            CREATE TABLE ZHANDLE (Z_PK INTEGER PRIMARY KEY, ZVALUE);
            CREATE TABLE Z_2REMOTEPARTICIPANTHANDLES (Z_2REMOTEPARTICIPANTCALLS,Z_4REMOTEPARTICIPANTHANDLES);
            INSERT INTO ZHANDLE VALUES (1,'b@example.invalid'),(2,'a@example.invalid');
            INSERT INTO Z_2REMOTEPARTICIPANTHANDLES VALUES (3,1),(3,2);
            INSERT INTO ZCALLRECORD VALUES (1,'one',800000000.25,0,0,0,NULL),(2,'two',800000000.5,125,0,1,'caller'),
              (3,'three',800000000.75,1762.5,1,1,NULL),(4,'bad',800000001,0,2,0,'bad');
            """)
        let before = try Data(contentsOf: file)
        let page = try scan(.call, file)
        XCTAssertTrue(try XCTUnwrap(page.records.first).incomplete)
        XCTAssertEqual(page.records.map(\.title), ["Missed call", "Answered call", "Outgoing call"])
        XCTAssertEqual(page.records.map(\.outgoing), [false, false, true])
        XCTAssertEqual(page.skipped, 1)
        XCTAssertTrue(page.records.contains { $0.body.contains("0:02:05") })
        XCTAssertEqual(page.records.last?.correspondent, "a@example.invalid, b@example.invalid")
        XCTAssertEqual(try Data(contentsOf: file), before)
    }

    func testCaptionReferencesStayWithinOneVoicemailAndPreserveOrder() throws {
        func captions(_ words: [String]) throws -> Data {
            let segments = words.enumerated().map { ["text": $0.element, "time": String($0.offset)] }
            return try NSKeyedArchiver.archivedData(withRootObject: ["segments": segments],
                                                    requiringSecureCoding: true)
        }
        let first = (0..<96).map { $0 % 3 == 0 ? "Hello" : "word\($0)" }
        let second = ["東京", "again", "東京", "🌙"]
        let long = try captions(first)
        let short = try captions(second)
        XCTAssertEqual(VoicemailText.decode(long), first.joined(separator: " "))
        XCTAssertEqual(VoicemailText.decode(short), second.joined(separator: " "))
        XCTAssertEqual(VoicemailText.decode(long), first.joined(separator: " "))

        let incomplete = try NSKeyedArchiver.archivedData(
            withRootObject: [["text": "Hello"], ["text": "Hello"], ["other": "missing text"]],
            requiringSecureCoding: true)
        XCTAssertNil(VoicemailText.decode(incomplete))
    }

    func testVoicemailUUIDTranscriptAndExclusions() throws {
        let flat = try NSKeyedArchiver.archivedData(withRootObject: ["transcriptionString": "Sample voice mail"],
                                                   requiringSecureCoding: true)
        let parts = try NSKeyedArchiver.archivedData(withRootObject: [["text": "Test"], ["text": "captions"]],
                                                    requiringSecureCoding: true)
        XCTAssertEqual(VoicemailText.decode(parts), "Test captions")
        XCTAssertNil(VoicemailText.decode(parts.dropLast(10)))
        let file = try store("""
            CREATE TABLE ZSTOREDMESSAGE (Z_PK INTEGER PRIMARY KEY, ZRECORDUUID, ZDATECREATED, ZMESSAGETYPE,
                                          ZFROM, ZDURATION, ZISSENSITIVE, ZDATEDELETED, ZMAILBOXTYPE, ZTRANSCRIPT);
            INSERT INTO ZSTOREDMESSAGE VALUES
              (1,x'00112233445566778899AABBCCDDEEFF',800000000,0,'guest',15,0,NULL,0,\(hex(flat))),
              (2,'sensitive',800000001,0,'guest',30,1,NULL,0,\(hex(flat))),
              (3,'deleted',800000002,0,'guest',10,0,800000005,0,\(hex(flat))),
              (4,'other',800000003,2,'guest',34,0,NULL,0,NULL),
              (5,'filtered',800000004,0,'guest',20,0,NULL,1,NULL),
              (6,x'00',800000005,0,'guest',31,0,NULL,0,NULL);
            """)
        let page = try scan(.voicemail, file)
        XCTAssertEqual(page.records.map(\.sourceID), ["00112233-4455-6677-8899-AABBCCDDEEFF", "sensitive/metadata"])
        let first = try XCTUnwrap(page.records.first)
        XCTAssertFalse(first.incomplete)
        XCTAssertTrue(first.body.contains("Sample voice mail"))
        let hidden = try XCTUnwrap(page.records.last)
        XCTAssertFalse(hidden.body.contains("Sample voice mail"))
        XCTAssertTrue(hidden.incomplete)
        XCTAssertEqual(page.skipped, 1)
    }

    func testRejectsUnexpectedDatabasesAndSymlinks() throws {
        let file = try store("CREATE VIEW message AS SELECT 'a' AS guid, 800000000 AS date, 1 AS is_from_me, 'text' AS text;")
        XCTAssertThrowsError(try scan(.message, file))
        XCTAssertThrowsError(try scan(.call, file))
        let link = file.deletingLastPathComponent().appendingPathComponent("linked")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        XCTAssertThrowsError(try scan(.message, link)) { XCTAssertEqual($0 as? ArchiveProbeError, .unavailable) }
    }
}
