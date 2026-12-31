import ArchiveEngine
import ArchiveProbe
import CSQLite
import Foundation

extension HistoryStore {
    func messages() throws -> HistoryQuery {
        let m = try columns("message", requiring: ["guid", "date", "is_from_me"])
        guard !m.isDisjoint(with: ["text", "attributedbody"]) else { throw ArchiveProbeError.unsupportedSchema }
        let chat = try columns("chat")
        let links = try columns("chat_message_join")
        let handles = try columns("handle")
        let media = try columns("message_attachment_join")

        // Obtain a single conversation per message. An inner join omits
        // orphaned rows, including many recently deleted messages.
        var joins = "", sender = "NULL"
        if !links.isEmpty || !chat.isEmpty {
            guard links.isSuperset(of: ["chat_id", "message_id"]), !chat.isEmpty else {
                throw ArchiveProbeError.unsupportedSchema
            }
            joins = """
                 JOIN main.chat AS c ON c._rowid_ = (SELECT MIN(j.chat_id)
                  FROM main.chat_message_join AS j WHERE j.message_id=m._rowid_)
                """
        }
        if handles.contains("id"), m.contains("handle_id") {
            joins += " LEFT JOIN main.handle AS h ON h._rowid_=m.handle_id"
            sender = "h.id"
        }
        let attachments = media.contains("message_id")
            ? "(SELECT count(*) FROM main.message_attachment_join AS a WHERE a.message_id=m._rowid_)" : "0"
        // Modern Messages timestamps are nanoseconds. Older stores used seconds.
        let time = "(CASE WHEN m.date > 100000000000 THEN m.date / 1.0e9 ELSE m.date END)"
        let fields = [
            "m._rowid_", "m.guid", time, "m.is_from_me", m.select("service"), m.select("text"),
            m.select("attributedBody"), m.select("subject"), m.select("date_edited"), m.select("date_retracted"),
            m.select("associated_message_type"), m.select("associated_message_emoji"),
            m.select("cache_has_attachments"), attachments, sender, chat.select("guid", in: "c"),
            chat.select("chat_identifier", in: "c"), chat.select("display_name", in: "c"),
            chat.select("style", in: "c"), m.select("is_system_message"), m.select("item_type")
        ]
        // Keep date comparisons indexable on large stores.
        var predicates = ["m._rowid_ > ?1", "(m.date >= MAX(100000000001, ?2 * 1.0e9) OR m.date BETWEEN ?2 AND 100000000000)"]
        for field in ["is_spam", "is_deleted", "is_corrupt", "error"] where m.contains(field) {
            predicates.append("COALESCE(m.\(field),0)=0")
        }
        if m.contains("is_sent") {
            predicates.append("(m.is_from_me=0 OR m.is_sent=1 OR \(m.select("is_delivered", fallback: "0"))=1)")
        }
        if chat.contains("is_blackholed") { predicates.append("COALESCE(c.is_blackholed,0)=0") }
        let sql = """
            SELECT \(fields.joined(separator: ", "))
            FROM main.message AS m \(joins)
            WHERE \(predicates.joined(separator: " AND "))
            """
        return HistoryQuery(sql: sql, decode: { $0.message() })
    }
}

private extension HistoryRow {
    enum Revision: Equatable {
        case original
        case changed(String)
    }

    // Accept REAL timestamps as well as INTEGER nanoseconds. Keep integer
    // IDs exact. Never turn an unreadable retraction into an ordinary message.
    func revision(_ column: Int32) -> Revision? {
        if sqlite3_column_type(stmt, column) == SQLITE_NULL { return .original }
        if let value = int(column) {
            guard value >= 0 else { return nil }
            return value == 0 ? .original : .changed(String(value))
        }
        guard let value = number(column), value >= 0 else { return nil }
        if value == 0 { return .original }
        return .changed(Int64(exactly: value).map(String.init) ?? String(value))
    }

