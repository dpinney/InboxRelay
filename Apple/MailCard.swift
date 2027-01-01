import AppIntents
import Foundation
import SwiftUI
import WidgetKit

/// An unlinked widget region would otherwise launch the host on tap.
/// Remind Me and Flagged are readings, never mailbox shortcuts.
struct ReminderCountIntent: AppIntent {
    static var title: LocalizedStringResource { "Read-only Mail Count" }
    static var isDiscoverable: Bool { false }
    static var openAppWhenRun: Bool { false }
    func perform() async throws -> some IntentResult { .result() }
}

/// Share work across widget sizes for one connection and settings revision.
/// Keep only opaque revisions, times and outcomes here, never mail or tokens.
actor MailWidgetRequests {
    static let shared = MailWidgetRequests()

    enum Outcome: Sendable, Equatable {
        case skipped, updated
        case failed(revision: UUID, priorDate: Date?)

        // The host can replace the account, change Flagged, disconnect or
        // save a newer reading while the widget is waiting for Fastmail.
        func showsFailure(revision: UUID?, mailDate: Date?) -> Bool {
            guard case let .failed(original, priorDate) = self, original == revision else { return false }
            guard let mailDate else { return true }
            return priorDate.map { mailDate <= $0 } ?? false
        }
    }

    private var running: [UUID: Task<Outcome, Never>] = [:]
    private var recent: [UUID: (end: Date, outcome: Outcome)] = [:]

    func refresh(manual: Bool, revision: UUID?, cachedDate: Date?) async -> Outcome {
        guard let revision, !Task.isCancelled else { return .skipped }
        if let task = running[revision] { return await task.value }
        let now = Date()
        // WidgetKit reloads after a button press, including on failure.
        recent = recent.filter { (0..<45).contains(now.timeIntervalSince($0.value.end)) }
        if let last = recent[revision], !manual || now.timeIntervalSince(last.end) < 5 {
            return last.outcome
        }
        if !manual, let cachedDate, (-60..<45).contains(now.timeIntervalSince(cachedDate)) {
            return .skipped
        }
        let task = Task<Outcome, Never> {
            do {
                try await RelayBridge.refresh(widget: true, expectedRevision: revision)
                return .updated
            } catch {
                return .failed(revision: revision, priorDate: cachedDate)
            }
        }
        running[revision] = task
        let outcome = await task.value
        running[revision] = nil
        recent[revision] = (Date(), outcome)
        return outcome
    }
}

struct RefreshMailCountsIntent: AppIntent {
    static var title: LocalizedStringResource { "Refresh Fastmail Counts" }
    static var isDiscoverable: Bool { false }
    static var openAppWhenRun: Bool { false }

    func perform() async throws -> some IntentResult {
        let prior = RelayBridge.inspect()
        let outcome = await MailWidgetRequests.shared.refresh(
            manual: true, revision: prior.revision, cachedDate: prior.snapshot.mailDate)
        if outcome == .updated {
            WidgetCenter.shared.reloadTimelines(ofKind: RelayBridge.kind)
        }
        return .result()
    }
}

enum MailCounter: String, AppEnum, Sendable {
    case inbox, drafts, unread, reminders, flagged

    static var typeDisplayRepresentation: TypeDisplayRepresentation { "Mail Count" }
    static var caseDisplayRepresentations: [Self: DisplayRepresentation] {
        [.inbox: "Inbox", .drafts: "Drafts", .unread: "Unread", .reminders: "Remind Me", .flagged: "Flagged"]
    }

    var route: MailboxRoute? {
        switch self {
        case .inbox: return .inbox
        case .drafts: return .drafts
        case .unread: return .unread
        case .reminders, .flagged: return nil
        }
    }

    var title: String {
        switch self {
        case .inbox: return "Inbox"
        case .drafts: return "Drafts"
        case .unread: return "Unread"
        case .reminders: return "Remind Me"
        case .flagged: return "Flagged"
        }
    }

