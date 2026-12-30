#if os(macOS)
import CoreGraphics
import Foundation

/// Only the Mac host can post the fixed Mail shortcut. Neither the URL nor the
/// selected account supplies the target application, key code or modifiers.
enum MailFavorite {
    static let bundleID = "com.apple.mail"

    static func handles(_ route: MailboxRoute, mode: MailboxMode) -> Bool {
        // Keep an explicitly installed individual shortcut. The older Mail
        // Counts shortcut cannot select Remind Me and would open Inbox.
        route == .remindMe && (mode == .appleMail || mode == .counts)
    }

    static func canPost(to mailPID: pid_t, frontPID: pid_t?, bundleID: String?,
                        allowed: Bool, held: CGEventFlags) -> Bool {
        // Control-Command-5 could MOVE mail. Never inherit physical modifiers.
        allowed && mailPID > 0 && frontPID == mailPID && bundleID == self.bundleID &&
            held.intersection([.maskControl, .maskAlternate, .maskShift]).isEmpty
    }

    static func keyPair() -> (down: CGEvent, up: CGEvent)? {
        let five: CGKeyCode = 0x17 // kVK_ANSI_5 on the number row
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: five, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: five, keyDown: false)
        else { return nil }
        down.flags = .maskCommand
        up.flags = .maskCommand
        return (down, up)
    }
}
#endif
