import Foundation

/// Widget links carry a fixed destination, never user input or a credential.
enum MailboxRoute: String, CaseIterable, Identifiable, Sendable {
    // The display-only Remind Me count intentionally has no URL or setup callback.
    case drafts, inbox, unread
    var id: Self { self }
    var title: String {
        switch self {
        case .inbox: return "Inbox"
        case .drafts: return "Drafts"
        case .unread: return "Unread"
        }
    }
    var widgetURL: URL { URL(string: "inboxrelay://" + rawValue.lowercased())! }

    init?(widgetURL url: URL) {
        let raw = url.absoluteString.lowercased()
        guard let route = Self.allCases.first(where: {
            raw == $0.widgetURL.absoluteString || raw == $0.widgetURL.absoluteString + "/"
        }) else { return nil }
        self = route
    }

    var failureURL: URL { URL(string: "inboxrelay://setup/" + rawValue)! }

    init?(failedShortcut url: URL) {
        // Shortcuts may append an error description. Do not display or execute it.
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        parts.query = nil
        guard let route = Self.allCases.first(where: { $0.failureURL == parts.url }) else { return nil }
        self = route
    }

    // Setup must display the exact name that Shortcuts will receive.
    func individualShortcutName(_ mode: MailboxMode) -> String? {
        switch mode {
        case .individual: return "InboxRelay " + title
        case .mobile: return "Mail" + title
        default: return nil
        }
    }

    func shortcut(_ mode: MailboxMode) -> URL? {
        var name: String
        var passTitle = false
        switch mode {
        case .appleMail: return nil
        case .bundled:
            name = MailboxMode.bundledName
            passTitle = true
        case .individual, .mobile:
            guard let individual = individualShortcutName(mode) else { return nil }
            name = individual
        case .counts:
            #if os(macOS)
            name = "Mail Counts Mac"
            #else
            name = "Mail Counts iPhone"
            #endif
            passTitle = true
        }
        var link = URLComponents()
        link.scheme = "shortcuts"
        link.host = "x-callback-url"
        link.path = "/run-shortcut"
        var items = [URLQueryItem(name: "name", value: name)]
        if passTitle {
            items.append(URLQueryItem(name: "input", value: "text"))
            items.append(URLQueryItem(name: "text", value: title))
        }
        items.append(URLQueryItem(name: "x-error", value: failureURL.absoluteString))
        link.queryItems = items
        return link.url
    }
}

enum MailboxMode: String, Sendable {
    case appleMail, bundled, individual, mobile, counts
    static let bundledName = "InboxRelay Mail"
}

/// Keep a tap received at launch until the scene is active. Consume it before
/// switching to Mail, so returning to the app cannot trigger another open.
struct MailboxQueue {
    private var pending: MailboxRoute?
    mutating func enqueue(_ route: MailboxRoute) { pending = route }
    mutating func take(active: Bool) -> MailboxRoute? {
        guard active else { return nil }
        defer { pending = nil }
        return pending
    }
}
