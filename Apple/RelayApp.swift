import Foundation
import SwiftUI
import WidgetKit
#if os(macOS)
import AppKit
#endif

#if os(macOS) && INBOXRELAY_TESTFLIGHT
// Scope each read to one explicitly selected directory. SQLite may also
// need its neighboring WAL and SHM files. Store only local, read-only grants.
struct ReadOnlyFolder: Sendable {
    let url: URL
    let bookmark: Data

    static func grant(_ folder: URL) throws -> Data {
        try folder.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
                                includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    init(bookmark: Data) throws {
        var stale = false
        let folder = try URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope, .withoutUI],
                             relativeTo: nil, bookmarkDataIsStale: &stale)
        guard folder.isFileURL, folder.startAccessingSecurityScopedResource() else {
            throw CocoaError(.fileReadNoPermission)
        }
        defer { folder.stopAccessingSecurityScopedResource() }
        self.url = folder
        self.bookmark = stale ? try Self.grant(folder) : bookmark
    }

    func read<T>(_ body: (URL) throws -> T) throws -> T {
        guard url.startAccessingSecurityScopedResource() else { throw CocoaError(.fileReadNoPermission) }
        defer { url.stopAccessingSecurityScopedResource() }
        return try body(url)
    }
}
#endif

@MainActor
final class RelayState: ObservableObject {
    @Published var snapshot = MailSnapshot(mail: nil, reminder: nil)
    @Published private(set) var setup = MailSetup()
    @Published private(set) var countsFlagged = false
    @Published private(set) var settingsIssue: String?
    @Published var busy = false
    private var refreshPolicy = MailRefreshPolicy()
    #if !INBOXRELAY_STANDALONE
    enum WidgetStatus: Equatable {
        case checking, unavailable, found(Int)
    }
    @Published private(set) var widgets = WidgetStatus.checking
    private var widgetRequest: UUID?

    func checkWidgets() {
        let request = UUID()
        widgetRequest = request
        WidgetCenter.shared.getCurrentConfigurations { [weak self] result in
            let count = try? result.get().filter { $0.kind == RelayBridge.kind }.count
            Task { @MainActor [weak self] in
                guard let self, self.widgetRequest == request else { return }
                self.widgets = count.map(WidgetStatus.found) ?? .unavailable
            }
        }
    }
    #endif
    #if os(iOS)
    @Published private(set) var checkIn: RelayCheckIn?
    #endif
    #if os(macOS)
    #if INBOXRELAY_TESTFLIGHT
    private let mailBookmark = "mailData.bookmark"
    @Published private var mailGrant: ReadOnlyFolder?
    var folder: URL? { mailGrant?.url }
    #else
    @Published var folder = UserDefaults.standard.url(forKey: "selectedMailData")
    #endif
    @Published var share = UserDefaults.standard.bool(forKey: "syncSummary")
    @Published var reading = false
    @Published var reminderStatus: String?
    // A failed bookmark restore or deletion can leave data to clear even
    // when there is no readable folder or visible count.
    @Published private var reminderCleanupPending = false
    var canStopReading: Bool {
        folder != nil || share || snapshot.reminderCount != nil || reminderCleanupPending
    }
    private var timer: Timer?
    #endif

