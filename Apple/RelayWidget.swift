import Foundation
import SwiftUI
import WidgetKit

private struct RelayEntry: TimelineEntry {
    let date: Date
    let snapshot: MailSnapshot
    var example = false

    static func sample() -> Self {
        let now = Date()
        let mail = Counts(inbox: 24, drafts: 4, unread: 9, asOf: now)
        let reminder = ReminderSummary(count: 3, asOf: now.addingTimeInterval(-120), partial: false)
        return Self(date: now, snapshot: MailSnapshot(mail: mail, reminder: reminder, now: now),
                    example: true)
    }
}

private struct RelayProvider: TimelineProvider {
    func placeholder(in context: Context) -> RelayEntry { .sample() }

    func getSnapshot(in context: Context, completion: @escaping @Sendable (RelayEntry) -> Void) {
        if context.isPreview { completion(.sample()); return }
        completion(RelayEntry(date: Date(), snapshot: RelayBridge.snapshot()))
    }

    func getTimeline(in context: Context,
                     completion: @escaping @Sendable (Timeline<RelayEntry>) -> Void) {
        if context.isPreview { completion(Timeline(entries: [.sample()], policy: .never)); return }
        Task {
            // The app reloads the timeline immediately after saving a reading.
            // Avoid a second Fastmail request when the data just arrived.
            let prior = RelayBridge.snapshot()
            let recent = prior.mailDate.map { Date().timeIntervalSince($0) < 45 } ?? false
            let snapshot: MailSnapshot
            if recent {
                snapshot = prior
            } else {
                snapshot = (try? await RelayBridge.refresh()) ?? RelayBridge.snapshot()
            }
            let now = Date()
            // Schedule the stale badges even if WidgetKit postpones our next fetch.
            var dates: Set<Date> = [now]
            for date in [snapshot.mailDate, snapshot.reminderDate].compactMap({ $0 }) {
                let staleAt = date.addingTimeInterval(3600)
                if staleAt > now { dates.insert(staleAt) }
            }
            let entries = dates.sorted().map { RelayEntry(date: $0, snapshot: snapshot) }
            completion(Timeline(entries: entries, policy: .after(now.addingTimeInterval(900))))
        }
    }
}

@main
struct RelayWidget: Widget {
    private static let destinations: [String: URL] = [
        "inbox": URL(string: "inboxrelay://inbox")!,
        "drafts": URL(string: "inboxrelay://drafts")!,
        "remindMe": URL(string: "inboxrelay://remindMe")!
    ]

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: RelayBridge.kind, provider: RelayProvider()) { entry in
            MailCard(snapshot: entry.snapshot, now: entry.date,
                     destinations: entry.example ? [:] : Self.destinations)
                .containerBackground(for: .widget) { Color.clear }
        }
        .configurationDisplayName("InboxRelay")
        .description("Fastmail Inbox and Drafts, plus Remind Me from Apple Mail on your Mac.")
        .supportedFamilies([.systemMedium])
        .contentMarginsDisabled()
    }
}