    func message() -> HistoryRecord? {
        guard let guid = text(1), let date = date(2), let sent = bool(3) else { return nil }
        var id = guid
        var title = text(4) ?? "Message"
        let sender = text(14), chat = text(16), name = text(17)
        let group = int(18) == 43 || name != nil || chat?.hasPrefix("chat") == true
        let contact = name ?? chat ?? (group ? nil : sender)
        let conversation = text(15) ?? chat ?? (group ? nil : sender) ?? guid
        var incomplete = contact == nil || (group && !sent && sender == nil)
        var pieces: [String] = []
        if !sent && (group || sender != contact) {
            pieces.append("From \(sender ?? "unknown sender")")
        }
        guard let retraction = revision(9) else { return nil }
        if case .changed(let retracted) = retraction {
            // Never re-export text from a retracted row.
            id += "/retracted-\(retracted)"
            title += " · Unsent"
            pieces.append("[Message unsent in Messages.]")
        } else {
            guard let edit = revision(8) else { return nil }
            if case .changed(let edited) = edit {
                id += "/edit-\(edited)"
                title += " · Edited"
            }
            let association = int(10) ?? 0
            let reaction = (2000..<4000).contains(association)
            let system = bool(19) == true || (int(20) ?? 0) != 0
            if reaction { title += " · Reaction" }
            else if system { title += " · Conversation event" }

            if let subject = text(7) { pieces.append(subject) }
            var plain = text(5, max: 524_288)
            if plain == nil || plain == "\u{fffc}" || edit != .original {
                plain = blob(6).flatMap(MessageText.decode) ?? plain
            }
            let hasObject = plain?.contains("\u{fffc}") == true
            let content = plain?.replacingOccurrences(of: "\u{fffc}", with: "")
            if let content, !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                pieces.append(content)
            } else if reaction {
                let action = association >= 3000 ? "Removed reaction" : "Reacted"
                let names = ["Love", "Like", "Dislike", "Laugh", "Emphasis", "Question"]
                let index = Int(association % 1000)
                let symbol = text(11) ?? (names.indices.contains(index) ? names[index] : "unknown")
                pieces.append("[\(action) · \(symbol). Open Messages for context.]")
                incomplete = true
            } else if int(13) == 0 && bool(12) != true && !hasObject {
                pieces.append("[Message content unavailable. Open Messages to check this event.]")
                incomplete = true
                // A later sync can yield a decodable body under the same GUID.
                id += "/unavailable"
            }
            let count = int(13) ?? 0
            if count > 0 || bool(12) == true || hasObject {
                let label = count > 1 ? "\(count) attachments omitted" : "Attachment or rich content omitted"
                pieces.append("[\(label). Open Messages to view.]")
                incomplete = true
            }
        }
        return HistoryRecord(kind: .message, sourceID: id, conversationID: conversation, date: date,
                             outgoing: sent, correspondent: contact ?? "Unknown conversation", title: title,
                             body: pieces.joined(separator: "\n\n"), incomplete: incomplete,
                             isGroupMessage: group, groupSender: group && !sent ? sender : nil)
    }
}

/// Read only the initial NSString payload from an attributed string. Do not
/// instantiate archived objects or treat formatting metadata as text.
enum MessageText {
    static func decode(_ data: Data) -> String? {
        guard data.starts(with: [4, 11] + Array("streamtyped".utf8)),
              let type = data.prefix(512).range(of: Data("NSString".utf8)),
              let tag = data[type.upperBound...].prefix(48).range(of: Data([0x84, 0x01, 0x2b])),
              tag.upperBound < data.endIndex else { return nil }
        var start = tag.upperBound
        let marker = data[start]
        start += 1
        var size = Int(marker)
        if marker == 0x81 || marker == 0x82 {
            let width = marker == 0x81 ? 2 : 4
            guard start + width <= data.endIndex else { return nil }
            size = 0
            for i in 0..<width { size |= Int(data[start + i]) << (8 * i) }
            start += width
        } else if marker > 0x7f { return nil }
        guard size > 0, size <= 524_288, start + size < data.endIndex, data[start + size] == 0x86,
              let value = String(data: data[start..<(start + size)], encoding: .utf8), !value.contains("\0")
        else { return nil }
        return value
    }
}