    var symbol: String {
        switch self {
        case .inbox: return "tray.fill"
        case .drafts: return "square.and.pencil"
        case .unread: return "envelope.badge.fill"
        case .reminders: return "clock.fill"
        case .flagged: return "flag.fill"
        }
    }

    func value(in snapshot: MailSnapshot) -> Int? {
        switch self {
        case .inbox: return snapshot.inbox
        case .drafts: return snapshot.drafts
        case .unread: return snapshot.unread
        case .reminders: return snapshot.reminderCount
        case .flagged: return snapshot.flagged
        }
    }

    // The featured count occupies the center. Preserve the original order by
    // default, and keep both mailbox shortcuts in every configuration.
    var columns: (left: Self, right: Self) {
        switch self {
        case .inbox: return (.drafts, .reminders)
        case .drafts: return (.inbox, .reminders)
        case .unread, .reminders, .flagged: return (.drafts, .inbox)
        }
    }
}

/// Shared by the app, widgets and offline renderer. The timeline supplies
/// the display time so a stale badge doesn't require a network request.
struct MailCard: View {
    enum Size { case compact, regular, expanded }
    enum Presentation { case app, widget, gallery, render }

    let snapshot: MailSnapshot
    let now: Date
    let onSelect: ((MailboxRoute) -> Void)?
    let size: Size
    let featured: MailCounter
    let presentation: Presentation
    let refreshFailed: Bool

    @Environment(\.colorScheme) private var scheme

    init(snapshot: MailSnapshot, now: Date,
         onSelect: ((MailboxRoute) -> Void)? = nil, size: Size = .regular,
         featured: MailCounter = .inbox, presentation: Presentation = .app, refreshFailed: Bool = false) {
        self.snapshot = snapshot
        self.now = now
        self.onSelect = onSelect
        self.size = size
        self.featured = featured
        self.presentation = presentation
        self.refreshFailed = refreshFailed
    }

    private var widgetLinks: Bool { presentation == .widget }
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

    private func tint(_ counter: MailCounter) -> Color {
        switch counter {
        case .inbox, .unread: return blue
        case .drafts: return teal
        case .reminders: return amber
        case .flagged: return dark ? Color(red: 1, green: 0.62, blue: 0.53)
                                  : Color(red: 0.75, green: 0.20, blue: 0.09)
        }
    }

    var body: some View {
        let content = Group {
            switch size {
            case .compact: compact
            case .regular: regular
            case .expanded: expanded
            }
        }
        .lineLimit(1)
        .foregroundStyle(ink)
        .padding(.horizontal, size == .expanded ? 18 : 14)
        .padding(.vertical, size == .expanded ? 15 : 11)
        // Let the system remove the entire surface in StandBy and tinted mode.
        // An opaque white layer inside the foreground would obscure the counts.
        if presentation == .widget || presentation == .gallery {
            content.containerBackground(for: .widget) { surface }
        } else {
            content.background {
                surface.clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
            }
        }
    }

    private var surface: some View {
        LinearGradient(colors: [tint(featured).opacity(0.08), .clear],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
            .background(dark ? Color(red: 0.06, green: 0.10, blue: 0.16) : Color.white)
    }

    private var compact: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Image(systemName: featured.symbol).foregroundStyle(tint(featured)).widgetAccentable().accessibilityHidden(true)
                Text(featured.title).minimumScaleFactor(0.7)
                Spacer(minLength: 0)
                if featured != .reminders { refresh }
            }
            .font(.system(size: 14, weight: .semibold))
            destination(featured) {
                VStack(alignment: .leading, spacing: 0) {
                    number(featured, points: 54)
                    if featured == .unread {
                        Text("Drafts + Inbox").font(.system(size: 11, weight: .medium))
                    } else if featured == .flagged && snapshot.flagged == nil {
                        Text("Flagged unavailable").font(.system(size: 11, weight: .medium))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            }
            stamp(featured == .reminders, compact: true)
        }
    }

