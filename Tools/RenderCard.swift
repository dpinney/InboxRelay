import AppKit
import SwiftUI

// This executable compiles MailCard without Apple/Bridge.swift. Exercise its
// refresh logic entirely offline. No Keychain access or transport is linked.
@MainActor
enum RelayBridge {
    nonisolated static let kind = "fixture"
    nonisolated static func inspect() -> (revision: UUID?, snapshot: MailSnapshot) {
        (nil, MailSnapshot(mail: nil, reminder: nil))
    }

    static var attempts: [UUID?] = []
    static func refresh(widget: Bool, expectedRevision: UUID?) async throws {
        attempts.append(expectedRevision)
        throw URLError(.notConnectedToInternet)
    }
}

@main
struct RenderCard {
    enum CheckFailure: Error { case layout, unexpectedFetch, duplicateRequest, staleFailure }

    @MainActor static func main() async throws {
        _ = NSApplication.shared
        try await checkWidgetBehavior()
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
        try render(content, name: "MailCard.png", height: 164)

        let flagged = Counts(inbox: 24, drafts: 4, unread: 9, asOf: time, flagged: 6)
        let complete = MailSnapshot(mail: flagged, reminder: reminder, now: time)
        let older = ReminderSummary(count: 12, asOf: time.addingTimeInterval(-4100), partial: true)
        let partial = MailSnapshot(mail: flagged, reminder: older, now: time)
        let widgets = HStack(spacing: 20) {
            VStack(spacing: 16) {
                HStack(spacing: 16) {
                    MailCard(snapshot: sample, now: time, size: .compact, featured: .unread, presentation: .render)
                        .frame(width: 164, height: 164)
                        .environment(\.colorScheme, .light)
                    MailCard(snapshot: partial, now: time, size: .compact, featured: .reminders, presentation: .render)
                        .frame(width: 164, height: 164)
                        .environment(\.colorScheme, .dark)
                }
                MailCard(snapshot: complete, now: time, presentation: .render)
                    .frame(width: 344, height: 164)
                    .environment(\.colorScheme, .light)
            }
            MailCard(snapshot: complete, now: time, size: .expanded, featured: .flagged, presentation: .render)
                .frame(width: 344, height: 344)
                .environment(\.colorScheme, .dark)
        }
        try render(widgets, name: "MailWidgets.png", height: 344)
    }

    @MainActor static func checkWidgetBehavior() async throws {
        let counts: [MailCounter: MailboxRoute] = [.inbox: .inbox, .drafts: .drafts, .unread: .unread]
        for counter in MailCounter.allCases {
            let columns = Set([counter.columns.left, counter, counter.columns.right])
            guard columns.count == 3, columns.contains(.inbox), columns.contains(.drafts),
                  counter.route == counts[counter] else { throw CheckFailure.layout }
        }
        let requests = MailWidgetRequests.shared
        let first = UUID(), next = UUID(), sample = Date()
        let recent = await requests.refresh(manual: false, revision: first, cachedDate: sample)
        guard recent == .skipped, RelayBridge.attempts.isEmpty else { throw CheckFailure.unexpectedFetch }
        // One failed button press should not cause the ensuing automatic
        // reload, or taps from other sizes, to repeat the offline request.
        let pressed = await requests.refresh(manual: true, revision: first, cachedDate: sample)
        let reloaded = await requests.refresh(manual: false, revision: first, cachedDate: sample)
        let tappedAgain = await requests.refresh(manual: true, revision: first, cachedDate: sample)
        guard pressed.showsFailure(revision: first, mailDate: sample),
              pressed == reloaded, pressed == tappedAgain, RelayBridge.attempts == [first]
        else { throw CheckFailure.duplicateRequest }
        // A newer host reading or different connection supersedes the error.
        guard !pressed.showsFailure(revision: first, mailDate: sample.addingTimeInterval(1)),
              !pressed.showsFailure(revision: next, mailDate: sample),
              !pressed.showsFailure(revision: nil, mailDate: nil) else { throw CheckFailure.staleFailure }
        let disconnected = await requests.refresh(manual: true, revision: nil, cachedDate: nil)
        let replacement = await requests.refresh(manual: true, revision: next, cachedDate: nil)
        guard disconnected == .skipped, replacement.showsFailure(revision: next, mailDate: nil),
              !replacement.showsFailure(revision: next, mailDate: sample),
              RelayBridge.attempts == [first, next] else { throw CheckFailure.staleFailure }
    }

    @MainActor static func render<Content: View>(_ content: Content, name: String, height: Int) throws {
        let renderer = ImageRenderer(content: content.padding(24)
            .background(Color(red: 0.82, green: 0.87, blue: 0.93)))
        renderer.scale = 2
        guard let image = renderer.cgImage, image.width == 1512, image.height == 2 * (height + 48),
              let bytes = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
        else { throw CocoaError(.fileWriteUnknown) }
        try bytes.write(to: URL(fileURLWithPath: name))
    }
}
