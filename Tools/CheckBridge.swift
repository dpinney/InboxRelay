// Link only against the standalone, memory-only vault. This test never uses
// real credentials, Keychain, iCloud or a network client.
#if !INBOXRELAY_STANDALONE || !INBOXRELAY_VAULT_TESTS
#error("Bridge checks require an in-memory vault")
#endif

import Foundation

struct MailFailure: Error {
    let message: String
}

private enum TestFailure: Error { case badCredential, noRequest, assertion(String) }

/// Intentionally hold an old refresh while the host changes the connection.
private actor Mailbox {
    private var hold = false
    private var waiter: CheckedContinuation<Void, Never>?

    func suspendNext() { hold = true }

    func waitForRequest() async throws {
        for _ in 0..<500 {
            if waiter != nil { return }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        throw TestFailure.noRequest
    }

    func resume() {
        waiter?.resume()
        waiter = nil
    }

    func fetch(_ token: String, _ flags: Bool) async throws -> Counts {
        guard let total = Int(token) else { throw TestFailure.badCredential }
        if hold {
            hold = false
            await withCheckedContinuation { waiter = $0 }
        }
        // A delayed response has a *newer* timestamp. It must still lose.
        return Counts(inbox: total, drafts: 1, unread: 1, asOf: Date(), flagged: flags ? 11 : nil)
    }
}

enum Fastmail {
    fileprivate static let fake = Mailbox()
    static func fetch(token: String, includeFlagged: Bool = false) async throws -> Counts {
        try await fake.fetch(token, includeFlagged)
    }
}

@main
struct CheckBridge {
    private struct PreviousConnection: Codable {
        let revision: UUID
        let token: String
        let initial: Counts
    }

    private struct Cache: Codable {
        let revision: UUID
        let counts: Counts
    }

    static func require(_ ok: Bool, _ label: String) throws {
        if !ok { throw TestFailure.assertion(label) }
    }

    static func race(_ change: () async throws -> Void) async throws -> MailSnapshot {
        await Fastmail.fake.suspendNext()
        let old = Task { try await RelayBridge.refresh(widget: true) }
        try await Fastmail.fake.waitForRequest()
        try await change()
        await Fastmail.fake.resume()
        try await old.value
        return RelayBridge.snapshot()
    }

    static func main() async throws {
        let old = PreviousConnection(revision: UUID(), token: "19",
            initial: Counts(inbox: 18, drafts: 1, unread: 0, asOf: Date().addingTimeInterval(-60)))
        let widget = "readings.widget." + old.revision.uuidString
        try SharedVault.write(old, "connection")
        try require(try RelayBridge.inspect().saved.get(), "lost saved connection")
        try require(RelayBridge.snapshot().inbox == 18 && !RelayBridge.inspect().countFlagged, "old preferences")
        // Simulate the two processes committing their results out of order.
        // Even if the older operation wins the last write, it can only
        // update its own slot. Prior versions used the "latest" slot.
        func seed(_ name: String, _ count: Int, _ age: Double, revision: UUID? = nil) throws {
            let sample = Counts(inbox: count, drafts: 0, unread: 0, asOf: Date().addingTimeInterval(-age))
            try SharedVault.write(Cache(revision: revision ?? old.revision, counts: sample), name)
        }
        try seed("latest", 25, 5)
        try seed(widget, 24, 10)
        try require(RelayBridge.snapshot().inbox == 25, "late widget replaced host count")
        try seed(widget, 26, 2)
        try seed("latest", 23, 25)
        try require(RelayBridge.snapshot().inbox == 26, "late host replaced widget count")
        try seed(widget, 99, 1, revision: UUID())
        try require(RelayBridge.snapshot().inbox == 23, "foreign revision")
        try await RelayBridge.refresh()
        try require(RelayBridge.snapshot().inbox == 19, "cache update")
        try RelayBridge.setFlaggedEnabled(true)
        try require(RelayBridge.snapshot().inbox == 19 && RelayBridge.snapshot().flagged == nil, "opt in")
        try await RelayBridge.refresh()
        try require(RelayBridge.snapshot().flagged == 11, "count load")

        let disabled = try await race { try RelayBridge.setFlaggedEnabled(false) }
        try require(!RelayBridge.inspect().countFlagged && disabled.flagged == nil, "late count after opt out")
        try RelayBridge.setFlaggedEnabled(true)
        let changed = try await race { try await RelayBridge.connect(token: "31") }
        try require(changed.inbox == 31 && !RelayBridge.inspect().countFlagged, "account replacement")
        do {
            try await RelayBridge.connect(token: "invalid")
            throw TestFailure.assertion("bad replacement accepted")
        } catch TestFailure.badCredential {}
        try require(RelayBridge.snapshot().inbox == 31, "good token lost")

        try RelayBridge.publish(ReminderSummary(count: 7, asOf: Date(), partial: false), sync: false)
        let cleared = try await race { try RelayBridge.disconnect() }
        try require(cleared.inbox == nil && cleared.flagged == nil, "old refresh restored connection")
        try require(cleared.reminderCount == 7, "disconnect dropped independent reminders")
        try require(try !RelayBridge.inspect().saved.get(), "credential survived disconnect")
        for name in ["latest", widget, "readings.host." + old.revision.uuidString] {
            try require(try SharedVault.read(Cache.self, name) == nil, "cache survived disconnect")
        }
        try await RelayBridge.connect(token: "42")
        SharedVault.beforeReading = {
            SharedVault.beforeReading = nil
            try RelayBridge.disconnect()
        }
        let interrupted = RelayBridge.inspect()
        try require(try !interrupted.saved.get() && interrupted.revision == nil &&
                    interrupted.snapshot.inbox == nil && interrupted.snapshot.reminderCount == 7,
                    "published a disconnected reading")

        try await RelayBridge.connect(token: "43")
        try RelayBridge.setFlaggedEnabled(true)
        let pending = RelayBridge.inspect().revision!
        SharedVault.beforeSaving = {
            SharedVault.beforeSaving = nil
            try RelayBridge.disconnect()
        }
        try await RelayBridge.refresh(widget: true, expectedRevision: pending)
        try require(try SharedVault.read(Cache.self, "readings.widget." + pending.uuidString) == nil,
                    "late write outlived disconnect")
        try await RelayBridge.connect(token: "46")
        try RelayBridge.setFlaggedEnabled(true)
        try await RelayBridge.refresh(widget: true, expectedRevision: pending)
        try require(RelayBridge.snapshot().flagged == nil, "old widget fetched new account")
        try await RelayBridge.refresh(widget: true)
        try require(RelayBridge.snapshot().flagged == 11, "new widget did not refresh")

        // A new preference revision must also win during cache inspection.
        SharedVault.beforeReading = {
            SharedVault.beforeReading = nil
            try RelayBridge.setFlaggedEnabled(false)
        }
        let switched = RelayBridge.inspect()
        try require(switched.snapshot.inbox == 46 && switched.snapshot.flagged == nil && !switched.countFlagged,
                    "old preference won during inspection")
        try RelayBridge.disconnect()
        print("Bridge checks passed for upgrade, opt-in, replacement, delayed responses and disconnect.")
    }
}