    init() {
        RelayBridge.synchronize()
        update(reload: false)
        #if os(macOS)
        #if INBOXRELAY_TESTFLIGHT
        if let data = UserDefaults.standard.data(forKey: mailBookmark) {
            do {
                let grant = try ReadOnlyFolder(bookmark: data)
                guard grant.url.lastPathComponent == "MailData" else { throw MailIndexError.unavailable }
                mailGrant = grant
                UserDefaults.standard.set(grant.bookmark, forKey: mailBookmark)
            } catch {
                reminderCleanupPending = true
                reminderStatus = "Choose MailData again to renew access or use Stop and clear."
            }
        }
        #endif
        // The reader belongs to the host, never the extension.
        timer = Timer.scheduledTimer(withTimeInterval: 600, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.readReminders() }
        }
        readReminders()
        #endif
    }

    func update(reload: Bool = true) {
        let reading = RelayBridge.inspect()
        snapshot = reading.snapshot
        setup.inspect(mailDate: snapshot.mailDate, saved: reading.saved.get)
        countsFlagged = reading.countFlagged
        #if os(iOS)
        checkIn = RelayBridge.archiveCheckIn()
        #endif
        #if !INBOXRELAY_STANDALONE
        if reload { WidgetCenter.shared.reloadTimelines(ofKind: RelayBridge.kind) }
        #endif
    }

    func refreshIfNeeded(activating: Bool) async {
        // First pick up any newer widget sample and iCloud changes.
        update(reload: false)
        guard refreshPolicy.due(connected: setup.connected, mailDate: snapshot.mailDate,
                                activating: activating, busy: busy) else { return }
        await refresh()
    }

    func changeFlagged(_ enabled: Bool) {
        guard setup.connected, !busy, countsFlagged != enabled else { return }
        do {
            try RelayBridge.setFlaggedEnabled(enabled)
            settingsIssue = nil
            update(reload: !enabled)
            if enabled { Task { await refresh() } }
        } catch {
            settingsIssue = "Couldn’t change the flagged count. Unlock this device and try again."
            update(reload: false)
        }
    }

    func clearTokenIssue() { setup.clearTokenIssue() }

    func checkNow() async {
        #if !INBOXRELAY_STANDALONE
        checkWidgets()
        #endif
        #if os(macOS)
        readReminders()
        #endif
        update(reload: false)
        if setup.connected { await refresh() }
    }

    @discardableResult
    func refresh(_ newToken: String? = nil) async -> Bool {
        guard !busy, !Task.isCancelled else { return false }
        if newToken != nil {
            // Recheck the vault immediately before starting a credential test.
            update(reload: false)
            guard setup.canEnterToken else { return false }
        }
        busy = true
        refreshPolicy.recordAttempt()
        defer { busy = false }
        do {
            if let newToken { try await RelayBridge.connect(token: newToken) }
            else { try await RelayBridge.refresh() }
            setup.succeeded(connectedNewToken: newToken != nil)
            if newToken != nil { settingsIssue = nil }
            update(reload: false)
            #if !INBOXRELAY_STANDALONE
            if setup.connected { WidgetCenter.shared.reloadTimelines(ofKind: RelayBridge.kind) }
            #endif
            return setup.connected
        } catch {
            // Don't trigger a second fetch from WidgetKit on a network error.
            update(reload: false)
            if Task.isCancelled { refreshPolicy.cancelled() }
            else { setup.failed(error, testingToken: newToken != nil) }
            return false
        }
    }

    func disconnect() {
        guard !busy else { return }
        do { try RelayBridge.disconnect(); setup = MailSetup(); settingsIssue = nil }
        catch { settingsIssue = "Couldn’t finish disconnecting. Unlock this device and try again." }
        update()
    }

    #if os(macOS)
    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        #if INBOXRELAY_TESTFLIGHT
        panel.message = "Press ⇧⌘G and enter ~/Library/Mail, then choose the active version’s MailData folder."
        #else
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Mail")
        panel.message = "Choose the MailData folder inside the current version of your Mail library."
        #endif
        panel.prompt = "Use MailData"
        guard panel.runModal() == .OK, let chosen = panel.url else { return }
        #if INBOXRELAY_TESTFLIGHT
        defer { chosen.stopAccessingSecurityScopedResource() }
        #endif
        guard chosen.lastPathComponent == "MailData" else {
            reminderStatus = "Choose the folder named MailData."
            return
        }
        #if INBOXRELAY_TESTFLIGHT
        guard let grant = try? ReadOnlyFolder(bookmark: ReadOnlyFolder.grant(chosen)) else {
            reminderStatus = "macOS couldn’t grant read access to MailData. Choose the folder again."
            return
        }
        #endif
        if chosen != folder {
            do { try RelayBridge.forgetReminders(sync: share) }
            catch { reminderStatus = error.localizedDescription; return }
        }
        reminderCleanupPending = false
        #if INBOXRELAY_TESTFLIGHT
        mailGrant = grant
        UserDefaults.standard.set(grant.bookmark, forKey: mailBookmark)
        #else
        folder = chosen
        UserDefaults.standard.set(chosen, forKey: "selectedMailData")
        #endif
        update()
        readReminders()
    }

    func changeSharing(_ value: Bool) {
        guard !reading else { return }
        if !value {
            // Withdraw the previously shared copy; refresh local data below.
            RelayBridge.stopSharing()
        }
        share = value
        UserDefaults.standard.set(value, forKey: "syncSummary")
        readReminders()
    }

    func stopReading() {
        #if INBOXRELAY_TESTFLIGHT
        mailGrant = nil
        UserDefaults.standard.removeObject(forKey: mailBookmark)
        #else
        folder = nil
        UserDefaults.standard.removeObject(forKey: "selectedMailData")
        #endif
        UserDefaults.standard.removeObject(forKey: "syncSummary")
        do {
            try RelayBridge.forgetReminders(sync: share)
            reminderCleanupPending = false
            reminderStatus = nil
        } catch {
            reminderCleanupPending = true
            reminderStatus = error.localizedDescription
        }
        share = false
        update()
    }

    func readReminders() {
        guard let selected = folder, !reading else { return }
        reading = true
        Task {
            defer { reading = false }
            do {
                #if INBOXRELAY_TESTFLIGHT
                guard let grant = mailGrant else { return }
                let result = try await Task.detached(priority: .utility) {
                    try grant.read { try MailIndexReader.read(mailData: $0) }
                }.value
                #else
                let result = try await Task.detached(priority: .utility) {
                    try MailIndexReader.read(mailData: selected)
                }.value
                #endif
                guard selected == folder else { return }
                guard result.count > 0 || !result.partial else {
                    throw MailIndexError.missingReminderMetadata
                }
                let value = ReminderSummary(count: result.count, asOf: Date(), partial: result.partial)
                try RelayBridge.publish(value, sync: share)
                reminderStatus = result.partial ? "Some reminder records could not be verified." : nil
                update()
            } catch {
                guard selected == folder else { return }
                if let problem = error as? MailIndexError {
                    switch problem {
                    case .unavailable:
                        reminderStatus = "Can’t read MailData. Choose the active folder again and allow macOS access."
                    case .missingReminderMetadata:
                        reminderStatus = "No reminder data found. Confirm the active MailData folder and check again after Mail syncs."
                    default:
                        reminderStatus = problem.localizedDescription
                    }
                } else if let failure = error as? MailFailure {
                    reminderStatus = failure.message
                } else {
                    reminderStatus = "Couldn’t finish reading MailData. Choose the folder again to renew access."
                }
            }
        }
    }
    #endif
}

