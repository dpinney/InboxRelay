// Optional local-only clipboard path for a GitHub login in a browser.
import AppKit

let input = FileHandle.standardInput.readDataToEndOfFile()
guard !input.isEmpty, input.count <= 48 * 1024, let value = String(data: input, encoding: .ascii)
else { exit(1) }

let board = NSPasteboard.general
let item = NSPasteboardItem()
guard item.setString(value, forType: .string),
      item.setData(Data(), forType: .init("org.nspasteboard.ConcealedType")),
      item.setData(Data(), forType: .init("org.nspasteboard.TransientType"))
else { exit(1) }
board.prepareForNewContents(with: .currentHostOnly)
guard board.writeObjects([item]) else { exit(1) }
let generation = board.changeCount
print("Copied. Paste into the GitHub environment Secret field now. Keep this window open for up to two minutes.")
fflush(stdout)
for _ in 0..<120 {
    if board.changeCount != generation { break }
    Thread.sleep(forTimeInterval: 1)
}
if board.changeCount == generation { board.clearContents() }
