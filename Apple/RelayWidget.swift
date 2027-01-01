import AppIntents
import Foundation
import SwiftUI
import WidgetKit

struct ConfigureMailWidget: WidgetConfigurationIntent {
    static var title: LocalizedStringResource { "InboxRelay" }
    static var description: IntentDescription {
        IntentDescription("Choose the main count. For Flagged, also enable flagged counts in InboxRelay on this device.")
    }

    @Parameter(title: "Featured count", default: MailCounter.inbox)
    var featured: MailCounter
}

private struct RelayEntry: TimelineEntry {
    let date: Date
    let snapshot: MailSnapshot
    let featured: MailCounter
    var example = false
    var refreshFailed = false

    static func sample(_ featured: MailCounter = .inbox) -> Self {
        let now = Date()
        let mail = Counts(inbox: 24, drafts: 4, unread: 9, asOf: now,
                          flagged: featured == .flagged ? 6 : nil)
        let reminder = ReminderSummary(count: 3, asOf: now.addingTimeInterval(-120), partial: false)
        return Self(date: now, snapshot: MailSnapshot(mail: mail, reminder: reminder, now: now),
                    featured: featured, example: true)
    }
}

private struct RelayProvider: AppIntentTimelineProvider {
    func placeholder(in context: Context) -> RelayEntry { .sample() }

    func snapshot(for configuration: ConfigureMailWidget, in context: Context) async -> RelayEntry {
        if context.isPreview { return .sample(configuration.featured) }
        return RelayEntry(date: Date(), snapshot: RelayBridge.snapshot(), featured: configuration.featured)
    }

    func timeline(for configuration: ConfigureMailWidget, in context: Context) async -> Timeline<RelayEntry> {
        let featured = configuration.featured
        if context.isPreview {
            return Timeline(entries: [.sample(featured)], policy: .never)
        }

        let onlyReminders = context.family == .systemSmall && featured == .reminders
        var failed = false
        if !onlyReminders {
            let prior = RelayBridge.snapshot()
            let success = await MailWidgetRequests.shared.refresh(manual: false, cachedDate: prior.mailDate)
            failed = !success
        }
        let reading = RelayBridge.snapshot()
        let now = Date()
        // Preserve the last good timestamps. Even if WidgetKit delays a new
        // fetch, the labels can switch to stale at the one-hour boundary.
        var dates: Set<Date> = [now]
        for date in [reading.mailDate, reading.reminderDate].compactMap({ $0 }) {
            let staleAt = date.addingTimeInterval(3600)
            if staleAt > now { dates.insert(staleAt) }
        }
        let entries = dates.sorted().map {
            RelayEntry(date: $0, snapshot: reading, featured: featured, refreshFailed: failed)
        }
        return Timeline(entries: entries, policy: .after(now.addingTimeInterval(900)))
    }
}

private struct RelayWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: RelayEntry

    private var size: MailCard.Size {
        switch family {
        case .systemSmall: return .compact
        case .systemLarge: return .expanded
        default: return .regular
        }
    }

    var body: some View {
        MailCard(snapshot: entry.snapshot, now: entry.date, widgetLinks: !entry.example,
                 size: size, featured: entry.featured, showsRefresh: true, refreshFailed: entry.refreshFailed)
            .widgetURL(size == .compact && !entry.example ? entry.featured.route?.widgetURL : nil)
            .containerBackground(for: .widget) { Color.clear }
    }
}

@main
struct RelayWidget: Widget {
    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: RelayBridge.kind, intent: ConfigureMailWidget.self, provider: RelayProvider()) { entry in
            RelayWidgetView(entry: entry)
        }
        .configurationDisplayName("InboxRelay")
        .description("Choose a featured count and refresh Fastmail from your widget.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
        .contentMarginsDisabled()
    }
}
