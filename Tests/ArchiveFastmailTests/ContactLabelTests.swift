import ArchiveEngine
import ArchiveLedger
import Foundation
import XCTest
@testable import ArchiveFastmail

final class ContactLabelTests: XCTestCase {
    private let number = "+16175550123"

    private func item(_ kind: ArchiveKind = .message, outgoing: Bool = false,
                      group: String? = nil, sender: String? = nil) -> ArchiveItem {
        let record = HistoryRecord(kind: kind, sourceID: outgoing ? "sent" : "received",
                                   conversationID: group ?? number,
                                   date: Date(timeIntervalSince1970: 1_704_067_200),
                                   outgoing: outgoing, correspondent: group ?? number,
                                   title: "SMS", body: "Test text",
                                   isGroupMessage: group != nil, groupSender: sender)
        return ArchiveItem(accountID: "test", record: record)
    }

    // Decode the app's folded RFC 2047 words independently of the encoder.
    private func displayName(_ field: String, in message: ArchiveMessage) throws -> String {
        let lines = String(decoding: message.bytes, as: UTF8.self)
            .replacingOccurrences(of: "\r\n ", with: " ").components(separatedBy: "\r\n")
        let prefix = field + ": "
        let header = try XCTUnwrap(lines.first { $0.hasPrefix(prefix) })
        var result = ""
        for word in header.dropFirst(prefix.count).split(separator: " ") {
            if word.hasPrefix("<") { break }
            let start = "=?UTF-8?B?"
            XCTAssertTrue(word.hasPrefix(start) && word.hasSuffix("?="))
            let data = try XCTUnwrap(Data(base64Encoded: String(word.dropFirst(start.count).dropLast(2))))
            result += try XCTUnwrap(String(data: data, encoding: .utf8))
        }
        return result
    }

    func testJoinedNamesAndGroupTitlesSurviveFoldingAndSanitizing() throws {
        let group = "Café 👨‍👩‍👦"
        let name = "کوه\u{200C}نورد 👩🏽‍💻"
        let incoming = item(group: group, sender: number)
        let message = try XCTUnwrap(ArchiveMessage(incoming, lookup: { _ in name }))
        XCTAssertEqual(try displayName("From", in: message), "\(name) (\(number))")
        XCTAssertEqual(try displayName("Subject", in: message), "Messages · " + group)
        let unsafe = try XCTUnwrap(ArchiveMessage(item(group: "Foo\r\n\u{202E}Bar")))
        XCTAssertEqual(try displayName("Subject", in: unsafe), "Messages · Foo Bar")
        let empty = try XCTUnwrap(ArchiveMessage(item(group: "\u{200C} \u{200D}")))
        XCTAssertEqual(try displayName("Subject", in: empty), "Messages · Unknown")
    }

    func testLabelScalarLimitNeverSplitsACharacter() throws {
        for suffix in ["a\u{0301}", "👩🏽‍💻", "🇦🇺"] {
            let full = String(repeating: "x", count: 160 - suffix.unicodeScalars.count) + suffix
            let fits = try XCTUnwrap(ArchiveMessage(item(group: full + "Z")))
            XCTAssertEqual(try displayName("Subject", in: fits), "Messages · " + full)
            let prefix = String(repeating: "x", count: 159)
            let clipped = try XCTUnwrap(ArchiveMessage(item(group: prefix + suffix)))
            XCTAssertEqual(try displayName("Subject", in: clipped), "Messages · " + prefix)
        }
    }

    func testDirectTextsShowNameAndNumberWithoutChangingPeerOrThreadIDs() throws {
        for outgoing in [false, true] {
            let text = item(outgoing: outgoing)
            let message = try XCTUnwrap(ArchiveMessage(text, lookup: { phone in
                XCTAssertEqual(phone, self.number)
                return "Alex Rivera"
            }))
            let party = "Alex Rivera (+16175550123)"
            let field = outgoing ? "To" : "From"
            XCTAssertEqual(try displayName("Subject", in: message), "Messages · " + party)
            XCTAssertEqual(try displayName(field, in: message), party)
            let parts = String(decoding: message.bytes, as: UTF8.self).components(separatedBy: "\r\n\r\n")
            XCTAssertEqual(parts.count, 2)
            let headers = try XCTUnwrap(parts.first)
            let thread = text.threadID.uuidString.lowercased()
            XCTAssertTrue(headers.contains("<peer.\(thread)@inboxrelay.invalid>"))
            XCTAssertTrue(headers.contains("Message-ID: " + text.event.messageID))
            XCTAssertTrue(headers.contains("References: <thread.\(thread)@inboxrelay.invalid>"))
            XCTAssertTrue(headers.contains((outgoing ? "From" : "To") + ": Me <me@inboxrelay.invalid>"))
            let body = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(parts.last), options: .ignoreUnknownCharacters))
            XCTAssertTrue(String(decoding: body, as: UTF8.self).hasPrefix("SMS · \(field) \(party) · "))
        }
    }

    func testLongUnicodeContactSurvivesHeaderFolding() throws {
        let name = "María " + String(repeating: "山", count: 19)
        let message = try XCTUnwrap(ArchiveMessage(item(), lookup: { _ in name }))
        XCTAssertEqual(try displayName("Subject", in: message), "Messages · \(name) (\(number))")
        XCTAssertEqual(try displayName("From", in: message), "\(name) (\(number))")
    }

    func testGroupUsesSenderNumberOnlyAndKeepsTheGroupSubject() throws {
        let group = "Weekend plans"
        let incoming = item(group: group, sender: number)
        let message = try XCTUnwrap(ArchiveMessage(incoming, lookup: { phone in
            XCTAssertEqual(phone, self.number)
            return "Alex Rivera"
        }))
        XCTAssertEqual(try displayName("Subject", in: message), "Messages · " + group)
        XCTAssertEqual(try displayName("From", in: message), "Alex Rivera (+16175550123)")
        for other in [item(group: group), item(outgoing: true, group: group)] {
            let copy = try XCTUnwrap(ArchiveMessage(other, lookup: { _ in
                XCTFail("The group itself must never be looked up")
                return nil
            }))
            XCTAssertEqual(try displayName("Subject", in: copy), "Messages · " + group)
        }
    }

    func testNoMatchOrNonTextLeavesTheOriginalCopyIntact() throws {
        for text in [item(), item(outgoing: true), item(group: "Team", sender: number)] {
            let original = try XCTUnwrap(ArchiveMessage(text))
            XCTAssertEqual(ArchiveMessage(text, lookup: { _ in nil })?.bytes, original.bytes)
        }
        for record in [item(.call), item(.voicemail)] {
            let original = try XCTUnwrap(ArchiveMessage(record))
            let copy = try XCTUnwrap(ArchiveMessage(record, lookup: { _ in
                XCTFail("Only text threads use the Contacts lookup")
                return nil
            }))
            XCTAssertEqual(copy.bytes, original.bytes)
        }
    }
}
