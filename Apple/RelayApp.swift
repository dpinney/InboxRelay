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
    @Published var snapshot = RelayBridge.snapshot()
    @Published var connected = RelayBridge.connected()
    @Published var busy = false
    @Published var status: String?
    private var refreshPolicy = MailRefreshPolicy()
    #if os(iOS)
    @Published private(set) var checkIn = RelayBridge.archiveCheckIn()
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
        snapshot = RelayBridge.snapshot()
        connected = RelayBridge.connected()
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
        guard !busy, refreshPolicy.shouldRefresh(connected: connected, mailDate: snapshot.mailDate,
                                                activating: activating) else { return }
        await refresh()
    }

    func refresh(_ newToken: String? = nil) async {
        guard !busy, !Task.isCancelled else { return }
        busy = true
        refreshPolicy.recordAttempt()
        defer { busy = false }
        do {
            if let newToken { _ = try await RelayBridge.connect(token: newToken) }
            else { _ = try await RelayBridge.refresh() }
            status = nil
            update()
        } catch {
            if !Task.isCancelled { status = error.localizedDescription }
            // Don't trigger a second fetch from WidgetKit on a network error.
            update(reload: false)
        }
    }

    func disconnect() {
        guard !busy else { return }
        do { try RelayBridge.disconnect(); status = nil }
        catch { status = error.localizedDescription }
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
            } catch { reminderStatus = error.localizedDescription }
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
            state.readReminders()
            Task { await state.refresh() }
        }
        .disabled(state.busy || state.reading)
        Divider()
        if archive.enabled {
            Text(archive.menuSummary)
            Button("Check archive now") { archive.run(manual: true) }.disabled(archive.busy)
            Button("Pause archive") { archive.pause() }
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

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack {
                    Text("InboxRelay").font(.title.bold())
                    Spacer()
                    if state.busy { ProgressView().controlSize(.small) }
                    Button {
                        #if os(macOS)
                        state.readReminders()
                        #endif
                        Task { await state.refresh() }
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
                reminders
                #if os(iOS)
                Divider()
                archiveStatus
                #endif
                Divider()
                Button(action: configure) {
                    Label("Mailbox taps", systemImage: "arrow.up.forward.app")
                }
            }
            .padding(20).frame(maxWidth: 540)
        }
        .frame(maxWidth: .infinity)
        #if os(iOS)
        .refreshable { await state.refresh() }
        #endif
        .task(id: phase) {
            guard phase == .active else { return }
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
        }
    }

    private var fastmail: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Fastmail", systemImage: "envelope").font(.headline)
            if !state.connected || replacing {
                #if INBOXRELAY_STANDALONE
                Text("Use a read-only JMAP token with Email access for this session.")
                    .font(.subheadline).foregroundStyle(.secondary)
                #else
                Text("Use a read-only JMAP token with Email access. It stays in this device’s Keychain.")
                    .font(.subheadline).foregroundStyle(.secondary)
                #endif
                SecureField("Fastmail token", text: $credential)
                    .textFieldStyle(.roundedBorder).privacySensitive()
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                HStack {
                    Button(state.connected ? "Replace" : "Connect") {
                        let token = credential
                        credential = ""
                        Task {
                            await state.refresh(token)
                            if state.status == nil { replacing = false }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(credential.isEmpty || state.busy)
                    if replacing {
                        Button("Cancel") { replacing = false; credential = "" }.disabled(state.busy)
                    }
                    Spacer()
                    Link("API settings", destination: URL(string: "https://app.fastmail.com/settings/security")!)
                }
            } else {
                HStack {
                    Button("Replace token") { replacing = true }
                    Spacer()
                    Button("Disconnect", role: .destructive) { removing = true }
                }.disabled(state.busy)
            }
            if let message = state.status { Text(message).font(.caption).foregroundStyle(.orange) }
        }
    }

    #if os(iOS)
    private var archiveStatus: some View {
        VStack(alignment: .leading, spacing: 7) {
            Label("Mac archive", systemImage: "archivebox").font(.headline)
            if let sample = state.checkIn {
                TimelineView(.everyMinute) { tick in
                    VStack(alignment: .leading, spacing: 5) {
                        if sample.isStale(at: tick.date) {
                            Label("No recent update", systemImage: "clock").foregroundStyle(.orange)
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
            Text("Read reminder metadata across all local Mail accounts every ten minutes while InboxRelay runs. Select ~/Library/Mail/V…/MailData. macOS may ask for access.")
            HStack {
                Button(state.folder == nil ? "Choose MailData…" : "Change folder…") { state.chooseFolder() }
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
            if let message = state.reminderStatus { Text(message).foregroundStyle(.orange) }
            #else
            Text("Enable sharing on one Mac using the same iCloud account. The timestamp shows when that Mac last read Mail.")
            #endif
        }
        .font(.subheadline)
    }
}
