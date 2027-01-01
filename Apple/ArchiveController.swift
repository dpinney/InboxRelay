#if os(macOS)
import AppKit
import ArchiveEngine
import ArchiveFastmail
import ArchiveLedger
import Combine
import Contacts
import Foundation
import RelaySources
import ServiceManagement
import SwiftUI

extension ArchiveKind {
    var name: String {
        switch self {
        case .message: return "Messages"
        case .call: return "Calls"
        case .voicemail: return "Voicemail"
        }
    }

    var path: String {
        switch self {
        case .message: return "Library/Messages/chat.db"
        case .call: return "Library/Application Support/CallHistoryDB/CallHistory.storedata"
        case .voicemail:
            return "Library/Group Containers/group.com.apple.FaceTime/com.apple.facetimemessagestored/Data Store/FaceTimeMessageStore-local.sqlitedb"
        }
    }

    #if INBOXRELAY_TESTFLIGHT
    var directory: String { (path as NSString).deletingLastPathComponent }
    var filename: String { (path as NSString).lastPathComponent }
    var bookmarkKey: String { "archive.folder." + rawValue }
    #endif
}

@MainActor
final class ArchiveController: ObservableObject {
    // Saving the approved plan alongside the credential keeps launch-time
    // arguments and user defaults from switching on the writer or changing inputs.
    private struct Writer: Codable {
        let token: String
        let account: String
        let username: String
        var plan: ArchivePlan?
        var enabled: Bool
        // Older writers have no preference. A different destination must opt in again.
        var contactNames: Bool?
        var shareStatus: Bool?
    }

    private static let key = "archive.writer"
    #if INBOXRELAY_TESTFLIGHT
    private var folders: [ArchiveKind: ReadOnlyFolder] = [:]
    private var worker: ArchiveWorker {
        ArchiveWorker { [folders] kind, file, since, cursor, limit in
            // A changed bookmark must never redirect an approved archive.
            guard let folder = folders[kind],
                  folder.url.appendingPathComponent(kind.filename).path == file.path
            else { throw CocoaError(.fileReadNoPermission) }
            return try folder.read { _ in
                try HistoryReader.scan(kind: kind, database: file, since: since, after: cursor, limit: limit)
            }
        }
    }
    #else
    private let worker = ArchiveWorker { try HistoryReader.scan(kind: $0, database: $1, since: $2, after: $3, limit: $4) }
    #endif
    private static var root: URL {
        URL.applicationSupportDirectory.appending(path: "InboxRelay/Archive", directoryHint: .isDirectory)
    }

    @Published private var writer: Writer?
    @Published private(set) var contactAccess = CNContactStore.authorizationStatus(for: .contacts)
    @Published private(set) var requestingContacts = false
    var contactNamesEnabled: Bool { writer?.contactNames == true && contactAccess == .authorized }
    @Published private(set) var inputs: [ArchiveKind: URL] = [:]
    @Published private(set) var report: ArchiveReport?
    @Published private(set) var preview: ArchiveReport?
    @Published private(set) var since: Date?
    @Published private(set) var lastRun: Date?
    @Published private(set) var scannedFrom: Date?
    @Published private(set) var verification: ArchiveVerification?
    @Published private(set) var schedule = ArchiveScanPolicy()
    @Published private(set) var verifying = false
    @Published private(set) var note: String?
    @Published private(set) var busy = false
    @Published private(set) var login = SMAppService.mainApp.status == .enabled
    private var work: Task<Void, Never>?
    private var timer: Timer?
    private var wakeObserver: AnyCancellable?

    var username: String? { writer?.username }
    var enabled: Bool { writer?.enabled == true }
    var ready: Bool { preview?.complete == true && writer != nil && !busy && !enabled }
    var menuSummary: String {
        if verifying { return "Verifying recent copies…" }
        if busy { return "Checking archive…" }
        if verification?.missing.isEmpty == false || report?.needsAttention == true ||
            !schedule.skippedOnFullPass.isEmpty { return "Archive needs attention" }
        if report?.sources.values.contains(where: { $0.limited }) == true { return "Catching up…" }
        if note != nil || report == nil { return "Archive needs attention" }
        return "Archived · \(report?.totals?.archived ?? 0) copies"
    }