    private var regular: some View {
        VStack(spacing: 4) {
            header
            HStack(spacing: 0) {
                tile(featured.columns.left)
                rule
                tile(featured)
                rule
                tile(featured.columns.right)
            }
            footer
        }
    }

    private var expanded: some View {
        let others = MailCounter.allCases.filter {
            $0 != featured && ($0 != .flagged || snapshot.flagged != nil)
        }
        return VStack(spacing: 8) {
            header
            row(featured, highlighted: true)
            VStack(spacing: 0) {
                ForEach(others, id: \.self) { counter in
                    if counter != others.first { Divider() }
                    row(counter, highlighted: false)
                }
            }
            footer
        }
    }

    private var header: some View {
        HStack(spacing: 6) {
            Image(systemName: "envelope.fill").foregroundStyle(blue).widgetAccentable().accessibilityHidden(true)
            Text("Mail")
            Spacer(minLength: 0)
            if size == .regular {
                if snapshot.flagged != nil && featured != .flagged {
                    badge(.flagged)
                }
                if snapshot.unread != nil && featured != .unread {
                    badge(.unread)
                }
            }
            refresh
        }
        .font(.system(size: 16, weight: .semibold))
    }

    private func badge(_ counter: MailCounter) -> some View {
        destination(counter) {
            HStack(spacing: 4) {
                if counter == .flagged { Image(systemName: counter.symbol) }
                number(counter, points: 12)
                if counter == .unread {
                    Text(snapshot.flagged == nil || featured == .flagged ? "unread in Drafts + Inbox" : "unread")
                        .minimumScaleFactor(0.7)
                }
            }
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(tint(counter))
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(tint(counter).opacity(0.09), in: Capsule())
        }
    }

    @ViewBuilder private var refresh: some View {
        if presentation != .app {
            let icon = Image(systemName: "arrow.clockwise")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(blue)
                .frame(width: 28, height: 28)
                .background(blue.opacity(0.09), in: Circle())
                .contentShape(Rectangle())
            if widgetLinks {
                Button(intent: RefreshMailCountsIntent()) { icon }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Refresh Fastmail counts")
            } else {
                icon
            }
        }
    }

    private var rule: some View {
        Rectangle().fill(ink.opacity(0.13)).frame(width: 1, height: 48)
            .accessibilityHidden(true)
    }

