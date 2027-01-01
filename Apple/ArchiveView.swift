#if os(macOS)
import ArchiveEngine
import ArchiveLedger
import Contacts
import SwiftUI

@MainActor
struct ArchiveView: View {
    @ObservedObject var controller: ArchiveController
    @Environment(\.scenePhase) private var phase
    @State private var token = ""
    @State private var starting = false
    @State private var disconnecting = false
    @State private var reviewing: ArchiveLedger.Attempt?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 17) {
                header
                #if INBOXRELAY_STANDALONE
                Text("Standalone session · Quitting clears the archive token and stops copying. Select the last stop time when restarting to catch up. Existing mail and deduplication records remain.")
                    .font(.callout).foregroundStyle(.secondary)
                #endif
                if let warning = controller.safetyNotice {
                    Label(warning, systemImage: "exclamationmark.triangle").font(.callout)
                    Button(controller.settingsUnavailable ? "Retry saved settings" : "Save pause again") {
                        controller.retrySettings()
                    }.disabled(controller.busy)
                }
                if let note = controller.note {
                    Text(note).foregroundStyle(.orange).font(.callout)
                }
                if controller.enabled { live }
                if controller.inputs[.message] != nil && controller.username != nil && !controller.replacing { contactNames }
                if !controller.settingsUnavailable { sources }
                if !controller.enabled && !controller.settingsUnavailable {
                    preview
                    Divider()
                    destination
                    Button("Start archiving…") { starting = true }
                        .buttonStyle(.borderedProminent)
                        .disabled(!controller.ready)
                }
                Divider()
                #if !INBOXRELAY_STANDALONE
                if controller.username != nil {
                    Toggle("Share archive status with iPhone", isOn: Binding(
                        get: { controller.sharingStatus }, set: { controller.changeStatusSharing($0) }))
                        .disabled(controller.busy || controller.replacing)
                    Text("Only the last check time and status go to iCloud. Turn this off to remove the shared status.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Toggle("Open InboxRelay at login", isOn: Binding(
                    get: { controller.login }, set: { controller.setLogin($0) }))
                #endif
                Text("One Mac checks every two minutes while running. After sleep it catches up from the history still on this Mac.")
                    .foregroundStyle(.secondary).font(.callout)
            }
            .padding(20).frame(maxWidth: 550, alignment: .leading)
        }
        .frame(maxWidth: .infinity)
        .onChange(of: phase, initial: true) { _, next in
            if next == .active { controller.refreshContactAccess() }
        }
        .alert("Save copies as read in Archive?", isPresented: $starting) {
            Button("Cancel", role: .cancel) {}
            Button("Start archive") { controller.start() }
        } message: {
            Text("Fastmail account · \(controller.username ?? "")\nSources · \(sourceNames)\nStart · \(controller.since?.formatted() ?? "Now")\n\nTurn off other archive writers first. Texts can include login codes and private conversations. Copies can appear in email previews and remain after the original is deleted. Previous relays use different IDs and can cause duplicates.")
        }
        .alert("Disconnect this archive?", isPresented: $disconnecting) {
            Button("Cancel", role: .cancel) {}
            Button("Disconnect", role: .destructive) { controller.disconnect(); token = "" }
        } message: {
            Text("Remove the local writer token and selections. Existing mail and local deduplication records remain.")
        }
        .alert("Have you verified this copy is missing?", isPresented: Binding(
            get: { reviewing != nil }, set: { if !$0 { reviewing = nil } }
        ), presenting: reviewing) { attempt in
            Button("Cancel", role: .cancel) {}
            Button("Retry missing copy", role: .destructive) { controller.retry(attempt) }
                .disabled(controller.busy || controller.report?.review.contains(attempt) != true)
        } message: { attempt in
            Text("Search all Fastmail folders for \(attempt.event.messageID) and check the results first. A slow index can make an existing copy look missing. Retrying can create a duplicate.")
        }
    }

    private var sourceNames: String {
        ArchiveKind.allCases.filter { controller.inputs[$0] != nil }.map(\.name).joined(separator: ", ")
    }

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 5) {
                Text("Archive to Fastmail").font(.title.bold())
                if controller.enabled {
                    Label("Running on this Mac", systemImage: "desktopcomputer").foregroundStyle(.secondary)
                } else if controller.safetyNotice != nil {
                    Label("Stopped on this Mac · Check settings", systemImage: "pause.circle")
                        .foregroundStyle(.orange)
                } else {
                    Text("Off · No mail will be imported").foregroundStyle(.secondary)
                }
            }
            Spacer()
            if controller.busy { ProgressView().controlSize(.small) }
            if controller.enabled { Button("Pause") { controller.pause() } }
        }
    }

    private var live: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(controller.username ?? "").font(.headline).privacySensitive()
            Text("Fastmail saves each new copy as read in Archive.")
                .font(.callout).foregroundStyle(.secondary)
            if let start = controller.since { Text("From \(start.formatted())").foregroundStyle(.secondary) }
            if let result = controller.report, let counts = result.totals {
                HStack(spacing: 36) {
                    metric(counts.archived, "Confirmed")
                    metric(counts.queued, "Queued")
                    metric(counts.uncertain, "Review")
                }
                Text("All runs for this account. Confirmed includes past deliveries, even if later deleted. Unscanned history is excluded.")
                    .font(.caption).foregroundStyle(.secondary)
                ForEach(ArchiveKind.allCases, id: \.self) { kind in
                    if controller.inputs[kind] == nil, let pending = result.pendingBySource[kind] {
                        Text("\(kind.name) is no longer selected · \(pending.queued) queued · \(pending.uncertain) to review")
                            .font(.callout).foregroundStyle(.orange).privacySensitive()
                    }
                }
                if !result.review.isEmpty {
                    DisclosureGroup("Check unconfirmed copies") {
                        ForEach(result.review, id: \.event) { attempt in
                            VStack(alignment: .leading) {
                                Text(attempt.event.messageID).font(.caption.monospaced()).textSelection(.enabled)
                                Button("I verified it’s missing…") { reviewing = attempt }.disabled(controller.busy)
                            }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 4)
                        }
                    }
                }
            }
            HStack {
                Button("Check now") { controller.run(manual: true) }.disabled(controller.busy)
                Button(controller.verifying ? "Verifying…" : "Verify recent copies") { controller.verifyRecent() }
                    .disabled(controller.busy || controller.report?.totals?.archived == 0 || controller.report == nil)
            }
            Text("Check now scans from the start date. Verify searches all Fastmail folders for up to five confirmed IDs per selected source, newest logged first. It never restores mail.")
                .font(.caption).foregroundStyle(.secondary)
            if let result = controller.verification {
                verification(result)
            }
        }
    }

    private func verification(_ result: ArchiveVerification) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Spot check · \(result.asOf.formatted())").fontWeight(.medium)
                Spacer()
                Button("Dismiss") { controller.dismissVerification() }.disabled(controller.busy)
            }
            ForEach(ArchiveKind.allCases, id: \.self) { kind in
                if let sample = result.sources[kind] {
                    Text(sample.checked == 0 ? "\(kind.name) · No confirmed copies" :
                            "\(kind.name) · \(sample.found) of \(sample.checked) found")
                        .monospacedDigit()
                }
            }
            if !result.missing.isEmpty {
                Text("Some IDs didn’t match. If you deleted those copies, dismiss this check. Otherwise allow time for indexing and verify again.")
                    .foregroundStyle(.orange)
                DisclosureGroup("Show unmatched Message-IDs") {
                    ForEach(result.missing, id: \.self) { event in
                        Text(event.messageID).font(.caption.monospaced()).textSelection(.enabled)
                            .privacySensitive()
                    }
                }
            }
        }
        .font(.callout)
        .padding(12)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
    }

    private func metric(_ count: Int, _ name: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(count, format: .number).font(.title.bold().monospacedDigit())
            Text(name).foregroundStyle(.secondary).font(.callout)
        }
    }

    private var contactNames: some View {
        VStack(alignment: .leading, spacing: 6) {
            if controller.contactAccess == .authorized {
                Toggle("Include contact names in texts", isOn: Binding(
                    get: { controller.contactNamesEnabled }, set: { controller.setContactNames($0) }))
            } else if controller.contactAccess == .notDetermined {
                Button("Enable contact names") { controller.setContactNames(true) }
            } else {
                Text("To include names, allow InboxRelay in System Settings → Privacy & Security → Contacts.")
            }
            Text("This Mac matches numbers in Contacts. New text copies in Fastmail can show Alex Rivera (+16175550123). Unmatched numbers and existing copies stay as they are.")
                .font(.callout).foregroundStyle(.secondary)
        }
        .disabled(controller.requestingContacts || controller.busy)
    }

    private var sources: some View {
        VStack(alignment: .leading, spacing: 11) {
            Label(controller.enabled ? "Latest scan" : "Choose synced history", systemImage: "internaldrive").font(.headline)
            if controller.enabled {
                if let last = controller.lastRun, let from = controller.scannedFrom, let result = controller.report {
                    Text("Checked \(last.formatted()) from \(from.formatted()) · \(result.imported) imported · \(result.matched) matched")
                        .font(.callout).foregroundStyle(.secondary)
                }
                if let full = controller.schedule.lastFullPass, controller.scannedFrom != controller.since {
                    Text("Last full scan started \(full.formatted())").font(.caption).foregroundStyle(.secondary)
                }
                if let due = controller.schedule.sweepDue {
                    Text("After wake, InboxRelay scans the full date range again on the first check after \(due.formatted()).")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else {
                #if INBOXRELAY_TESTFLIGHT
                Text("Choose each database’s folder so InboxRelay can read recent SQLite changes. Paste its path with ⇧⌘G. macOS may restrict access. Preview locally before switching over.")
                    .font(.callout).foregroundStyle(.secondary)
                #else
                Text("Use ⇧⌘G in the file picker to enter a path. Preview reads selected files locally. No attachments or audio are copied.")
                    .font(.callout).foregroundStyle(.secondary)
                #endif
            }
            ForEach(ArchiveKind.allCases, id: \.self) { kind in
                let url = controller.inputs[kind]
                if !controller.enabled || url != nil {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text(kind.name).fontWeight(.medium)
                            Spacer()
                            if !controller.enabled {
                                Button(url == nil ? "Choose…" : "Change…") { controller.choose(kind) }
                                if url != nil {
                                    Button { controller.change(kind, nil) } label: { Image(systemName: "xmark.circle") }
                                        .buttonStyle(.borderless).accessibilityLabel("Remove \(kind.name)")
                                }
                            }
                        }
                        if !controller.enabled {
                            #if INBOXRELAY_TESTFLIGHT
                            Text(url?.deletingLastPathComponent().path ?? "~/" + kind.directory)
                                .font(.caption).foregroundStyle(.secondary)
                                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                            #else
                            Text(url?.path ?? "~/" + kind.path).font(.caption).foregroundStyle(.secondary)
                                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                            #endif
                        }
                        if let result = controller.enabled ? controller.report : controller.preview {
                            sourceDetails(kind, result)
                        }
                    }
                }
            }
        }.disabled(controller.busy)
    }

    @ViewBuilder
    private func sourceDetails(_ kind: ArchiveKind, _ result: ArchiveReport) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            if let stats = result.sources[kind] {
                if stats.unavailable {
                    Text("Can’t read this database. Check access.").foregroundStyle(.orange)
                } else if stats.interrupted {
                    Text("Scan stopped during a Fastmail request.").foregroundStyle(.orange)
                } else if stats.limited {
                    Text("Catching up. More records remain.")
                } else if stats.total == 0 && stats.skipped == 0 {
                    Text("No matching records in this period.").foregroundStyle(.secondary)
                }
                if stats.total > 0 {
                    Text("\(stats.incoming) incoming · \(stats.outgoing) outgoing · \(stats.incomplete) partial")
                    if let newest = stats.newest {
                        Text("Newest seen · \(newest.formatted())").foregroundStyle(.secondary)
                    }
                    if controller.enabled {
                        Text("\(stats.imported) imported · \(stats.matched) matched")
                    }
                }
                if stats.skipped > 0 {
                    Text("\(stats.skipped) skipped. Check the originals on this Mac.").foregroundStyle(.orange)
                } else if controller.enabled, let count = controller.schedule.skippedOnFullPass[kind] {
                    Text("\(count) skipped on the last full scan. Use Check now to rescan.").foregroundStyle(.orange)
                }
            } else if result.destinationFailed {
                Text("Not scanned. Fastmail check failed.").foregroundStyle(.orange)
            }
            if let counts = result.pendingBySource[kind] {
                Text("All runs · \(counts.queued) queued · \(counts.uncertain) to review").foregroundStyle(.orange)
            }
        }.font(.callout).monospacedDigit().privacySensitive()
    }

    private var preview: some View {
        VStack(alignment: .leading, spacing: 9) {
            Toggle("Include history from a specific date", isOn: Binding(
                get: { controller.since != nil },
                set: { controller.changeStart($0 ? Date().addingTimeInterval(-86_400) : nil) }))
            if let start = controller.since {
                DatePicker("Start", selection: Binding(get: { start }, set: { controller.changeStart($0) }), in: ...Date())
                Text("Preview shows eligible records, including copies already archived. Overlap with other relays can create duplicates.")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                Text("Preview the last 24 hours. Live copying begins when you press Start.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Button("Preview locally") { controller.check() }
                .buttonStyle(.bordered)
            if let preview = controller.preview, preview.complete, !preview.needsAttention {
                Label("Preview complete. Compare these counts with your devices.", systemImage: "checkmark.circle")
                    .font(.callout)
            }
        }.disabled(controller.busy || controller.inputs.isEmpty || controller.replacing)
    }

    private var destination: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Archive account", systemImage: "envelope").font(.headline)
            Text("InboxRelay saves texts, call details and available voicemail transcripts as read in Fastmail’s Archive. This includes any history you select. Existing copies stay unchanged. Reply to texts in Messages.")
                .font(.callout).foregroundStyle(.secondary)
            if let name = controller.username {
                Text(name).privacySensitive().fontWeight(.medium)
                if !controller.replacing {
                    HStack {
                        Button("Replace token") { controller.replaceToken(true) }
                        Button("Disconnect…", role: .destructive) { disconnecting = true }
                    }
                } else {
                    Text("The saved account remains paused. Verify the new token or cancel, then preview again before starting.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            if controller.username == nil || controller.replacing {
                #if INBOXRELAY_STANDALONE
                Text("Use a separate JMAP token with read/write Email access for this session.")
                    .font(.callout).foregroundStyle(.secondary)
                #else
                Text("Use a separate JMAP token with read/write Email access. It stays in this Mac’s Keychain.")
                    .font(.callout).foregroundStyle(.secondary)
                #endif
                SecureField("Archive token", text: $token).privacySensitive().textFieldStyle(.roundedBorder)
                HStack {
                    Button("Connect") {
                        controller.connect(token)
                        token = ""
                    }.disabled(token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if controller.replacing { Button("Cancel") { token = ""; controller.replaceToken(false) } }
                    Spacer()
                    Link("Fastmail API settings", destination: URL(string: "https://app.fastmail.com/settings/security")!)
                }
            }
        }.disabled(controller.busy)
    }
}
#endif
