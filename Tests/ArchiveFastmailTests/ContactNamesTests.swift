import XCTest
@testable import ArchiveFastmail

final class ContactNamesTests: XCTestCase {
    // All cases use synthetic candidates. No address book access is needed.
    private typealias Card = ContactNames.Candidate
    private let number = "+16175550142"

    func testPreservesNameJoinersWithoutAcceptingHiddenOrMultilineNames() throws {
        let key = try XCTUnwrap(ContactNames.normalized(number))
        for name in ["کوه\u{200C}نورد", "Taylor 👩🏽‍💻", "क्\u{200D}ष"] {
            let person = Card(phones: [number], name: name, company: "Office")
            XCTAssertEqual(ContactNames.uniqueName(for: key, among: [person]), name)
        }
        for name in ["\u{200D}", "\u{200C} \u{200D}", "A\u{200B}B", "A\u{202E}B",
                     "A\u{2028}B", "A\u{2029}B", "A\tB", "A\u{0000}B"] {
            let person = Card(phones: [number], name: name, company: "")
            XCTAssertNil(ContactNames.uniqueName(for: key, among: [person]))
        }
    }

    func testNormalizesUSAndInternationalPhoneNumbers() {
        for value in [number, "(617) 555-0142", "1.617.555.0142", "+1 (617) 555\u{2011}0142"] {
            XCTAssertEqual(ContactNames.normalized(value), "16175550142")
        }
        XCTAssertEqual(ContactNames.normalized("+44 20 7946 0123"), "442079460123")
        XCTAssertNotEqual(ContactNames.normalized("+44 1234 5678"), ContactNames.normalized("4412345678"))
    }

    func testRejectsNonPhoneAndAmbiguousInputs() {
        for value in ["", "12345", "0000000000", "+0001234567", "+1617555", "++16175550142",
                      "chat6175550142", "6175550142@example.org", "iMessage;-;+16175550142",
                      "6175550142,6175550143", "1234567890123456", "6175550142 x12",
                      "6175550142\n123", "617+5550142", "tel:+16175550142"] {
            XCTAssertNil(ContactNames.normalized(value), value)
        }
    }

    func testFullNumberMatchAndPersonOrCompanyFallback() throws {
        let key = try XCTUnwrap(ContactNames.normalized(number))
        let person = Card(phones: ["2125550101", "(617) 555-0142", number],
                          name: "  José García ", company: "Acme")
        let other = Card(phones: ["2125550142"], name: "Wrong area code", company: "")
        let office = Card(phones: [number], name: " ", company: "Acme")
        XCTAssertEqual(ContactNames.uniqueName(for: key, among: [person, other]), "José García")
        XCTAssertEqual(ContactNames.uniqueName(for: key, among: [office]), "Acme")
        XCTAssertNil(ContactNames.uniqueName(for: key, among: [other]))
        XCTAssertNil(ContactNames.uniqueName(for: key, among: []))
        XCTAssertNil(ContactNames.uniqueName(for: key, among: [person, office]))
    }

    func testDeclinesUnnamedSharedAndUnsafeContacts() throws {
        let key = try XCTUnwrap(ContactNames.normalized(number))
        let unnamed = Card(phones: [number], name: nil, company: "")
        let known = Card(phones: [number], name: "David", company: "")
        let unsafe = Card(phones: [number], name: "Other\r\nBcc: x", company: "")
        XCTAssertNil(ContactNames.uniqueName(for: key, among: [unnamed]))
        XCTAssertNil(ContactNames.uniqueName(for: key, among: [known, unnamed]))
        XCTAssertNil(ContactNames.uniqueName(for: key, among: [unsafe]))
    }
}
