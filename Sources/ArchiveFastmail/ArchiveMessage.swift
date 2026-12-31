import ArchiveEngine
import Foundation

/// A local copy of the original event. All address fields use reserved,
/// non-deliverable domains, including when the source itself is an email address.
struct ArchiveMessage {
    let bytes: Data
    let receivedAt: String

    init?(_ item: ArchiveItem, lookup: ((String) -> String?)? = nil) {
        let record = item.record
        guard record.kind.rawValue == item.event.source.rawValue,
              (0..<253_402_300_800).contains(record.date.timeIntervalSince1970)
        else { return nil }
        // Use the containing second for every copy. DateFormatter can round
        // a sub-millisecond remainder into the next day.
        let second = Date(timeIntervalSince1970: record.date.timeIntervalSince1970.rounded(.down))
        let instant = second.formatted(.iso8601)

        let title = Self.label(record.title, fallback: "Archive")
        let original = Self.label(record.correspondent, fallback: "Unknown")
        // Only resolve participants, never a group title or a number in the
        // message body. A group sender can change from one text to the next.
        var contact: String?
        let participant = record.isGroupMessage ? (record.outgoing ? nil : record.groupSender) : record.correspondent
        if record.kind == .message, let number = participant, let name = lookup?(number) {
            let display = Self.label(name, fallback: "")
            let handle = Self.label(number, fallback: "")
            if !display.isEmpty, !handle.isEmpty, display != handle {
                contact = "\(display) (\(handle))"
            }
        }
        let party = record.isGroupMessage ? original : (contact ?? original)
        // Keep a conversation's subject stable between incoming and outgoing
        // texts, edits and reactions. The source service appears in the body.
        let category = record.kind == .message ? "Messages" : title
        let thread = item.threadID.uuidString.lowercased()
        let parent = "<thread.\(thread)@inboxrelay.invalid>"
        let local = "Me <me@inboxrelay.invalid>"
        let other = Self.encoded(contact ?? original) + "\r\n <peer.\(thread)@inboxrelay.invalid>"
        let headers = [
            "Date: \(Self.headerDate.string(from: second))",
            "From: \(record.outgoing ? local : other)",
            "To: \(record.outgoing ? other : local)",
            "Message-ID: \(item.event.messageID)",
            "References: \(parent)",
            "In-Reply-To: \(parent)",
            "Subject: " + Self.encoded("\(category) · \(party)"),
            "Auto-Submitted: auto-generated",
            "MIME-Version: 1.0",
            "Content-Type: text/plain; charset=utf-8",
            "Content-Transfer-Encoding: base64"
        ]
        let direction = record.outgoing ? "To" : "From"
        let note = record.incomplete ? "\nPartial copy. Check the original on your device." : ""
        let body = "\(title) · \(direction) \(party) · \(instant)\(note)\n\n" + record.body
        let canonical = body.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\n", with: "\r\n")
        let payload = Data(canonical.utf8).base64EncodedString(options: [
            .lineLength76Characters, .endLineWithCarriageReturn, .endLineWithLineFeed
        ])
        bytes = Data((headers.joined(separator: "\r\n") + "\r\n\r\n" + payload + "\r\n").utf8)
        receivedAt = instant
    }

    private static let headerDate: DateFormatter = {
        let date = DateFormatter()
        date.locale = Locale(identifier: "en_US_POSIX")
        date.calendar = Calendar(identifier: .gregorian)
        date.timeZone = TimeZone(secondsFromGMT: 0)
        date.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
        return date
    }()

    private static func label(_ input: String, fallback: String) -> String {
        // Keep the existing scalar bound without cutting a visible character.
        let prefix = input.unicodeScalars.prefix(160)
        var clipped = String(prefix)
        if prefix.endIndex.samePosition(in: input) == nil {
            clipped.removeLast()
        }
        var result = ""
        for scalar in clipped.unicodeScalars {
            if ArchiveLabel.unsafe.contains(scalar) {
                result.append(" ")
            } else {
                result.unicodeScalars.append(scalar)
            }
        }
        let value = result.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            .trimmingCharacters(in: ArchiveLabel.padding)
        return value.isEmpty ? fallback : value
    }

    /// RFC 2047 encoded words. Fold only at UTF-8 scalar boundaries.
    private static func encoded(_ text: String) -> String {
        var chunks = [String]()
        var buffer = Data()
        for scalar in text.unicodeScalars {
            if buffer.count + scalar.utf8.count > 39 {
                chunks.append(buffer.base64EncodedString())
                buffer.removeAll(keepingCapacity: true)
            }
            buffer.append(contentsOf: scalar.utf8)
        }
        if !buffer.isEmpty { chunks.append(buffer.base64EncodedString()) }
        return chunks.map { "=?UTF-8?B?\($0)?=" }.joined(separator: "\r\n ")
    }
}
