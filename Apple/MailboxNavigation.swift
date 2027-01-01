import Foundation
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

extension MailboxMode {
    static func current(_ saved: String) -> Self {
        #if os(macOS)
        return resolve(saved, forMac: true)
        #else
        return resolve(saved, forMac: false)
        #endif
    }

    func setupHint(installed: Bool) -> String {
        switch self {
        case .bundled: return installed ? "Test or reinstall InboxRelay Mail." : "Set up InboxRelay Mail to open a folder from a count."
        case .appleMail: return "Test opening a folder with Mail automation."
        case .counts: return "Test your Mail Counts shortcut."
        case .mobile, .individual: return "Test your individual mailbox shortcuts."
        }
    }
}

#if os(macOS)
@MainActor
private enum MacMailbox {
    // Only these fixed Mail selections can come from a widget or in-app tap.
    static func open(_ folder: MailboxRoute) -> String? {
        let selection: String
        switch folder {
        case .inbox: selection = "set selected mailboxes of message viewer 1 to {inbox}"
        case .drafts: selection = "set selected mailboxes of message viewer 1 to {drafts mailbox}"
        case .unread: selection = "set selected mailboxes of message viewer 1 to {mailbox \"Unread\"}"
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
        // Xcode imports a nonoptional descriptor. Check the supplied
        // error dictionary before reporting success.
        _ = script.executeAndReturnError(&error)
        if error == nil { return nil }
        if (error?[NSAppleScript.errorNumber] as? NSNumber)?.intValue == -1743 {
            return "Allow InboxRelay to control Mail in System Settings → Privacy & Security → Automation, then try again."
        }
        if folder == .unread {
            return "Mail didn’t expose Unread to automation. Open it in Mail’s sidebar, or assign a shortcut below."
        }
        return "Mail couldn’t open \(folder.title). Check that your account is enabled in Mail and allow InboxRelay under Privacy & Security → Automation."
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

    private var mode: MailboxMode { .current(savedMode) }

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
                        Text("Separate Mail shortcuts").tag(MailboxMode.mobile)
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
                    Section(installed ? "Reinstall if needed" : "One-time setup") {
                        Text("Save the signed shortcut below. Open it in Files, tap Add Shortcut and keep the name InboxRelay Mail.")
                        if let url = Bundle.main.url(forResource: MailboxMode.bundledName, withExtension: "shortcut") {
                            Button("Save InboxRelay Mail to Files") { exporting = true }
                                .sheet(isPresented: $exporting) { SaveMailShortcut(url: url).ignoresSafeArea() }
                        } else {
                            Text("This build is missing the shortcut. Update InboxRelay or choose another method.")
                                .foregroundStyle(.orange)
                        }
                        Text("Already added it? Test the folder below. Shortcuts receives only the folder name.")
                    }
                }
                #else
                if mode == .appleMail {
                    Section {
                        Text("Allow InboxRelay to control Mail when macOS asks. Some versions of Mail show Unread only in the sidebar.")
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
                if let name = selected.individualShortcutName(mode) {
                    Section {
                        Text("Use only if you created a shortcut called \(name) with Mail’s Open Mailbox action.")
                    }
                }
                Section {
                    Button(mode == .bundled && !installed ? "I added it · Open \(selected.title)" : "Open \(selected.title)") {
                        if mode == .bundled { installed = true }
                        problem = nil
                        queue.enqueue(selected)
                        configuring = false
                    }
                    Text("Check the folder in Mail. Remind Me and Flagged are display-only.")
                        .font(.footnote).foregroundStyle(.secondary)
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