@main
@MainActor
struct RelayApp: App {
    @StateObject private var state = RelayState()
    #if os(macOS)
    @StateObject private var archive = ArchiveController()
    #endif

    var body: some Scene {
        #if os(macOS)
        Window("InboxRelay", id: "main") {
            MailboxHost { select, configure in
                TabView {
                    RelayHome(state: state, select: select, configure: configure)
                        .tabItem { Label("Mail", systemImage: "tray") }
                    ArchiveView(controller: archive).tabItem { Label("Archive", systemImage: "archivebox") }
                }
                .padding(10)
                .frame(minWidth: 480, minHeight: 620)
            }
        }
        .defaultSize(width: 525, height: 735)
        MenuBarExtra("InboxRelay", systemImage: "tray.full") {
            RelayMenu(state: state, archive: archive)
        }
        #else
        WindowGroup {
            MailboxHost { select, configure in
                RelayHome(state: state, select: select, configure: configure)
            }
        }
        #endif
    }
}

#if os(macOS)
@MainActor
private struct RelayMenu: View {
    @ObservedObject var state: RelayState
    @ObservedObject var archive: ArchiveController
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Button("Open InboxRelay") {
            openWindow(id: "main")
            NSApplication.shared.activate(ignoringOtherApps: true)
        }
        Button("Refresh counts") {
            Task { await state.checkNow() }
        }
        .disabled(state.busy || state.reading)
        Divider()
        if archive.enabled {
            Text(archive.menuSummary)
            Button("Check archive now") { archive.run(manual: true) }.disabled(archive.busy)
            Button("Pause archive") { archive.pause() }
            Divider()
        } else if archive.safetyNotice != nil {
            Text(archive.settingsUnavailable ? "Archive settings unavailable" : "Archive pause needs attention")
            if !archive.settingsUnavailable {
                Button("Save archive pause again") { archive.retrySettings() }.disabled(archive.busy)
            }
            Divider()
        }
        Button("Quit InboxRelay") { NSApplication.shared.terminate(nil) }
    }
}
#endif

