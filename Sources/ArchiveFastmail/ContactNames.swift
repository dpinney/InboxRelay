import Foundation
#if os(macOS)
import Contacts
#endif

/// Preserve joiners used by written languages and emoji without accepting
/// other formatting controls, multiline names or a label made only of joiners.
enum ArchiveLabel {
    private static let joiners = CharacterSet(charactersIn: "\u{200C}\u{200D}")
    static let padding = CharacterSet.whitespacesAndNewlines.union(joiners)
    static let unsafe = CharacterSet.controlCharacters.union(.newlines).subtracting(joiners)
}

/// Look up one participant only when the Mac archive has permission. The
/// caller owns the opt-in. Never prompt here or persist a contacts index.
public enum ContactNames {
    public static func name(for number: String) -> String? {
        #if os(macOS)
        guard let key = normalized(number),
              CNContactStore.authorizationStatus(for: .contacts) == .authorized else { return nil }
        let predicate = CNContact.predicateForContacts(matching: CNPhoneNumber(stringValue: number))
        let fields: [CNKeyDescriptor] = [
            CNContactPhoneNumbersKey as CNKeyDescriptor,
            CNContactOrganizationNameKey as CNKeyDescriptor,
            CNContactFormatter.descriptorForRequiredKeys(for: .fullName)
        ]
        guard let contacts = try? CNContactStore().unifiedContacts(matching: predicate, keysToFetch: fields)
        else { return nil }
        return uniqueName(for: key, among: contacts.map { contact in
            Candidate(phones: contact.phoneNumbers.map { $0.value.stringValue },
                      name: CNContactFormatter.string(from: contact, style: .fullName),
                      company: contact.organizationName)
        })
        #else
        return nil
        #endif
    }

    struct Candidate {
        let phones: [String]
        let name: String?
        let company: String
    }

    /// Contacts can return loose matches. Verify the entire number, and
    /// decline shared numbers even if only one matching card has a name.
    static func uniqueName(for key: String, among contacts: [Candidate]) -> String? {
        let matches = contacts.filter { card in
            card.phones.contains { normalized($0) == key }
        }
        guard matches.count == 1, let card = matches.first else { return nil }
        for field in [card.name ?? "", card.company] {
            let trimmed = field.trimmingCharacters(in: ArchiveLabel.padding)
            if !trimmed.isEmpty && trimmed.rangeOfCharacter(from: ArchiveLabel.unsafe) == nil {
                return trimmed
            }
        }
        return nil
    }

    /// Accept phone punctuation, never extract digits from an email address,
    /// a Messages group identifier, an extension or a list of participants.
    static func normalized(_ input: String) -> String? {
        guard input.utf8.count <= 64 else { return nil }
        let value = input.trimmingCharacters(in: .whitespaces)
        let international = value.hasPrefix("+")
        var digits = ""
        for c in value.dropFirst(international ? 1 : 0) {
            if c.isASCII && c.isNumber { digits.append(c) }
            else if !" ().-\u{00A0}\u{202F}\u{2011}".contains(c) { return nil }
        }
        guard (7...15).contains(digits.count), digits.contains(where: { $0 != "0" }) else { return nil }
        if international {
            guard !digits.hasPrefix("0"), !digits.hasPrefix("1") || digits.count == 11 else { return nil }
        } else if digits.count == 10 {
            // Do not apply this rule to a non-US international number
            // whose country code and subscriber number total ten digits.
            digits = "1" + digits
        }
        return digits
    }
}
