import Foundation
import SwiftUI
#if os(macOS)
import AppKit
import CoreGraphics
#else
import UIKit
#endif

#if os(macOS)
@MainActor
private enum MacMailbox {
    static var permissionHint: String {
        if #available(macOS 27.3, *) {
            return "In System Settings → Privacy & Security → System & App Protection Override, allow InboxRelay to control Mail if offered. Then retry Remind Me. You can also open Mail and press ⌘5 yourself."
        }
        return "To let InboxRelay send ⌘5 to Mail, enable InboxRelay under System Settings → Privacy & Security → Accessibility, then retry. You can also open Mail and press ⌘5 yourself."
    }

    // The only Apple Events target is Mail. The smart Remind Me view isn't a
    // named mailbox. Bring the viewer forward before invoking its favorite.
    static func open(_ folder: MailboxRoute) async -> String? {
        let selection: String
        switch folder {
        case .inbox: selection = "set selected mailboxes of message viewer 1 to {inbox}"
        case .drafts: selection = "set selected mailboxes of message viewer 1 to {drafts mailbox}"
        case .unread: selection = "set selected mailboxes of message viewer 1 to {mailbox \"Unread\"}"
        case .remindMe:
            guard CGPreflightPostEventAccess() || CGRequestPostEventAccess() else { return permissionHint }
            selection = """
            try
                set viewerWindow to window of message viewer 1
                set miniaturized of viewerWindow to false
                set index of viewerWindow to 1
            end try
            """
        }
        let source = """
        tell application id "com.apple.mail"
            if (count of message viewers) is 0 then make new message viewer
            \(selection)
            activate
            return true
        end tell
        """
        var error: NSDictionary?
        guard let script = NSAppleScript(source: source) else { return "Couldn’t start Mail automation." }
        let result = script.executeAndReturnError(&error)
        if result != nil && error == nil {
            if folder == .remindMe { return await openFavorite() }
            return nil
        }
        if (error?[NSAppleScript.errorNumber] as? NSNumber)?.intValue == -1743 {
            return "Allow InboxRelay to control Mail in System Settings → Privacy & Security → Automation, then try again."
        }
        if folder == .unread {
            return "Mail didn’t expose Unread to automation. Open it in Mail’s sidebar, or assign a shortcut below."
        }
        return "Mail couldn’t open \(folder.title). Check that your account is enabled in Mail and allow InboxRelay under Privacy & Security → Automation."
    }

    private static func openFavorite() async -> String? {
        let retry = "Couldn’t send ⌘5 safely. Open Mail, release any modifier keys and try again."
        guard let mail = NSRunningApplication.runningApplications(withBundleIdentifier: MailFavorite.bundleID)
            .first(where: { !$0.isTerminated && $0.activationPolicy == .regular }) else { return retry }
        let pid = mail.processIdentifier
        // Activation is asynchronous, particularly on cold launch or a Space
        // change. Stop if focus moves elsewhere or a newer tap supersedes us.
        for _ in 0..<50 {
            if Task.isCancelled { return nil }
            let front = NSWorkspace.shared.frontmostApplication
            if front?.processIdentifier == pid { break }
            if let front, front.processIdentifier != NSRunningApplication.current.processIdentifier { return retry }
            try? await Task.sleep(for: .milliseconds(60))
        }
        try? await Task.sleep(for: .milliseconds(120))
        guard !Task.isCancelled else { return nil }
        guard let keys = MailFavorite.keyPair(), !mail.isTerminated else { return retry }
        let front = NSWorkspace.shared.frontmostApplication
        guard MailFavorite.canPost(to: pid, frontPID: front?.processIdentifier, bundleID: front?.bundleIdentifier,
                                   allowed: CGPreflightPostEventAccess(),
                                   held: CGEventSource.flagsState(.combinedSessionState)) else { return retry }
        keys.down.postToPid(pid)
        keys.up.postToPid(pid)
        return nil
    }
}
#else
private struct SaveMailShortcut: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        UIDocumentPickerViewController(forExporting: [url], asCopy: true)
    }
    func updateUIViewController(_ view: UIDocumentPickerViewController, context: Context) {}
}
#endif

/// Own routing above the tab selection so a widget tap also reaches a Mac
/// window last used for Archive. Both the card and the widget enter here.
@MainActor
struct MailboxHost<Content: View>: View {
    @Environment(\.scenePhase) private var phase
    @Environment(\.openURL) private var openURL
    @AppStorage("mailboxMode.v2") private var savedMode = ""
    @AppStorage("mailboxShortcutReady.v1") private var installed = false
    @State private var queue = MailboxQueue()
    @State private var selected = MailboxRoute.drafts
    #if os(macOS)
    @State private var mailTask: Task<Void, Never>?
    #endif
    @State private var problem: String?
    @State private var configuring = false
    @State private var exporting = false
    private let content: (@escaping (MailboxRoute) -> Void, @escaping () -> Void) -> Content

    init(@ViewBuilder content: @escaping (@escaping (MailboxRoute) -> Void, @escaping () -> Void) -> Content) {
        self.content = content
    }

    private var mode: MailboxMode {
        if let mode = MailboxMode(rawValue: savedMode) { return mode }
        #if os(macOS)
        return .appleMail
        #else
        return .bundled
        #endif
    }