    init() {
        do {
            writer = try SharedVault.read(Writer.self, Self.key)
            if let plan = writer?.plan { inputs = plan.inputs; since = plan.since }
            #if INBOXRELAY_TESTFLIGHT
            for (kind, file) in inputs {
                guard let data = UserDefaults.standard.data(forKey: kind.bookmarkKey),
                      let grant = try? ReadOnlyFolder(bookmark: data),
                      grant.url.appendingPathComponent(kind.filename).path == file.path else {
                    writer?.enabled = false
                    note = "Choose the history folders again to renew access, then preview and restart."
                    continue
                }
                folders[kind] = grant
                UserDefaults.standard.set(grant.bookmark, forKey: kind.bookmarkKey)
            }
            #endif
        } catch { note = "Unable to read archive settings. Unlock Keychain and relaunch." }
        timer = Timer.scheduledTimer(withTimeInterval: 120, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.run() }
        }
        wakeObserver = NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
            .sink { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.enabled else { return }
                    self.schedule.didWake(at: Date())
                    self.run()
                }
            }
        run()
    }

    func setLogin(_ enable: Bool) {
        do {
            if enable { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
            if SMAppService.mainApp.status == .requiresApproval {
                SMAppService.openSystemSettingsLoginItems()
            }
        } catch { note = "Check InboxRelay under System Settings → Login Items." }
        login = SMAppService.mainApp.status == .enabled
    }

    func refreshContactAccess() {
        contactAccess = CNContactStore.authorizationStatus(for: .contacts)
    }

    func setContactNames(_ enable: Bool) {
        guard let account = writer?.account, !requestingContacts else { return }
        requestingContacts = true
        Task {
            defer { requestingContacts = false }
            refreshContactAccess()
            if enable && contactAccess == .notDetermined {
                _ = try? await CNContactStore().requestAccess(for: .contacts)
                refreshContactAccess()
            }
            guard var next = writer, next.account == account,
                  !enable || contactAccess == .authorized else { return }
            next.contactNames = enable
            do {
                try SharedVault.write(next, Self.key)
                writer = next
            } catch { note = "Could not save the contact name preference. Check Keychain." }
        }
    }

    #if !INBOXRELAY_STANDALONE
    var sharingStatus: Bool { writer?.shareStatus == true }

    func changeStatusSharing(_ enabled: Bool) {
        guard !busy, var next = writer, enabled != sharingStatus else { return }
        next.shareStatus = enabled
        do {
            try SharedVault.write(next, Self.key)
            writer = next
            if !enabled { RelayBridge.shareCheckIn(nil) }
            else if next.enabled { run() }
            else { publish(.paused) }
        } catch { note = "Could not save the archive sharing preference. Check Keychain." }
    }
    #endif

    private func publish(_ state: RelayCheckIn.State) {
        #if !INBOXRELAY_STANDALONE
        guard sharingStatus else { return }
        RelayBridge.shareCheckIn(RelayCheckIn(state: state, asOf: Date()))
        #endif
    }

    func choose(_ kind: ArchiveKind) {
        guard !enabled, !busy else { return }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.prompt = "Use for preview"
        #if INBOXRELAY_TESTFLIGHT
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.message = "Press ⇧⌘G and choose ~/\(kind.directory) to read \(kind.filename) and its SQLite files."
        guard panel.runModal() == .OK, let directory = panel.url else { return }
        defer { directory.stopAccessingSecurityScopedResource() }
        let file = directory.appendingPathComponent(kind.filename)
        guard FileManager.default.isReadableFile(atPath: file.path),
              let grant = try? ReadOnlyFolder(bookmark: ReadOnlyFolder.grant(directory)) else {
            note = "Can’t read \(kind.filename). Check the selected folder and its macOS privacy permissions."
            return
        }
        folders[kind] = grant
        #else
        let target = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(kind.path)
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.directoryURL = target.deletingLastPathComponent()
        panel.message = "Choose \(target.lastPathComponent). Allow access to \(kind.name) if macOS asks."
        guard panel.runModal() == .OK, let file = panel.url else { return }
        #endif
        change(kind, file)
    }

    func change(_ kind: ArchiveKind, _ file: URL?) {
        guard !enabled, !busy else { return }
        inputs[kind] = file
        #if INBOXRELAY_TESTFLIGHT
        if file == nil { folders[kind] = nil }
        #endif
        // A newly added source never inherits a historical start time.
        since = writer?.plan?.inputs == inputs ? writer?.plan?.since : nil
        preview = nil
        note = nil
    }

    func changeStart(_ time: Date?) {
        guard !enabled, !busy else { return }
        since = time
        preview = nil
        note = nil
    }

    private func perform(clearNote: Bool = true, _ operation: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        if clearNote { note = nil }
        work = Task {
            defer { busy = false; work = nil }
            do { try await operation() }
            catch is CancellationError {}
            catch let error as FastmailArchive.Failure { if !Task.isCancelled { note = error.localizedDescription } }
            catch ArchiveWorker.Failure.wrongAccount { note = "Fastmail account changed. Pause and reconnect." }
            catch let error as MailFailure { note = error.localizedDescription }
            catch { if !Task.isCancelled { note = "Check the archive folder and make sure only one Mac copy is running." } }
        }
    }

    private func resetHistory() {
        report = nil
        verification = nil
        lastRun = nil
        scannedFrom = nil
        schedule = ArchiveScanPolicy()
    }

    func connect(_ token: String) {
        guard !enabled else { return }
        perform { [self] in
            let destination = try await FastmailArchive.connect(token: token)
            try Task.checkCancellation()
            let sameAccount = destination.accountID == writer?.account
            let next = Writer(token: token, account: destination.accountID, username: destination.username,
                              plan: sameAccount ? writer?.plan : nil, enabled: false,
                              contactNames: sameAccount ? writer?.contactNames : nil,
                              shareStatus: sameAccount ? writer?.shareStatus : nil)
            try SharedVault.write(next, Self.key)
            #if !INBOXRELAY_STANDALONE
            if sharingStatus && !sameAccount { RelayBridge.shareCheckIn(nil) }
            #endif
            if writer != nil && !sameAccount { since = nil; preview = nil; resetHistory() }
            writer = next
        }
    }

    func disconnect() {
        guard !busy, !enabled else { return }
        do {
            try SharedVault.remove(Self.key)
            #if !INBOXRELAY_STANDALONE
            if sharingStatus { RelayBridge.shareCheckIn(nil) }
            #endif
            #if INBOXRELAY_TESTFLIGHT
            folders.removeAll()
            for kind in ArchiveKind.allCases { UserDefaults.standard.removeObject(forKey: kind.bookmarkKey) }
            #endif
            writer = nil
            inputs = [:]
            since = nil
            preview = nil
            resetHistory()
            note = nil
        } catch { note = "Could not remove the archive credential. Check Keychain." }
    }

    func check() {
        guard !enabled, !busy, !inputs.isEmpty else { return }
        preview = nil
        let plan = ArchivePlan(inputs: inputs, since: since ?? Date().addingTimeInterval(-86_400))
        perform { [self] in
            let result = try await worker.preview(plan)
            preview = result
            if !result.complete { note = "For unavailable sources, check the file and macOS privacy permissions, or remove that source." }
        }
    }

    func start() {
        guard ready, var next = writer else { return }
        let plan = ArchivePlan(inputs: inputs, since: since ?? Date())
        next.plan = plan
        next.enabled = true
        do {
            try SharedVault.write(next, Self.key)
            #if INBOXRELAY_TESTFLIGHT
            for kind in ArchiveKind.allCases {
                UserDefaults.standard.set(folders[kind]?.bookmark, forKey: kind.bookmarkKey)
            }
            #endif
            writer = next
            since = plan.since
            preview = nil
            resetHistory()
            run()
        } catch { note = "Could not save these archive settings to Keychain." }
    }

    func pause() {
        guard var next = writer, next.enabled else { return }
        work?.cancel()
        next.enabled = false
        writer = next
        preview = nil
        do {
            try SharedVault.write(next, Self.key)
            note = "Paused. A copy already in flight can still finish."
            publish(.paused)
        } catch {
            note = "Paused for this session only. Revoke the token or disconnect before quitting."
            publish(.needsAttention)
        }
    }

    func run(manual: Bool = false) {
        guard !busy, let writer, writer.enabled, let plan = writer.plan else { return }
        let began = Date()
        let selected = schedule.begin(plan, at: began, manual: manual)
        perform { [self] in
            // A failure before the first database read must supersede a
            // previous good check. Never overwrite a pause after cancellation.
            var check: RelayCheckIn.State = .needsAttention
            defer {
                if enabled && !Task.isCancelled {
                    let warning = verification?.missing.isEmpty == false || !schedule.skippedOnFullPass.isEmpty
                    publish(warning ? .needsAttention : check)
                }
            }
            let destination = try await FastmailArchive.connect(token: writer.token,
                                                                includeContactNames: writer.contactNames == true)
            try Task.checkCancellation()
            let result = try await worker.run(selected, root: Self.root, expectedAccount: writer.account,
                                              destination: destination)
            try Task.checkCancellation()
            report = result
            lastRun = Date()
            scannedFrom = selected.since
            schedule.finish(result, began: began, full: selected.since == plan.since)
            if result.destinationFailed {
                note = "Fastmail didn’t confirm this batch. Check the write token and connection. The next check retries safe items."
            } else if result.sources.values.contains(where: { $0.unavailable }) {
                note = "A source could not be read. Check its macOS privacy permission and file selection."
            } else if !result.review.isEmpty {
                note = "Review unconfirmed copies. A failed or interrupted import needs verification before retrying."
            } else if result.sources.values.contains(where: { $0.limited }) {
                check = result.needsAttention ? .needsAttention : .catchingUp
                note = "Catching up. The next batch runs automatically."
            } else if let queued = result.totals?.queued, queued > 0 {
                note = "\(queued) still queued. Check source availability and the selected date range."
            } else if result.sources.values.contains(where: { $0.skipped > 0 }) || !schedule.skippedOnFullPass.isEmpty {
                note = "Some records could not be read. Check the selected sources."
            } else if result.complete {
                check = .checked
            }
        }
    }

    func verifyRecent() {
        guard !busy, let writer, writer.enabled, let plan = writer.plan else { return }
        verifying = true
        perform(clearNote: false) { [self] in
            defer { verifying = false }
            try Task.checkCancellation()
            let destination = try await FastmailArchive.connect(token: writer.token)
            try Task.checkCancellation()
            let result = try await ArchiveVerification.verify(plan, root: Self.root,
                                                              expectedAccount: writer.account,
                                                              destination: destination)
            try Task.checkCancellation()
            verification = result
            // A successful sample is not a successful archive pass. Never
            // advance the normal scan timestamp or clear a scan failure here.
            if !result.missing.isEmpty { publish(.needsAttention) }
        }
    }

    func dismissVerification() {
        guard !busy else { return }
        verification = nil
    }

    func retry(_ event: ArchiveEvent) {
        guard let writer, writer.enabled, !busy, report?.review.contains(event) == true else { return }
        perform { [self] in
            try await ArchiveWorker.retryAfterReview(event, root: Self.root, account: writer.account)
            schedule = ArchiveScanPolicy()
            note = "Queued for the next check. The original must still be available."
        }
    }
}
#endif
