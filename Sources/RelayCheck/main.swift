import Foundation
import MailIndex
import MailCore

// No automatic discovery of personal data. No network or background service.
let arguments = Array(CommandLine.arguments.dropFirst())
guard arguments.count == 2, arguments[0] == "--mail-data", !arguments[1].isEmpty else {
    print("Usage: relay-check --mail-data /path/to/MailData")
    exit(arguments == ["--help"] ? 0 : 64)
}
do {
    let result = try MailIndexReader.read(mailData: URL(fileURLWithPath: arguments[1], isDirectory: true))
    let summary = ReminderSummary(count: result.count, asOf: Date(), partial: result.partial)
    guard summary.replacing(nil) != nil else { throw MailIndexError.missingReminderMetadata }
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    encoder.outputFormatting = [.sortedKeys]
    print(String(decoding: try encoder.encode(summary), as: UTF8.self))
} catch {
    FileHandle.standardError.write(Data("Remind Me unavailable. \(error.localizedDescription)\n".utf8))
    exit(1)
}
