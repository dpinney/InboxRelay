import Foundation

/// The connection and a replacement under test have independent outcomes.
/// Never turn a Keychain failure into an invitation to overwrite a saved token.
struct MailSetup: Equatable, Sendable {
    enum Access: Equatable, Sendable {
        case absent, saved, unavailable(Issue)
    }

    enum Issue: String, Equatable, Sendable {
        case credentials = "Check the JMAP token and its Email access in Fastmail settings."
        case offline = "Reconnect to the internet, then check again."
        case timeout = "Fastmail took too long to respond. Check again in a moment."
        case rateLimit = "Fastmail is limiting requests. Wait a few minutes before checking again."
        case unlock = "Unlock this device and check again to access Keychain."
        case storage = "Couldn’t access saved settings. Reopen InboxRelay and check again."
        case unreadable = "The saved connection is unreadable. Check again or remove it before reconnecting."
        case mailboxes = "Check that your primary Fastmail account has Inbox and Drafts folders."
        case changed = "The counts changed during the check. Try again shortly."
        case network = "Couldn’t reach Fastmail. Check your network and try again."
        case service = "Couldn’t verify the counts. Try again later."

        // Only classify the local errors from the mail client and vault.
        // Never display raw transport errors, URLs, tokens or server text.
        init(_ error: Error, fallback: Issue = .service) {
            guard let failure = error as? MailFailure else { self = fallback; return }
            switch failure.message {
            case "Check JMAP token", "Check mail access": self = .credentials
            case "Check mailboxes": self = .mailboxes
            case "Counts changed": self = .changed
            case "Fastmail rate limit": self = .rateLimit
            case "Offline": self = .offline
            case "Unlock the device to access Keychain.": self = .unlock
            case "Unable to read the saved Keychain item.": self = .unreadable
            case let text where text.hasSuffix(" timeout"): self = .timeout
            case let text where [" DNS", " TLS", " network", " blocked"].contains(where: text.hasSuffix):
                self = .network
            case let text where text.contains("Keychain"): self = .storage
            default: self = fallback
            }
        }
    }

    private(set) var access: Access = .absent
    private(set) var connectionIssue: Issue?
    private(set) var tokenIssue: Issue?
    private var lastReading: Date?

    var connected: Bool { access == .saved }
    var canEnterToken: Bool {
        if case .unavailable = access { return false }
        return true
    }

    mutating func inspect(mailDate: Date?, saved: () throws -> Bool) {
        do {
            guard try saved() else {
                access = .absent
                connectionIssue = nil
                lastReading = nil
                return
            }
            access = .saved
            // A widget may have recovered while the host was inactive.
            if let mailDate, lastReading.map({ mailDate > $0 }) ?? true {
                lastReading = mailDate
                connectionIssue = nil
            }
        } catch {
            access = .unavailable(Issue(error, fallback: .storage))
        }
    }

    mutating func failed(_ error: Error, testingToken: Bool) {
        if testingToken { tokenIssue = Issue(error) }
        else { connectionIssue = Issue(error) }
    }

    mutating func succeeded(connectedNewToken: Bool) {
        if connectedNewToken {
            tokenIssue = nil
            lastReading = nil
        }
        connectionIssue = nil
    }

    mutating func clearTokenIssue() { tokenIssue = nil }
}

extension MailboxMode {
    // A setting copied from another platform must not leave the picker with
    // no selection. Keep existing shortcuts that work on both devices.
    static func resolve(_ saved: String, forMac: Bool) -> Self {
        switch Self(rawValue: saved) {
        case .counts: return .counts
        case .individual: return .individual
        case .mobile where !forMac: return .mobile
        default: return forMac ? .appleMail : .bundled
        }
    }
}
