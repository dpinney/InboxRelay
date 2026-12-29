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
            } catch { reminderStatus = "Choose MailData again to renew access." }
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
        #if !INBOXRELAY_STANDALONE
        if reload { WidgetCenter.shared.reloadTimelines(ofKind: RelayBridge.kind) }
        #endif
    }

    func refresh(_ newToken: String? = nil) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            if let newToken { _ = try await RelayBridge.connect(token: newToken) }
            else { _ = try await RelayBridge.refresh() }
            status = nil
        } catch { status = error.localizedDescription }
        update()
    }

    func disconnect() {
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
        do { try RelayBridge.forgetReminders(sync: share); reminderStatus = nil }
        catch { reminderStatus = error.localizedDescription }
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
            TabView {
                RelayHome(state: state).tabItem { Label("Mail", systemImage: "tray") }
                ArchiveView(controller: archive).tabItem { Label("Archive", systemImage: "archivebox") }
            }
            .padding(10)
            .frame(minWidth: 480, minHeight: 620)
        }
        .defaultSize(width: 525, height: 735)
        MenuBarExtra("InboxRelay", systemImage: "tray.full") {
            RelayMenu(state: state, archive: archive)
        }
        #else
        WindowGroup { RelayHome(state: state) }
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
    @Environment(\.openURL) private var openURL
    @State private var credential = ""
    @State private var replacing = false
    @State private var removing = false
    @State private var pending: String?
    @State private var routeError: String?
    @AppStorage("legacyRoutes") private var legacyRoutes = false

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
                    .disabled(state.busy)
                }
                MailCard(snapshot: state.snapshot, now: Date())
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
                #if !INBOXRELAY_STANDALONE
                Divider()
                links
                #endif
            }
            .padding(20).frame(maxWidth: 540)
        }
        .frame(maxWidth: .infinity)
        .onOpenURL { url in
            // Never pass arbitrary URL components or query strings to Shortcuts.
            guard let route = ["inbox","drafts","remindMe"].first(where: {
                url.absoluteString.lowercased() == "inboxrelay://" + $0.lowercased()
            }) else { return }
            pending = route
            deliver()
        }
        .onChange(of: phase, initial: true) { _, next in
            if next == .active {
                deliver()
                state.update(reload: false)
            }
        }
        #if !INBOXRELAY_STANDALONE
        .onReceive(NotificationCenter.default.publisher(for: NSUbiquitousKeyValueStore.didChangeExternallyNotification)) { _ in
            state.update()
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

    private var reminders: some View {
        VStack(alignment: .leading, spacing: 9) {
            Label("Apple Mail · Remind Me", systemImage: "clock").font(.headline)
            #if os(macOS)
            Text("Read reminder metadata across all local Mail accounts every ten minutes while InboxRelay runs. Select ~/Library/Mail/V…/MailData. macOS may ask for access.")
            HStack {
                Button(state.folder == nil ? "Choose MailData…" : "Change folder…") { state.chooseFolder() }
                if state.reading { ProgressView().controlSize(.small) }
                if state.folder != nil {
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

    private var links: some View {
        VStack(alignment: .leading, spacing: 9) {
            Label("Widget taps", systemImage: "arrow.up.forward.app").font(.headline)
            Text("In Shortcuts, make one Open Mailbox shortcut per button using the exact names below. If a mailbox is missing from the picker, use Open App → Mail for that button.")
            Toggle("Use Mail Counts shortcuts for Inbox and Drafts", isOn: $legacyRoutes)
            HStack {
                ForEach(["inbox","drafts","remindMe"], id: \.self) { route in
                    Button(label(route)) { pending = route; deliver() }
                }
            }.buttonStyle(.bordered)
            Text(legacyRoutes ? "InboxRelay Remind Me" : "InboxRelay Inbox · InboxRelay Drafts · InboxRelay Remind Me")
                .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            if let routeError { Text(routeError).foregroundStyle(.orange) }
        }.font(.subheadline)
    }

    private func label(_ key: String) -> String {
        key == "inbox" ? "Inbox" : key == "drafts" ? "Drafts" : "Remind Me"
    }

    private func deliver() {
        guard phase == .active, let route = pending else { return }
        pending = nil
        routeError = nil
        var link = URLComponents()
        link.scheme = "shortcuts"
        link.host = "run-shortcut"
        var items = [URLQueryItem(name: "name", value: "InboxRelay " + label(route))]
        if legacyRoutes && route != "remindMe" {
            #if os(macOS)
            let shortcut = "Mail Counts Mac"
            #else
            let shortcut = "Mail Counts iPhone"
            #endif
            items = [URLQueryItem(name: "name", value: shortcut),
                     URLQueryItem(name: "input", value: "text"),
                     URLQueryItem(name: "text", value: label(route))]
        }
        link.queryItems = items
        if let url = link.url {
            openURL(url) { success in
                if !success { routeError = "Couldn’t open Shortcuts." }
            }
        }
    }
}
