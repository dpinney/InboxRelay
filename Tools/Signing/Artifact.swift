// Only read the raw key from stdin. Bind the archive to one GitHub run and commit.
import CryptoKit
import Foundation

func transform() throws {
    let args = CommandLine.arguments
    let raw = FileHandle.standardInput.readDataToEndOfFile()
    guard args.count == 5, raw.count == 32 else { exit(2) }
    let key = SymmetricKey(data: raw)
    let input = try Data(contentsOf: URL(fileURLWithPath: args[2]))
    let context = Data(args[4].utf8)
    let output: Data
    switch args[1] {
    case "seal":
        guard let sealed = try AES.GCM.seal(input, using: key, authenticating: context).combined
        else { exit(2) }
        output = sealed
    case "open":
        let box = try AES.GCM.SealedBox(combined: input)
        output = try AES.GCM.open(box, using: key, authenticating: context)
    default:
        exit(2)
    }
    try output.write(to: URL(fileURLWithPath: args[3]), options: .withoutOverwriting)
}

do { try transform() } catch { exit(1) }
