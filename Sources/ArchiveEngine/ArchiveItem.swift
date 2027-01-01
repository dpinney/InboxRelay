import ArchiveLedger
import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import COpenSSL
#endif

public enum ArchiveKind: String, CaseIterable, Sendable, Codable {
    case message, call, voicemail

    var source: ArchiveEvent.Source {
        switch self {
        case .message: return .message
        case .call: return .call
        case .voicemail: return .voicemail
        }
    }
}

public struct HistoryPage: Sendable {
    public let records: [HistoryRecord]
    public let next: Int64?
    public let skipped: Int

    public init(records: [HistoryRecord], next: Int64?, skipped: Int) {
        self.records = records
        self.next = next
        self.skipped = skipped
    }
}

public struct HistoryRecord: Sendable, Equatable {
    public let kind: ArchiveKind
    public let sourceID: String
    public let conversationID: String
    public let date: Date
    public let outgoing: Bool
    public let correspondent: String
    public let title: String
    public let body: String
    public let incomplete: Bool
    public let isGroupMessage: Bool
    public let groupSender: String?

    public init(kind: ArchiveKind, sourceID: String, conversationID: String,
                date: Date, outgoing: Bool, correspondent: String,
                title: String, body: String, incomplete: Bool = false,
                isGroupMessage: Bool = false, groupSender: String? = nil) {
        self.kind = kind
        self.sourceID = sourceID
        self.conversationID = conversationID
        self.date = date
        self.outgoing = outgoing
        self.correspondent = correspondent
        self.title = title
        self.body = body
        self.incomplete = incomplete
        self.isGroupMessage = isGroupMessage
        self.groupSender = groupSender
    }
}

public struct ArchiveItem: Sendable {
    public let event: ArchiveEvent
    public let threadID: UUID
    public let record: HistoryRecord

    public init(event: ArchiveEvent, threadID: UUID, record: HistoryRecord) {
        self.event = event
        self.threadID = threadID
        self.record = record
    }

    static func event(accountID: String, record: HistoryRecord) -> ArchiveEvent {
        let kind = record.kind
        let id = Self.identifier(["event", accountID, kind.rawValue, record.sourceID])
        return ArchiveEvent(source: kind.source, id: id)
    }

    public init(accountID: String, record: HistoryRecord) {
        self.init(accountID: accountID, event: Self.event(accountID: accountID, record: record), record: record)
    }

    init(accountID: String, event: ArchiveEvent, record: HistoryRecord) {
        let conversation = record.conversationID.isEmpty ? record.sourceID : record.conversationID
        self.init(event: event,
                  threadID: Self.identifier(["conversation", accountID, record.kind.rawValue, conversation]),
                  record: record)
    }

    // Version 8 UUIDs. Stable across restarts and replacement Macs. This is
    // pseudonymization for deduplication, not encryption of phone numbers.
    static func identifier(_ components: [String]) -> UUID {
        let data = Data((["InboxRelay-1"] + components).map { "\($0.utf8.count):\($0)" }.joined().utf8)
        #if canImport(CryptoKit)
        var b = Array(SHA256.hash(data: data))
        #else
        var b = [UInt8](repeating: 0, count: Int(SHA256_DIGEST_LENGTH))
        _ = data.withUnsafeBytes { SHA256($0.baseAddress, $0.count, &b) }
        #endif
        b[6] = (b[6] & 0x0f) | 0x80
        b[8] = (b[8] & 0x3f) | 0x80
        return UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7],
                           b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
    }
}

public protocol ArchiveLookup: Sendable {
    var accountID: String { get }
    func contains(_ event: ArchiveEvent) async throws -> Bool
}

public protocol ArchiveDestination: ArchiveLookup {
    func store(_ item: ArchiveItem) async -> ArchiveLedger.Outcome
}
