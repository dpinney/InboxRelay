#if os(macOS)
import AppKit
import ArchiveEngine
import ArchiveFastmail
import ArchiveLedger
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
    }

    private static let key = "archive.writer"
    private static let worker = ArchiveWorker { try HistoryReader.scan(kind: $0, database: $1, since: $2, after: $3, limit: $4) }
    private static var root: URL {
        URL.applicationSupportDirectory.appending(path: "InboxRelay/Archive", directoryHint: .isDirectory)
    }

    @Published private var writer: Writer?
    @Published private(set) var inputs: [ArchiveKind: URL] = [:]
    @Published private(set) var report: ArchiveReport?
    @Published private(set) var preview: ArchiveReport?
    @Published private(set) var since: Date?
    @Published private(set) var lastRun: Date?
    @Published private(set) var note: String?
    @Published private(set) var busy = false
    @Published private(set) var login = SMAppService.mainApp.status == .enabled
    private var work: Task<Void, Never>?
    private var timer: Timer?
    private var lastSuccessfulPass: Date?
    private var lastFullPass: Date?

    var username: String? { writer?.username }
    var enabled: Bool { writer?.enabled == true }
    var ready: Bool { preview?.complete == true && writer != nil && !busy && !enabled }
    var menuSummary: String {
        if busy { return "Checking archive…" }
        if note != nil || report?.complete == false || report?.review.isEmpty == false { return "Archive needs attention" }
        return "Archived · \(report?.totals?.archived ?? 0) copies"
    }

    init() {
        do {
            writer = try SharedVault.read(Writer.self, Self.key)
            if let plan = writer?.plan { inputs = plan.inputs; since = plan.since }
        } catch { note = "Unable to read archive settings. Unlock Keychain and relaunch." }
        timer = Timer.scheduledTimer(withTimeInterval: 120, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.run() }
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

    func choose(_ kind: ArchiveKind) {
        guard !enabled, !busy else { return }
        let target = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(kind.path)
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = target.deletingLastPathComponent()
        panel.message = "Choose \(target.lastPathComponent). Allow access to \(kind.name) if macOS asks."
        panel.prompt = "Use for preview"
        guard panel.runModal() == .OK, let file = panel.url else { return }
        change(kind, file)
    }

    func change(_ kind: ArchiveKind, _ file: URL?) {
        guard !enabled, !busy else { return }
        inputs[kind] = file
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

    private func perform(_ operation: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        note = nil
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

    func connect(_ token: String) {
        guard !enabled else { return }
        perform { [self] in
            let destination = try await FastmailArchive.connect(token: token)
            try Task.checkCancellation()
            let sameAccount = destination.accountID == writer?.account
            let next = Writer(token: token, account: destination.accountID, username: destination.username,
                              plan: sameAccount ? writer?.plan : nil, enabled: false)
            try SharedVault.write(next, Self.key)
            if writer != nil && !sameAccount { since = nil; preview = nil; report = nil; lastRun = nil }
            writer = next
        }
    }

    func disconnect() {
        guard !busy, !enabled else { return }
        do {
            try SharedVault.remove(Self.key)
            writer = nil
            inputs = [:]
            since = nil
            preview = nil
            report = nil
            lastRun = nil
            note = nil
        } catch { note = "Could not remove the archive credential. Check Keychain." }
    }

    func check() {
        guard !enabled, !busy, !inputs.isEmpty else { return }
        preview = nil
        let plan = ArchivePlan(inputs: inputs, since: since ?? Date().addingTimeInterval(-86_400))
        perform { [self] in
            let result = try await Self.worker.preview(plan)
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
            writer = next
            since = plan.since
            preview = nil
            lastSuccessfulPass = nil
            lastFullPass = nil
            run()
        } catch { note = "Could not save these archive settings to Keychain." }
    }

    func pause() {
        guard var next = writer, next.enabled else { return }
        work?.cancel()
        next.enabled = false
        writer = next
        preview = nil
        do { try SharedVault.write(next, Self.key); note = "Paused. A copy already in flight can still finish." }
        catch { note = "Paused for this session only. Revoke the token or disconnect before quitting." }
    }

    func run(manual: Bool = false) {
        guard !busy, let writer, writer.enabled, let plan = writer.plan else { return }
        let began = Date()
        var from = plan.since
        // Use an overlapping window during normal polling. A fresh launch,
        // manual check, outstanding queue or daily sweep rechecks all history
        // since the approved cutover. An outage never advances the watermark.
        if !manual, let last = lastSuccessfulPass, let full = lastFullPass,
           began >= last, began.timeIntervalSince(full) < 86_400, report?.totals?.queued == 0 {
            from = max(from, last.addingTimeInterval(-86_400))
        }
        let selected = ArchivePlan(inputs: plan.inputs, since: from)
        perform { [self] in
            let destination = try await FastmailArchive.connect(token: writer.token)
            try Task.checkCancellation()
            let result = try await Self.worker.run(selected, root: Self.root, expectedAccount: writer.account,
                                                   destination: destination)
            try Task.checkCancellation()
            report = result
            lastRun = Date()
            if result.complete {
                lastSuccessfulPass = began
                if from == plan.since { lastFullPass = began }
            }
            if result.destinationFailed {
                note = "Fastmail didn’t confirm this batch. Check the write token and connection. The next check retries safe items."
            } else if result.sources.values.contains(where: { $0.unavailable }) {
                note = "A source could not be read. Check its macOS privacy permission and file selection."
            } else if !result.review.isEmpty {
                note = "Review unconfirmed copies. A failed or interrupted import needs verification before retrying."
            } else if result.sources.values.contains(where: { $0.limited }) {
                note = "Catching up. The next batch runs automatically."
            } else if let queued = result.totals?.queued, queued > 0 {
                note = "\(queued) still queued. Check source availability and the selected date range."
            }
        }
    }

    func retry(_ event: ArchiveEvent) {
        guard let writer, writer.enabled, !busy, report?.review.contains(event) == true else { return }
        perform { [self] in
            try await ArchiveWorker.retryAfterReview(event, root: Self.root, account: writer.account)
            lastSuccessfulPass = nil
            note = "Queued for the next check. The original must still be available."
        }
    }
}
#endif
