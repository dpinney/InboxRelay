import ArchiveProbe
import CSQLite
import Foundation
import XCTest

final class ArchiveProbeTests: XCTestCase {
    private func location() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder.appendingPathComponent("synthetic.sqlite")
    }

    private func fixture(_ sql: String, keepOpen: Bool = false) throws -> URL {
        let file = try location()
        var handle: OpaquePointer?
        guard sqlite3_open(file.path, &handle) == SQLITE_OK, let db = handle else {
            sqlite3_close(handle)
            throw ArchiveProbeError.unavailable
        }
        let result = sqlite3_exec(db, sql, nil, nil, nil)
        if keepOpen { addTeardownBlock { sqlite3_close(db) } }
        else { sqlite3_close(db) }
        XCTAssertEqual(result, SQLITE_OK)
        return file
    }

    func testDirectionsIncludeUncheckpointedRowsAndReturnOnlyCounts() throws {
        let file = try fixture("""
            PRAGMA journal_mode=WAL;
            PRAGMA wal_autocheckpoint=0;
            CREATE TABLE message (guid TEXT, date INTEGER, is_from_me INTEGER);
            INSERT INTO message VALUES ('a',1,0),('b',2,1),('c',3,0);
            """, keepOpen: true)
        let result = try ArchiveProbe.messages(database: file)
        let data = try JSONEncoder().encode(result)
        XCTAssertEqual(try JSONDecoder().decode([String:Int].self, from: data),
                       ["incomingRows": 2, "outgoingRows": 1])
    }

    func testCallsAreRowsEvenWithDuplicateIDs() throws {
        let file = try fixture("""
            CREATE TABLE ZCALLRECORD (Z_PK INTEGER PRIMARY KEY, ZUNIQUE_ID TEXT,
              ZDATE REAL, ZDURATION REAL, ZORIGINATED INTEGER, ZANSWERED INTEGER);
            INSERT INTO ZCALLRECORD VALUES (1,'same',1,0,0,0),(2,'same',1,0,0,0);
            """)
        let original = try Data(contentsOf: file)
        XCTAssertEqual(try ArchiveProbe.calls(database: file).callRows, 2)
        XCTAssertEqual(try Data(contentsOf: file), original)
        XCTAssertThrowsError(try ArchiveProbe.messages(database: file))
    }

    func testVoicemailStoreTypesAndEmptyMessages() throws {
        let file = try fixture("""
            CREATE TABLE ZSTOREDMESSAGE (Z_PK INTEGER, ZRECORDUUID TEXT, ZDATECREATED REAL, ZMESSAGETYPE INTEGER);
            INSERT INTO ZSTOREDMESSAGE VALUES (1,'one',1,0),(2,'two',2,7);
            CREATE TABLE message (guid TEXT, date INTEGER, is_from_me INTEGER);
            """)
        let result = try ArchiveProbe.voicemails(database: file)
        XCTAssertEqual(result.storedMessageRows, 2)
        XCTAssertEqual(result.typeZeroRows, 1)
        XCTAssertEqual(try ArchiveProbe.messages(database: file).incomingRows, 0)
    }

    func testUnexpectedDirectionOrSchemaFailsClosed() throws {
        for sql in [
            "CREATE TABLE message (guid TEXT,date INTEGER,is_from_me INTEGER); INSERT INTO message VALUES ('x',1,2);",
            "CREATE TABLE message (is_from_me INTEGER);",
            "CREATE TABLE message (guid TEXT, date INTEGER, is_from_me INTEGER AS (0));",
            "CREATE VIEW message AS SELECT 'id' AS guid, 1 AS date, 0 AS is_from_me;"
        ] {
            let file = try fixture(sql)
            XCTAssertThrowsError(try ArchiveProbe.messages(database: file)) {
                XCTAssertEqual($0 as? ArchiveProbeError, .unsupportedSchema)
            }
        }
    }

    func testMissingFilesSymlinksAndCorruptFilesAreUnavailable() throws {
        let missing = try location()
        XCTAssertThrowsError(try ArchiveProbe.calls(database: missing))
        XCTAssertFalse(FileManager.default.fileExists(atPath: missing.path))
        let file = try fixture("CREATE TABLE message (guid TEXT, date INTEGER, is_from_me INTEGER);")
        try FileManager.default.createSymbolicLink(at: missing, withDestinationURL: file)
        XCTAssertThrowsError(try ArchiveProbe.messages(database: missing))
        let invalid = try location()
        try Data("unrecognized".utf8).write(to: invalid)
        XCTAssertThrowsError(try ArchiveProbe.calls(database: invalid))
        XCTAssertThrowsError(try ArchiveProbe.calls(database: XCTUnwrap(URL(string: "https://example.invalid/"))))
    }
}