    var body: some View {
        content(select, { problem = nil; configuring = true })
            .onOpenURL { url in
                if let route = MailboxRoute(widgetURL: url) {
                    select(route)
                } else if let route = MailboxRoute(failedShortcut: url) {
                    showFailure(route)
                }
            }
            .onChange(of: phase, initial: true) { _, next in
                deliver(active: next == .active)
            }
            .sheet(isPresented: $configuring, onDismiss: {
                deliver(active: phase == .active)
            }) { setup }
    }

    private func select(_ route: MailboxRoute) {
        #if os(macOS)
        mailTask?.cancel()
        #endif
        selected = route
        problem = nil
        queue.enqueue(route)
        deliver(active: phase == .active)
    }

    private func showFailure(_ route: MailboxRoute) {
        selected = route
        if mode == .bundled { installed = false }
        problem = "Shortcuts couldn’t open \(route.title). Check the shortcut name and its Open Mailbox action."
        configuring = true
    }

    private func deliver(active: Bool) {
        guard !configuring, let route = queue.take(active: active) else { return }
        #if os(macOS)
        if mode == .appleMail || MailFavorite.handles(route, mode: mode) {
            mailTask?.cancel()
            mailTask = Task { @MainActor in
                guard !Task.isCancelled else { return }
                if let issue = await MacMailbox.open(route), !Task.isCancelled {
                    problem = issue
                    configuring = true
                }
            }
            return
        }
        #else
        if mode == .bundled && !installed {
            configuring = true
            return
        }
        #endif
        guard let url = route.shortcut(mode) else {
            problem = "This shortcut doesn’t support \(route.title). Choose another option below."
            configuring = true
            return
        }
        openURL(url) { accepted in
            if !accepted { showFailure(route) }
        }
    }

    private var setup: some View {
        NavigationStack {
            Form {
                if let problem {
                    Section { Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
                }
                Section("Open in Apple Mail") {
                    Picker("Method", selection: Binding(get: { mode }, set: { newMode in
                        savedMode = newMode.rawValue
                        problem = nil
                    })) {
                        #if os(macOS)
                        Text("Mail automation").tag(MailboxMode.appleMail)
                        Text("Mail Counts Mac").tag(MailboxMode.counts)
                        #else
                        Text("InboxRelay Mail").tag(MailboxMode.bundled)
                        Text("Mail Counts iPhone").tag(MailboxMode.counts)
                        Text("MailInbox / MailDrafts").tag(MailboxMode.mobile)
                        #endif
                        Text("Separate InboxRelay shortcuts").tag(MailboxMode.individual)
                    }
                    .pickerStyle(.menu)
                    Picker("Mailbox", selection: $selected) {
                        ForEach(MailboxRoute.allCases) { route in Text(route.title).tag(route) }
                    }
                    .pickerStyle(.menu)
                }
                #if os(iOS)
                if mode == .bundled {
                    Section("One-time setup") {
                        Text("Save the signed shortcut, open it in Files and tap Add Shortcut. Keep the name InboxRelay Mail. Choose Remind Me when prompted if Mail offers it.")
                        if let url = Bundle.main.url(forResource: MailboxMode.bundledName, withExtension: "shortcut") {
                            Button("Save InboxRelay Mail to Files") { exporting = true }
                                .sheet(isPresented: $exporting) { SaveMailShortcut(url: url).ignoresSafeArea() }
                        }
                        Text("If you already added it, just test the mailbox below. Shortcuts may briefly appear before Mail.")
                    }
                }
                #else
                if mode == .appleMail || MailFavorite.handles(selected, mode: mode) {
                    Section {
                        if selected == .remindMe {
                            Text("Remind Me uses ⌘5 in Apple Mail. Keep Remind Me fifth in Mail’s Favorites. macOS may ask to allow InboxRelay to send keyboard events.")
                            if problem != nil {
                                Button("Open Privacy & Security") {
                                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security") {
                                        NSWorkspace.shared.open(url)
                                    }
                                }
                            }
                        } else {
                            Text("Allow InboxRelay to control Mail when macOS asks. Some versions of Mail show Unread only in the sidebar.")
                        }
                        if problem != nil {
                            Button("Open Mail") {
                                if let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.mail") {
                                    NSWorkspace.shared.openApplication(at: app, configuration: .init()) { _, _ in }
                                }
                            }
                        }
                    }
                }
                #endif
                if mode == .individual {
                    Section {
                        Text("Use only if you created a shortcut called InboxRelay \(selected.title) with Mail’s Open Mailbox action.")
                    }
                } else if mode == .counts || mode == .mobile {
                    #if os(macOS)
                    Section { Text("Mail Counts handles Drafts, Inbox and Unread. Remind Me uses ⌘5 in Mail.") }
                    #else
                    Section { Text("These older shortcuts support Drafts, Inbox and Unread only.") }
                    #endif
                }
                Section {
                    Button(mode == .bundled && !installed ? "I added it · Open \(selected.title)" : "Open \(selected.title)") {
                        if mode == .bundled { installed = true }
                        problem = nil
                        queue.enqueue(selected)
                        configuring = false
                    }
                    #if os(iOS)
                    .disabled((mode == .counts || mode == .mobile) && selected == .remindMe)
                    #endif
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Mailbox taps")
            .toolbar { ToolbarItem(placement: .cancellationAction) {
                Button("Done") { configuring = false }
            } }
        }
        #if os(macOS)
        .frame(width: 470, height: 450)
        #endif
    }
}
