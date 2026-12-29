import Foundation
import MailIndex
import MailCore
import ArchiveProbe

// An explicit local input is required. No automatic discovery, network or writes.
let arguments = Array(CommandLine.arguments.dropFirst())
let options = ["--mail-data", "--messages", "--calls", "--voicemail"]
guard arguments.count == 2, options.contains(arguments[0]), !arguments[1].isEmpty else {
    print("""
        Usage: relay-check --mail-data PATH_TO_MAILDATA_FOLDER
               relay-check --messages PATH_TO_MESSAGES_DATABASE
               relay-check --calls PATH_TO_CALL_HISTORY_DATABASE
               relay-check --voicemail PATH_TO_VOICEMAIL_DATABASE
        All counts are local estimates. Database rows can include non-message events.
        """)
    exit(arguments == ["--help"] ? 0 : 64)
}
func emit(_ result: some Encodable) throws {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    encoder.outputFormatting = [.sortedKeys]
    print(String(decoding: try encoder.encode(result), as: UTF8.self))
}
do {
    let file = URL(fileURLWithPath: arguments[1], isDirectory: arguments[0] == "--mail-data")
    switch arguments[0] {
    case "--messages": try emit(ArchiveProbe.messages(database: file))
    case "--calls": try emit(ArchiveProbe.calls(database: file))
    case "--voicemail": try emit(ArchiveProbe.voicemails(database: file))
    default:
        let result = try MailIndexReader.read(mailData: file)
        let summary = ReminderSummary(count: result.count, asOf: Date(), partial: result.partial)
        guard summary.replacing(nil) != nil else { throw MailIndexError.missingReminderMetadata }
        try emit(summary)
    }
} catch {
    FileHandle.standardError.write(Data("Unavailable. \(error.localizedDescription)\n".utf8))
    exit(1)
}
