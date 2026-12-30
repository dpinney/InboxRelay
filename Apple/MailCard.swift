import AppIntents
import Foundation
import SwiftUI

/// An unlinked area in a widget opens the host by default. Consume the tap
/// without launching the app, calling Shortcuts, or changing any data.
struct ReminderCountIntent: AppIntent {
    static var title: LocalizedStringResource { "Remind Me Count" }
    static var isDiscoverable: Bool { false }
    static var openAppWhenRun: Bool { false }
    func perform() async throws -> some IntentResult { .result() }
}

/// Shared by the medium widget and the in-app preview. The timeline provides
/// the display time, so relative freshness never depends on a live clock here.
struct MailCard: View {
    let snapshot: MailSnapshot
    let now: Date
    let widgetLinks: Bool
    let onSelect: ((MailboxRoute) -> Void)?

    @Environment(\.colorScheme) private var scheme

    init(snapshot: MailSnapshot, now: Date, widgetLinks: Bool = false,
         onSelect: ((MailboxRoute) -> Void)? = nil) {
        self.snapshot = snapshot
        self.now = now
        self.widgetLinks = widgetLinks
        self.onSelect = onSelect
    }

    private var dark: Bool { scheme == .dark }
    private var ink: Color {
        dark ? Color(white: 0.97) : Color(red: 0.07, green: 0.14, blue: 0.23)
    }
    private var blue: Color {
        dark ? Color(red: 0.50, green: 0.77, blue: 1) : Color(red: 0.02, green: 0.34, blue: 0.73)
    }
    private var teal: Color {
        dark ? .teal : Color(red: 0, green: 0.47, blue: 0.50)
    }
    private var amber: Color {
        dark ? Color(red: 1, green: 0.76, blue: 0.41) : Color(red: 0.62, green: 0.30, blue: 0.02)
    }

    var body: some View {
        VStack(spacing: 4) {
            header
            HStack(spacing: 0) {
                tile(.drafts, "square.and.pencil", teal, snapshot.drafts)
                rule
                tile(.inbox, "tray.fill", blue, snapshot.inbox)
                rule
                reminderTile.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            HStack(spacing: 6) {
                stamp("Fastmail", snapshot.mailDate)
                Spacer(minLength: 0)
                stamp("Mac", snapshot.reminderDate, partial: snapshot.reminderPartial)
            }
            .font(.system(size: 11, weight: .medium))
            .monospacedDigit()
            .minimumScaleFactor(0.75)
        }
        .lineLimit(1)
        .foregroundStyle(ink)
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .background {
            let paper = dark ? Color(red: 0.06, green: 0.10, blue: 0.16) : Color.white
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(LinearGradient(colors: [blue.opacity(0.07), .clear],
                                     startPoint: .topLeading, endPoint: .bottomTrailing))
                .background(paper, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        }
    }

    private var header: some View {
        HStack(spacing: 6) {
            Image(systemName: "envelope.fill").foregroundStyle(blue).accessibilityHidden(true)
            Text("Mail")
            Spacer(minLength: 0)
            if let unread = snapshot.unread {
                destination(.unread) {
                    Text("\(unread.formatted()) unread in Drafts + Inbox")
                        .font(.system(size: 12, weight: .semibold))
                        .minimumScaleFactor(0.72)
                        .foregroundStyle(blue)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(blue.opacity(0.09), in: Capsule())
                        .privacySensitive()
                }
            }
        }
        .font(.system(size: 16, weight: .semibold))
    }

    private var rule: some View {
        Rectangle().fill(ink.opacity(0.13)).frame(width: 1, height: 48)
            .accessibilityHidden(true)
    }

    @ViewBuilder
    private var reminderTile: some View {
        let content = cell("Remind Me", "clock.fill", amber, snapshot.reminderCount,
                           partial: snapshot.reminderPartial)
        if widgetLinks {
            Button(intent: ReminderCountIntent()) { content }
                .buttonStyle(.plain)
                .accessibilityRepresentation { content }
        } else {
            content
        }
    }

    private func tile(_ route: MailboxRoute, _ symbol: String, _ tint: Color,
                      _ value: Int?) -> some View {
        destination(route) { cell(route.title, symbol, tint, value) }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func cell(_ title: String, _ symbol: String, _ tint: Color,
                      _ value: Int?, partial: Bool = false) -> some View {
        VStack(spacing: 2) {
            Text(value.map { $0.formatted() } ?? "—")
                .font(.system(size: 38, weight: .semibold, design: .rounded))
                .minimumScaleFactor(0.36)
                .foregroundStyle(value == nil ? ink.opacity(0.44) : ink)
            HStack(spacing: 4) {
                Image(systemName: symbol).foregroundStyle(tint)
                Text(title).minimumScaleFactor(0.75)
            }
            .font(.system(size: 12, weight: .medium))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("\(title), \(value?.formatted() ?? "unavailable")\(partial ? ", partial estimate" : "")"))
        .privacySensitive()
    }

    @ViewBuilder
    private func destination<Content: View>(_ route: MailboxRoute, @ViewBuilder content: () -> Content) -> some View {
        if let onSelect {
            Button { onSelect(route) } label: { content() }.buttonStyle(.plain)
        } else if widgetLinks {
            Link(destination: route.widgetURL) { content() }.buttonStyle(.plain)
        } else {
            content()
        }
    }

    private func stamp(_ source: String, _ date: Date?, partial: Bool = false) -> some View {
        let stale = date.map { now.timeIntervalSince($0) >= 3600 } ?? false
        let state = (partial ? " · Partial" : "") + (stale ? " · Stale" : "")
        let time = date.map {
            let today = Calendar.current.isDate($0, inSameDayAs: now)
            return $0.formatted(date: today ? .omitted : .abbreviated,
                                time: today ? .shortened : .omitted)
        } ?? "unavailable"
        let spoken = date?.formatted(date: .abbreviated, time: .shortened) ?? "unavailable"
        return Text("\(source)\(state) · \(time)")
            .foregroundStyle((stale || partial) ? amber : ink.opacity(0.69))
            .accessibilityLabel(Text("\(source)\(state), \(spoken)"))
    }
}
