import ArchiveEngine
import ArchiveProbe
import Foundation

extension HistoryStore {
    func calls() throws -> HistoryQuery {
        let c = try columns("ZCALLRECORD", requiring: ["z_pk", "zunique_id", "zdate", "zduration",
                                                      "zoriginated", "zanswered"])
        var participants = "NULL"
        let handles = try columns("ZHANDLE")
        let links = try columns("Z_2REMOTEPARTICIPANTHANDLES")
        if handles.isSuperset(of: ["z_pk", "zvalue"]),
           links.isSuperset(of: ["z_2remoteparticipantcalls", "z_4remoteparticipanthandles"]) {
            participants = """
                (SELECT group_concat(address, ', ') FROM
                    (SELECT DISTINCT h.ZVALUE AS address FROM main.Z_2REMOTEPARTICIPANTHANDLES AS j
                     JOIN main.ZHANDLE AS h ON j.Z_4REMOTEPARTICIPANTHANDLES=h.Z_PK
                     WHERE j.Z_2REMOTEPARTICIPANTCALLS=m.Z_PK
                     ORDER BY h.ZVALUE LIMIT 64))
                """
        }
        let sql = """
            SELECT m._rowid_, m.ZUNIQUE_ID, m.ZDATE, m.ZDURATION, m.ZORIGINATED, m.ZANSWERED,
                   \(c.select("ZADDRESS")), \(c.select("ZNAME")), \(c.select("ZSERVICE_PROVIDER")), \(participants)
            FROM main.ZCALLRECORD AS m
            WHERE m._rowid_ > ?1 AND m.ZDATE >= ?2
            """
        return HistoryQuery(sql: sql, decode: { $0.call() })
    }

    func voicemail() throws -> HistoryQuery {
        let c = try columns("ZSTOREDMESSAGE", requiring: ["z_pk", "zrecorduuid", "zdatecreated", "zmessagetype"])
        let sql = """
            SELECT m._rowid_, m.ZRECORDUUID, m.ZDATECREATED, \(c.select("ZDURATION")),
                   \(c.select("ZFROM")), \(c.select("ZPROVIDER")),
                   CASE WHEN COALESCE(\(c.select("ZISSENSITIVE")),0)=0 THEN \(c.select("ZTRANSCRIPT")) END
            FROM main.ZSTOREDMESSAGE AS m
            WHERE m._rowid_ > ?1 AND m.ZDATECREATED >= ?2 AND m.ZMESSAGETYPE=0
                AND \(c.select("ZDATEDELETED")) IS NULL AND COALESCE(\(c.select("ZMAILBOXTYPE")),0)=0
            """
        return HistoryQuery(sql: sql, decode: { $0.voicemail() })
    }
}

private extension HistoryRow {
    func recordID() -> String? {
        if let id = text(1) { return UUID(uuidString: id)?.uuidString ?? id }
        guard let bytes = blob(1, max: 16), bytes.count == 16 else { return nil }
        let x = Array(bytes)
        return UUID(uuid: (x[0], x[1], x[2], x[3], x[4], x[5], x[6], x[7],
                           x[8], x[9], x[10], x[11], x[12], x[13], x[14], x[15])).uuidString
    }

    func duration() -> String? {
        guard let seconds = number(3), seconds >= 0, seconds < 1_000_000_000 else { return nil }
        let n = Int(seconds.rounded())
        return String(format: "%d:%02d:%02d", n / 3600, n / 60 % 60, n % 60)
    }

    func call() -> HistoryRecord? {
        guard let id = recordID(), let date = date(2), let outgoing = bool(4), let answered = bool(5) else { return nil }
        let address = text(9) ?? text(6)
        let name = text(7)
        let title = outgoing ? "Outgoing call" : (answered ? "Answered call" : "Missed call")
        let duration = duration()
        var details = [title]
        if let name { details.append("Caller ID · \(name)") }
        if let address { details.append("Remote party · \(address)") }
        if !answered && !outgoing { details.append("Unanswered or declined") }
        details.append("Duration · \(duration ?? "unavailable")")
        if let provider = text(8) { details.append("Provider · \(provider)") }
        return HistoryRecord(kind: .call, sourceID: id, conversationID: address ?? id, date: date,
                             outgoing: outgoing, correspondent: address ?? name ?? "Unknown caller",
                             title: title, body: details.joined(separator: "\n"),
                             incomplete: address == nil || duration == nil)
    }

    func voicemail() -> HistoryRecord? {
        guard let id = recordID(), let date = date(2) else { return nil }
        let address = text(4)
        let duration = duration()
        let transcript = blob(6, max: 524_288).flatMap(VoicemailText.decode)
        var details = ["Duration · \(duration ?? "unavailable")"]
        if let provider = text(5) { details.append("Provider · \(provider)") }
        details.append("Audio stays in Phone.")
        details.append(transcript.map { "\nAutomatic transcript\n\($0)" } ?? "\n[Transcript unavailable or withheld.]")
        // A transcript arriving after the initial sync is a distinct version.
        return HistoryRecord(kind: .voicemail, sourceID: transcript == nil ? id + "/metadata" : id,
                             conversationID: address ?? id, date: date, outgoing: false,
                             correspondent: address ?? "Unknown caller", title: "Voicemail",
                             body: details.joined(separator: "\n"),
                             incomplete: address == nil || duration == nil || transcript == nil)
    }
}