@MainActor
private struct RelayHome: View {
    @ObservedObject var state: RelayState
    @Environment(\.scenePhase) private var phase
    let select: (MailboxRoute) -> Void
    let configure: () -> Void
    @State private var credential = ""
    @State private var replacing = false
    @State private var removing = false
    @AppStorage("mailboxMode.v2") private var savedMode = ""
    @AppStorage("mailboxShortcutReady.v1") private var installed = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack {
                    Text("InboxRelay").font(.title.bold())
                    Spacer()
                    if state.busy { ProgressView().controlSize(.small) }
                    Button {
                        Task { await state.checkNow() }
                    } label: { Label("Refresh", systemImage: "arrow.clockwise").labelStyle(.iconOnly) }
                    .keyboardShortcut("r", modifiers: .command)
                    .disabled(state.busy)
                }
                TimelineView(.everyMinute) { tick in
                    MailCard(snapshot: state.snapshot, now: tick.date, onSelect: select)
                }
                    .frame(height: 165)
                    .overlay(RoundedRectangle(cornerRadius: 22).stroke(.secondary.opacity(0.16)))
                #if INBOXRELAY_STANDALONE
                Label("Standalone Mac build", systemImage: "macwindow").font(.headline)
                Text("Counts are available here. The widget and iCloud sync require the Apple-provisioned build. Quitting clears both Fastmail tokens and stops archiving.")
                    .font(.callout).foregroundStyle(.secondary)
                #endif
                fastmail
                Divider()
                mailboxSetup
                #if !INBOXRELAY_STANDALONE
                Divider()
                widgetSetup
                #endif
                Divider()
                reminders
                #if os(iOS)
                Divider()
                archiveStatus
                #endif
            }
            .padding(20).frame(maxWidth: 540)
        }
        .frame(maxWidth: .infinity)
        #if os(iOS)
        .refreshable { await state.checkNow() }
        #endif
        .task(id: phase) {
            guard phase == .active else { return }
            #if !INBOXRELAY_STANDALONE
            state.checkWidgets()
            #endif
            if replacing || removing { state.update(reload: false) }
            var activating = true
            while !Task.isCancelled {
                if !replacing && !removing {
                    await state.refreshIfNeeded(activating: activating)
                }
                activating = false
                do { try await Task.sleep(for: .seconds(60)) }
                catch { return }
            }
        }
        #if !INBOXRELAY_STANDALONE
        .onReceive(NotificationCenter.default.publisher(for: NSUbiquitousKeyValueStore.didChangeExternallyNotification)) { _ in
            let prior = state.snapshot
            state.update(reload: false)
            if state.snapshot != prior { WidgetCenter.shared.reloadTimelines(ofKind: RelayBridge.kind) }
        }
        #endif
        .alert("Remove Fastmail from this device?", isPresented: $removing) {
            Button("Cancel", role: .cancel) {}
            Button("Disconnect", role: .destructive) { state.disconnect(); credential = "" }
        } message: {
            Text("This removes the token and cached mail counts here. The Mac archive uses a separate connection.")
        }
    }

    private var fastmail: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(state.setup.connected || !state.setup.canEnterToken ? "Fastmail" : "Connect Fastmail",
                  systemImage: "envelope").font(.headline)
            if case .unavailable(let issue) = state.setup.access {
                warning(issue.rawValue)
                Button("Check again") { Task { await state.checkNow() } }.disabled(state.busy)
                if issue == .unreadable {
                    Button("Remove unreadable connection…", role: .destructive) { removing = true }
                        .disabled(state.busy)
                }
            } else if !state.setup.connected || replacing {
                tokenForm
            } else {
                connectionDetails
            }
            if let message = state.settingsIssue {
                warning(message)
                if state.setup.access == .absent {
                    Button("Retry clearing cached counts") { state.disconnect() }.disabled(state.busy)
                }
            }
        }
        .font(.subheadline)
    }

    private var tokenForm: some View {
        VStack(alignment: .leading, spacing: 10) {
            Link(destination: URL(string: "https://app.fastmail.com/settings/security")!) {
                Label("Open Fastmail settings", systemImage: "arrow.up.right.square")
            }
            Text("Choose Manage API tokens → New API token. Select JMAP, Read-only access and Email. Paste the generated token below.")
            if replacing && state.countsFlagged {
                Text("After replacing the token, turn on flagged counts again if needed.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            SecureField("Fastmail token", text: $credential)
                .textFieldStyle(.roundedBorder)
                .privacySensitive()
                .autocorrectionDisabled()
                .disabled(state.busy)
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .submitLabel(.go)
                #endif
                .onSubmit { connect() }
            HStack {
                Button(state.setup.connected ? "Verify and replace" : "Verify and connect") { connect() }
                    .buttonStyle(.borderedProminent)
                    .disabled(!canConnect)
                if replacing {
                    Button("Cancel") {
                        state.clearTokenIssue()
                        replacing = false
                        credential = ""
                    }.disabled(state.busy)
                }
            }
            if let issue = state.setup.tokenIssue { warning(issue.rawValue) }
            #if INBOXRELAY_STANDALONE
            Text("InboxRelay requests counts only. Quitting clears this token.")
                .font(.caption).foregroundStyle(.secondary)
            #else
            Text("InboxRelay requests counts only. It checks the token before saving it in this device’s Keychain.")
                .font(.caption).foregroundStyle(.secondary)
            #endif
        }
    }

    private var canConnect: Bool {
        !state.busy && state.setup.canEnterToken && !credential.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func connect() {
        guard canConnect else { return }
        let token = credential
        credential = ""
        Task {
            if await state.refresh(token) { replacing = false }
        }
    }

    private var connectionDetails: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let issue = state.setup.connectionIssue { warning(issue.rawValue) }
            if let stamp = state.snapshot.mailDate {
                TimelineView(.everyMinute) { tick in
                    let stale = tick.date.timeIntervalSince(stamp) >= 3600 || stamp.timeIntervalSince(tick.date) > 60
                    let healthy = !stale && state.setup.connectionIssue == nil
                    Label("Last successful check \(stamp.formatted(date: .abbreviated, time: .shortened))",
                          systemImage: healthy ? "checkmark.circle" : "clock")
                        .foregroundStyle(healthy ? Color.secondary : Color.orange)
                }
            } else if !state.busy && state.setup.connectionIssue == nil {
                Text("Token saved. Check the connection to load counts.").foregroundStyle(.secondary)
            }
            Button("Check connection") { Task { await state.checkNow() } }
                .disabled(state.busy)
            Toggle("Count flagged messages", isOn: Binding(
                get: { state.countsFlagged }, set: { state.changeFlagged($0) }
            )).disabled(state.busy)
            Text("Adds one count-only request across Fastmail on this device.")
                .font(.caption).foregroundStyle(.secondary)
            if state.countsFlagged && state.snapshot.flagged == nil && !state.busy && state.setup.connectionIssue == nil {
                warning("Flagged count unavailable. Check the connection again.")
            }
            DisclosureGroup("Manage connection") {
                HStack {
                    Button("Replace token") { state.clearTokenIssue(); replacing = true }
                    Spacer()
                    Button("Disconnect", role: .destructive) { removing = true }
                }.padding(.vertical, 6).disabled(state.busy)
            }
        }
    }

    private func warning(_ message: String) -> some View {
        Label {
            Text(message).font(.subheadline)
        } icon: {
            Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
        }
    }

    private var mailboxSetup: some View {
        Button(action: configure) {
            HStack {
                VStack(alignment: .leading, spacing: 5) {
                    Label("Mailbox taps", systemImage: "arrow.up.forward.app").font(.headline)
                    Text(MailboxMode.current(savedMode).setupHint(installed: installed))
                        .font(.subheadline).foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading)
                }
                Spacer()
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
            }.contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    #if !INBOXRELAY_STANDALONE
    private var widgetSetup: some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 8) {
                #if os(macOS)
                Text("Control-click the desktop, choose Edit Widgets and search for InboxRelay.")
                #else
                Text("Touch and hold the Home Screen, choose Edit → Add Widget and search for InboxRelay.")
                #endif
                Text("Choose a size. Use Edit Widget to change the featured count.")
                Button("Check for widgets") { state.checkWidgets() }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 8).font(.subheadline)
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                Label("Widgets", systemImage: "square.grid.2x2").font(.headline)
                Group {
                    switch state.widgets {
                    case .checking: Text("Checking this device…")
                    case .unavailable: Text("Couldn’t check widgets. Try again.")
                    case .found(0): Text("How to add a widget")
                    case .found(1): Text("1 widget on this device")
                    case .found(let count): Text("\(count) widgets on this device")
                    }
                }
                .font(.subheadline).foregroundStyle(.secondary)
            }
        }
    }
    #endif

    #if os(iOS)
    private var archiveStatus: some View {
        VStack(alignment: .leading, spacing: 7) {
            Label("Mac archive", systemImage: "archivebox").font(.headline)
            if let sample = state.checkIn {
                TimelineView(.everyMinute) { tick in
                    VStack(alignment: .leading, spacing: 5) {
                        if sample.isStale(at: tick.date) && sample.state != .paused {
                            warning("No recent update. Check that your Mac is awake and running InboxRelay. iCloud can take time to sync.")
                        }
                        Text(checkInLabel(sample.state))
                        Text(sample.asOf, format: .dateTime.month().day().hour().minute())
                            .foregroundStyle(.secondary)
                    }
                }
                .privacySensitive()
            } else {
                Text("To see the last check here, turn on Share archive status with iPhone in the Mac app’s Archive tab.")
                    .foregroundStyle(.secondary)
            }
        }
        .font(.subheadline)
    }

    private func checkInLabel(_ state: RelayCheckIn.State) -> String {
        switch state {
        case .checked: return "Last check completed"
        case .catchingUp: return "Catching up at last check"
        case .needsAttention: return "Check the Archive tab on your Mac"
        case .paused: return "Paused on the Mac at last update"
        }
    }
    #endif

    private var reminders: some View {
        VStack(alignment: .leading, spacing: 9) {
            Label("Apple Mail · Remind Me", systemImage: "clock").font(.headline)
            #if os(macOS)
            if state.folder == nil {
                Text("Optional. Choose ~/Library/Mail/V…/MailData to read reminder counts across your Mail accounts. Allow access if macOS asks.")
            } else {
                Text("InboxRelay checks local reminder metadata every ten minutes while running.")
                    .foregroundStyle(.secondary)
            }
            HStack {
                Button(state.folder == nil ? "Choose MailData…" : "Change folder…") { state.chooseFolder() }
                if state.folder != nil {
                    Button("Check now") { state.readReminders() }
                }
                if state.reading { ProgressView().controlSize(.small) }
                if state.canStopReading {
                    Spacer()
                    Button("Stop and clear", role: .destructive) { state.stopReading() }
                }
            }.disabled(state.reading)
            #if !INBOXRELAY_STANDALONE
            if state.folder != nil {
                Toggle("Share count, time and completeness through iCloud",
                       isOn: Binding(get: { state.share }, set: { state.changeSharing($0) }))
                    .disabled(state.reading)
            }
            #endif
            if let message = state.reminderStatus { warning(message) }
            #else
            if let stamp = state.snapshot.reminderDate {
                TimelineView(.everyMinute) { tick in
                    VStack(alignment: .leading, spacing: 5) {
                        Text("Last Mac reading \(stamp.formatted(date: .abbreviated, time: .shortened))")
                            .foregroundStyle(.secondary)
                        if tick.date.timeIntervalSince(stamp) >= 3600 {
                            warning("Open InboxRelay on your Mac and check MailData access and iCloud sharing.")
                        } else if state.snapshot.reminderPartial {
                            warning("Some reminders couldn’t be verified. Compare the count with Mail on your Mac.")
                        }
                    }
                }
            } else {
                Text("Optional. On one Mac using this iCloud account, choose MailData in InboxRelay and turn on Share count.")
                    .foregroundStyle(.secondary)
            }
            #endif
        }
        .font(.subheadline)
    }
}
