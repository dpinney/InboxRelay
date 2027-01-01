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
        // Absent until the first explicit Start in this version.
        var approval: UUID?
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

    private static func stop(for writer: Writer) -> ArchiveStop {
        #if INBOXRELAY_TESTFLIGHT
        let edition = "testflight"
        #elseif INBOXRELAY_STANDALONE
        let edition = "standalone"
        #else
        let edition = "development"
        #endif
        return ArchiveStop(root: root, edition: edition, account: writer.account, approval: writer.approval)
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
    @Published private(set) var settingsUnavailable = false
    @Published private(set) var replacing = false
    @Published private var pauseFailure: ArchiveStop.Failure?
    private var work: Task<Void, Never>?
    private var timer: Timer?
    private var wakeObserver: AnyCancellable?
    private var checkAfterWake = false

    var username: String? { writer?.username }
    var enabled: Bool { writer?.enabled == true }
    var ready: Bool {
        preview?.complete == true && writer != nil && !busy && !enabled && !replacing && !settingsUnavailable
    }
    // Separate from transient notes so another check cannot hide a failed pause.
    var safetyNotice: String? {
        if settingsUnavailable {
            return "Can’t read the saved archive settings. Unlock Keychain and retry. A previously approved archive may resume."
        }
        switch pauseFailure {
        case .localOnly:
            return "Automatic startup is blocked on this Mac. Save the pause to Keychain or preview and approve a restart."
        case .sessionOnly:
            return "Pause couldn’t be saved. Archiving may resume at launch. Save the pause, disconnect or revoke the token before quitting."
        case nil: return nil
        }
    }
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
        restore()
        timer = Timer.scheduledTimer(withTimeInterval: 120, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.run() }
        }
        wakeObserver = NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
            .sink { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.enabled else { return }
                    self.schedule.didWake(at: Date())
                    if self.busy { self.checkAfterWake = true }
                    else { self.run() }
                }
            }
        run()
    }

    private func restore() {
        do {
            writer = try SharedVault.read(Writer.self, Self.key)
            settingsUnavailable = false
            guard let saved = writer else { return }
            if let plan = saved.plan { inputs = plan.inputs; since = plan.since }
            let stop = Self.stop(for: saved)
            var blocked = saved.plan == nil || inputs.isEmpty || stop.blocksLaunch
            #if INBOXRELAY_TESTFLIGHT
            for (kind, file) in inputs {
                guard let data = UserDefaults.standard.data(forKey: kind.bookmarkKey),
                      let grant = try? ReadOnlyFolder(bookmark: data),
                      grant.url.appendingPathComponent(kind.filename).path == file.path else {
                    blocked = true
                    note = "Choose the history folders again to renew access, then preview and restart."
                    continue
                }
                folders[kind] = grant
                UserDefaults.standard.set(grant.bookmark, forKey: kind.bookmarkKey)
            }
            #endif
            if saved.enabled && blocked {
                writer?.enabled = false
                pauseFailure = stop.place() ? .localOnly : .sessionOnly
                publish(.needsAttention)
            }
        } catch { settingsUnavailable = true }
    }

    func retrySettings() {
        guard !busy, !enabled else { return }
        if settingsUnavailable {
            restore()
            run()
        } else if pauseFailure != nil, let writer {
            savePause(writer)
        }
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
        guard let account = writer?.account, !requestingContacts, !replacing else { return }
        let approval = writer?.approval
        requestingContacts = true
        Task {
            defer { requestingContacts = false }
            refreshContactAccess()
            if enable && contactAccess == .notDetermined {
                _ = try? await CNContactStore().requestAccess(for: .contacts)
                refreshContactAccess()
            }
            guard var next = writer, next.account == account, next.approval == approval, !replacing,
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
        let prior = inputs
        inputs[kind] = file
        #if INBOXRELAY_TESTFLIGHT
        if file == nil { folders[kind] = nil }
        #endif
        let retained = ArchivePlan.retainedStart(since, from: prior, to: inputs)
        note = (since != nil && retained == nil && !inputs.isEmpty)
            ? "A source changed. Select a date again to include history or catch up while paused." : nil
        since = retained
        preview = nil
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
            defer {
                busy = false
                work = nil
                if checkAfterWake { checkAfterWake = false; run() }
            }
            do { try await operation() }
            catch is CancellationError {}
            catch where Task.isCancelled {}
            catch let error as FastmailArchive.Failure { note = error.localizedDescription }
            catch ArchiveWorker.Failure.wrongAccount { note = "Fastmail account changed. Pause and reconnect." }
            catch ArchiveWorker.Failure.missingReview { note = "This attempt changed. Use Check now and review any remaining copies again." }
            catch ArchiveLedger.Failure.corruptRecord {
                note = "The local archive ledger is damaged. Pause archiving and keep the ledger for recovery. Deleting it can create duplicate copies."
            }
            catch let error as MailFailure { note = error.localizedDescription }
            catch { note = "Check the archive folder and make sure only one Mac copy is running." }
        }
    }

    private func resetHistory() {
        report = nil
        verification = nil
        lastRun = nil
        scannedFrom = nil
        schedule = ArchiveScanPolicy()
    }

    func replaceToken(_ active: Bool) {
        guard !busy, !enabled, writer != nil else { return }
        replacing = active
        preview = nil
        note = nil
    }

    func connect(_ token: String) {
        guard !enabled, !settingsUnavailable, writer == nil || replacing else { return }
        perform { [self] in
            let destination = try await FastmailArchive.connect(token: token)
            try Task.checkCancellation()
            let sameAccount = destination.accountID == writer?.account
            let next = Writer(token: token, account: destination.accountID, username: destination.username,
                              plan: sameAccount ? writer?.plan : nil, enabled: false,
                              contactNames: sameAccount ? writer?.contactNames : nil,
                              shareStatus: sameAccount ? writer?.shareStatus : nil,
                              approval: sameAccount ? writer?.approval : nil)
            try SharedVault.write(next, Self.key)
            #if !INBOXRELAY_STANDALONE
            if sharingStatus && !sameAccount { RelayBridge.shareCheckIn(nil) }
            #endif
            if let previous = writer, !sameAccount {
                Self.stop(for: previous).retire()
                since = nil
                preview = nil
                resetHistory()
            }
            writer = next
            replacing = false
            pauseFailure = nil
        }
    }

    func disconnect() {
        guard !busy, !enabled else { return }
        do {
            try SharedVault.remove(Self.key)
            if let writer { Self.stop(for: writer).retire() }
            #if !INBOXRELAY_STANDALONE
            if sharingStatus { RelayBridge.shareCheckIn(nil) }
            #endif
            #if INBOXRELAY_TESTFLIGHT
            folders.removeAll()
            for kind in ArchiveKind.allCases { UserDefaults.standard.removeObject(forKey: kind.bookmarkKey) }
            #endif
            writer = nil
            replacing = false
            pauseFailure = nil
            inputs = [:]
            since = nil
            preview = nil
            resetHistory()
            note = nil
        } catch { note = "Could not remove the archive credential. Check Keychain." }
    }

    func check() {
        guard !enabled, !busy, !settingsUnavailable, !replacing, !inputs.isEmpty else { return }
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
        let oldStop = Self.stop(for: next)
        let plan = ArchivePlan(inputs: inputs, since: since ?? Date())
        next.plan = plan
        next.enabled = true
        next.approval = UUID()
        do {
            try SharedVault.write(next, Self.key)
            #if INBOXRELAY_TESTFLIGHT
            for kind in ArchiveKind.allCases {
                UserDefaults.standard.set(folders[kind]?.bookmark, forKey: kind.bookmarkKey)
            }
            #endif
            writer = next
            oldStop.retire()
            pauseFailure = nil
            since = plan.since
            preview = nil
            resetHistory()
            run()
        } catch { note = "Could not save these archive settings to Keychain." }
    }

    func pause() {
        guard var next = writer, next.enabled else { return }
        work?.cancel()
        checkAfterWake = false
        next.enabled = false
        writer = next
        preview = nil
        savePause(next)
    }

    private func savePause(_ disabled: Writer) {
        guard !disabled.enabled else { return }
        pauseFailure = Self.stop(for: disabled).pause {
            try SharedVault.write(disabled, Self.key)
        }
        note = "Paused. A copy already in flight can still finish."
        publish(pauseFailure == nil ? .paused : .needsAttention)
    }

    func run(manual: Bool = false) {
        guard !busy, !settingsUnavailable, pauseFailure == nil, let writer, writer.enabled, let plan = writer.plan else { return }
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

    func retry(_ attempt: ArchiveLedger.Attempt) {
        guard let writer, writer.enabled, !busy, report?.review.contains(attempt) == true else { return }
        perform { [self] in
            try Task.checkCancellation()
            try await ArchiveWorker.retryAfterReview(attempt, root: Self.root, account: writer.account)
            try Task.checkCancellation()
            schedule = ArchiveScanPolicy()
            note = "Queued for the next check. The original must still be available."
        }
    }
}
#endif
