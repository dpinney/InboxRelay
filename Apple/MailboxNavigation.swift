import Foundation
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

#if os(macOS)
@MainActor
private enum MacMailbox {
    // The only target is Mail. Every AppleScript expression is a literal,
    // independent of the incoming URL, account settings and message data.
    static func open(_ folder: MailboxRoute) -> String? {
        let target: String
        switch folder {
        case .inbox: target = "inbox"
        case .drafts: target = "drafts mailbox"
        case .remindMe: target = "mailbox \"Remind Me\""
        case .unread: target = "mailbox \"Unread\""
        }
        let source = """
        tell application id "com.apple.mail"
            if (count of message viewers) is 0 then make new message viewer
            set destinationMailbox to \(target)
            set selected mailboxes of message viewer 1 to {destinationMailbox}
            activate
            return true
        end tell
        """
        var error: NSDictionary?
        guard let script = NSAppleScript(source: source) else { return "Couldn’t start Mail automation." }
        let result = script.executeAndReturnError(&error)
        if result != nil && error == nil { return nil }
        if (error?[NSAppleScript.errorNumber] as? NSNumber)?.intValue == -1743 {
            return "Allow InboxRelay to control Mail in System Settings → Privacy & Security → Automation, then try again."
        }
        if folder == .remindMe || folder == .unread {
            return "Mail didn’t expose the \(folder.title) smart mailbox to automation. Open it in Mail’s sidebar, or assign a shortcut below."
        }
        return "Mail couldn’t select \(folder.title). Check that your account is enabled in Mail and allow InboxRelay under Privacy & Security → Automation."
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
    @State private var selected = MailboxRoute.inbox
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
        if mode == .appleMail {
            if let issue = MacMailbox.open(route) {
                problem = issue
                configuring = true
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
                if mode == .appleMail {
                    Section {
                        Text("Allow InboxRelay to control Mail when macOS asks. Some smart mailboxes are available only in Mail’s sidebar.")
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
                    Section { Text("These older shortcuts support Inbox, Drafts and Unread only.") }
                }
                Section {
                    Button(mode == .bundled && !installed ? "I added it · Open \(selected.title)" : "Open \(selected.title)") {
                        if mode == .bundled { installed = true }
                        problem = nil
                        queue.enqueue(selected)
                        configuring = false
                    }
                    .disabled((mode == .counts || mode == .mobile) && selected == .remindMe)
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
