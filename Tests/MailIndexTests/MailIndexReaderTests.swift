import CSQLite
import Foundation
import MailIndex
import XCTest

final class MailIndexReaderTests: XCTestCase {
    private let reminderFile = "EMUbiquitouslyPersistedDictionary-com.apple.mail.remindMe.plist"
    private let schema = """
        CREATE TABLE messages (
            message_id INTEGER, global_message_id INTEGER, deleted INTEGER, flags INTEGER
        );
        CREATE TABLE message_global_data (read_later_date INTEGER);
        """

    private func directory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func createIndex(_ directory: URL, _ sql: String) throws {
        var db: OpaquePointer?
        let path = directory.appendingPathComponent("Envelope Index").path
        let open = sqlite3_open(path, &db)
        defer { sqlite3_close(db) }
        guard open == SQLITE_OK, sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    private func write(_ entries: [String: Any], at directory: URL, wrapped: Bool = true) throws {
        let plist: [String: Any] = wrapped ? ["data": entries] : entries
        let bytes = try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
        try bytes.write(to: directory.appendingPathComponent(reminderFile))
    }

    func testCombinesBothSourcesWithoutDoubleCountingOrWriting() throws {
        let dir = try directory()
        try createIndex(dir, schema + """
            INSERT INTO message_global_data VALUES (100), (0), (-50), (NULL);
            INSERT INTO messages VALUES (10,1,0,0), (10,1,0,1), (-9223372036854775808,2,0,0),
                (0,3,0,0), (0,3,0,0), (12,4,0,0), (13,1,1,0), (14,1,0,2), (15,4,0,0);
            """)
        try write([
            "10": ["value": ["date": 100]],
            String(Int64.min): ["date": 99],
            "12": ["deleted": true],
            "15": ["value": ["isDeleted": true]],
            "0": ["date": 20]
        ], at: dir)
        let index = dir.appendingPathComponent("Envelope Index")
        let plist = dir.appendingPathComponent(reminderFile)
        let before = try [index, plist].map { try Data(contentsOf: $0) }
        let result = try MailIndexReader.read(mailData: dir)
        XCTAssertEqual(result.count, 3)
        XCTAssertFalse(result.partial)
        XCTAssertEqual(before, try [index, plist].map { try Data(contentsOf: $0) })
    }

    func testOnlyPresentMetadataCanConfirmZero() throws {
        let dir = try directory()
        try createIndex(dir, schema)
        XCTAssertThrowsError(try MailIndexReader.read(mailData: dir)) {
            XCTAssertEqual($0 as? MailIndexError, .missingReminderMetadata)
        }
        try write([:], at: dir)
        let result = try MailIndexReader.read(mailData: dir)
        XCTAssertEqual(result.count, 0)
        XCTAssertFalse(result.partial)
    }

    func testMissingPlistWithIndexedDatesIsPartial() throws {
        let dir = try directory()
        try createIndex(dir, schema + """
            INSERT INTO message_global_data VALUES (100);
            INSERT INTO messages VALUES (1,1,0,0);
            """)
        let result = try MailIndexReader.read(mailData: dir)
        XCTAssertEqual(result.count, 1)
        XCTAssertTrue(result.partial)
        XCTAssertTrue(result.missingReminderFile)
    }

    func testLargeUnwrappedDictionaryAndOrphans() throws {
        let dir = try directory()
        try createIndex(dir, schema + """
            INSERT INTO messages VALUES (1,1,0,1), (401,2,0,0), (1001,3,0,0), (50,2,1,0), (51,4,0,2);
            """)
        let entries = Dictionary(uniqueKeysWithValues: (1...1001).map { (String($0), ["date": $0]) })
        try write(entries, at: dir, wrapped: false)
        let result = try MailIndexReader.read(mailData: dir)
        XCTAssertEqual(result.count, 3)
        XCTAssertEqual(result.unmatchedReminders, 998)
        XCTAssertTrue(result.partial)
    }

    func testUnrecognizedAndMalformedMetadataAreNotZero() throws {
        let dir = try directory()
        try createIndex(dir, schema)
        for input: [String: Any] in [["futureFormat": ["unexpected": 1]], ["1": "unknown"]] {
            try write(input, at: dir)
            XCTAssertThrowsError(try MailIndexReader.read(mailData: dir)) {
                XCTAssertEqual($0 as? MailIndexError, .invalidReminderFile)
            }
        }
        try Data([0, 1, 2]).write(to: dir.appendingPathComponent(reminderFile))
        XCTAssertThrowsError(try MailIndexReader.read(mailData: dir)) {
            XCTAssertEqual($0 as? MailIndexError, .invalidReminderFile)
        }
    }

    func testMissingIndexIsNeverCreatedAndUnsupportedSchemaFails() throws {
        let dir = try directory()
        try write([:], at: dir)
        XCTAssertThrowsError(try MailIndexReader.read(mailData: dir))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("Envelope Index").path))
        try createIndex(dir, "CREATE TABLE messages (message_id INTEGER)")
        XCTAssertThrowsError(try MailIndexReader.read(mailData: dir)) {
            XCTAssertEqual($0 as? MailIndexError, .unsupportedIndex)
        }
    }

    func testRejectsRemoteURL() {
        XCTAssertThrowsError(try MailIndexReader.read(mailData: URL(string: "https://example.invalid/MailData")!)) {
            XCTAssertEqual($0 as? MailIndexError, .unavailable)
        }
    }
}