    private func tile(_ counter: MailCounter) -> some View {
        destination(counter) {
            VStack(spacing: 2) {
                number(counter, points: 38)
                HStack(spacing: 4) {
                    Image(systemName: counter.symbol).foregroundStyle(tint(counter)).widgetAccentable()
                    Text(counter.title).minimumScaleFactor(0.7)
                }
                .font(.system(size: 12, weight: .medium))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func row(_ counter: MailCounter, highlighted: Bool) -> some View {
        destination(counter) {
            HStack(spacing: 10) {
                Image(systemName: counter.symbol)
                    .foregroundStyle(tint(counter))
                    .widgetAccentable()
                    .frame(width: 22)
                VStack(alignment: .leading, spacing: 1) {
                    Text(counter.title)
                    if counter == .unread || highlighted {
                        Text(detail(counter))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(ink.opacity(0.7))
                            .minimumScaleFactor(0.7)
                    }
                }
                .layoutPriority(1)
                Spacer(minLength: 0)
                number(counter, points: highlighted ? 42 : 23)
            }
            .font(.system(size: highlighted ? 18 : 15, weight: .semibold))
            .padding(.horizontal, highlighted ? 12 : 3)
            .frame(maxWidth: .infinity, minHeight: highlighted ? 56 : 32,
                   maxHeight: highlighted ? 82 : .infinity)
            .background(tint(counter).opacity(highlighted ? 0.1 : 0),
                        in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .frame(maxWidth: .infinity, maxHeight: highlighted ? 82 : .infinity)
    }

    private func detail(_ counter: MailCounter) -> String {
        switch counter {
        case .unread: return "Drafts + Inbox"
        case .reminders: return "Apple Mail on Mac"
        case .flagged where snapshot.flagged == nil: return "Flagged unavailable"
        default: return "Fastmail"
        }
    }

    private func number(_ counter: MailCounter, points: CGFloat) -> some View {
        let value = counter.value(in: snapshot)
        let label = value.map { $0 >= 1_000_000 ? $0.formatted(.number.notation(.compactName)) : $0.formatted() }
        return Text(label ?? "—")
            .font(.system(size: points, weight: .semibold, design: .rounded))
            .monospacedDigit()
            .minimumScaleFactor(0.35)
            .foregroundStyle(value == nil ? ink.opacity(0.47) : (points <= 12 ? tint(counter) : ink))
            .contentTransition(.numericText())
    }

    @ViewBuilder
    private func destination<Content: View>(_ counter: MailCounter, @ViewBuilder content: () -> Content) -> some View {
        let count = counter.value(in: snapshot)?.formatted() ?? "unavailable"
        let partial = counter == .reminders && snapshot.reminderPartial
        let title = counter == .unread ? "Unread in Drafts and Inbox" : counter.title
        let item = content()
            .contentShape(Rectangle())
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text("\(title), \(count)\(partial ? ", partial estimate" : "")"))
            .privacySensitive()
        if let route = counter.route {
            if let onSelect {
                Button { onSelect(route) } label: { item }.buttonStyle(.plain)
            } else if widgetLinks && size != .compact {
                // A small widget uses the single URL on RelayWidgetView.
                Link(destination: route.widgetURL) { item }.buttonStyle(.plain)
            } else {
                item
            }
        } else if widgetLinks {
            Button(intent: ReminderCountIntent()) { item }
                .buttonStyle(.plain)
                .accessibilityRepresentation { item }
        } else {
            item
        }
    }

    private var footer: some View {
        HStack(spacing: 6) {
            stamp(false)
            Spacer(minLength: 0)
            if size == .expanded || featured == .reminders || featured.columns.right == .reminders {
                stamp(true)
            } else if featured == .unread {
                Text("Unread in Drafts + Inbox")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(ink.opacity(0.69))
                    .minimumScaleFactor(0.7)
            } else if featured == .flagged && snapshot.flagged == nil {
                Text("Check Flagged in app")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(amber)
                    .minimumScaleFactor(0.7)
            }
        }
    }

    private func stamp(_ fromMac: Bool, compact: Bool = false) -> some View {
        let date = fromMac ? snapshot.reminderDate : snapshot.mailDate
        let source = fromMac ? "Mac" : "Fastmail"
        let stale = date.map { now.timeIntervalSince($0) >= 3600 } ?? false
        let partial = fromMac && snapshot.reminderPartial
        let failed = !fromMac && refreshFailed
        let state = [failed ? "Failed" : nil, partial ? "Partial" : nil, stale ? "Stale" : nil]
            .compactMap { $0 }.joined(separator: " · ")
        let time = date.map {
            let today = Calendar.current.isDate($0, inSameDayAs: now)
            return $0.formatted(date: today ? .omitted : .abbreviated,
                                time: today ? .shortened : .omitted)
        } ?? "unavailable"
        let spoken = date?.formatted(date: .abbreviated, time: .shortened) ?? "unavailable"
        let prefix = state.isEmpty ? source : (compact ? state : "\(source) · \(state)")
        return Text("\(prefix) · \(time)")
            .font(.system(size: 11, weight: .medium))
            .monospacedDigit()
            .minimumScaleFactor(0.7)
            .foregroundStyle(state.isEmpty ? ink.opacity(0.69) : amber)
            .accessibilityLabel(Text("\(source) \(failed ? "refresh failed" : state), \(spoken)"))
    }
}
