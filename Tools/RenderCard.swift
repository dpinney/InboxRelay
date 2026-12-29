import AppKit
import SwiftUI

// Render only synthetic counts. This tool does not link the app or read a Keychain.
@main
struct RenderCard {
    @MainActor static func main() throws {
        _ = NSApplication.shared
        let time = Date(timeIntervalSince1970: 1_800_015_120)
        let mail = Counts(inbox: 24, drafts: 4, unread: 9, asOf: time)
        let reminder = ReminderSummary(count: 3, asOf: time.addingTimeInterval(-120), partial: false)
        let sample = MailSnapshot(mail: mail, reminder: reminder, now: time)
        let content = HStack(spacing: 20) {
            MailCard(snapshot: sample, now: time).frame(width: 344, height: 164)
                .environment(\.colorScheme, .light)
            MailCard(snapshot: sample, now: time).frame(width: 344, height: 164)
                .environment(\.colorScheme, .dark)
        }
        .padding(24)
        .background(Color(red: 0.82, green: 0.87, blue: 0.93))
        let renderer = ImageRenderer(content: content)
        renderer.scale = 2
        guard let image = renderer.cgImage, image.width == 1512,
              let bytes = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
        else { throw CocoaError(.fileWriteUnknown) }
        try bytes.write(to: URL(fileURLWithPath: "MailCard.png"))
    }
}
