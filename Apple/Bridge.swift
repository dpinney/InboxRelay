import Foundation
import Security

#if INBOXRELAY_STANDALONE && os(macOS)
// The standalone build has no provisioning profile or extension. Never
// weaken the signed app’s Keychain settings or write credentials to disk.
enum SharedVault {
    private static let lock = NSLock()
    private static var values: [String: Data] = [:]

    static func read<T: Decodable>(_ type: T.Type, _ key: String) throws -> T? {
        lock.lock()
        defer { lock.unlock() }
        guard let data = values[key] else { return nil }
        return try JSONDecoder().decode(type, from: data)
    }

    static func write<T: Encodable>(_ item: T, _ key: String) throws {
        lock.lock()
        defer { lock.unlock() }
        values[key] = try JSONEncoder().encode(item)
    }

    static func remove(_ key: String) throws {
        lock.lock()
        defer { lock.unlock() }
        values.removeValue(forKey: key)
    }
}
#else
// The app and extension have the same first Keychain access group. The
// credential and mail cache stay on this device, including on macOS.
enum SharedVault {
    private static func query(_ key: String) throws -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.inboxrelay.fastmail",
            kSecAttrAccount as String: key,
            kSecAttrSynchronizable as String: false
        ]
        #if os(macOS)
        query[kSecUseDataProtectionKeychain as String] = true
        if key == "archive.writer" {
            #if INBOXRELAY_TESTFLIGHT
            // The sandbox has a separate archive ledger. Require an explicit
            // preview and start before running any previously approved plan.
            query[kSecAttrAccount as String] = "archive.writer.sandbox"
            #endif
            // Only the Mac host has this second group. Never fall back to the
            // default shared group, even if provisioning is misconfigured.
            guard let task = SecTaskCreateFromSelf(nil),
                  let identifier = Bundle.main.bundleIdentifier,
                  let groups = SecTaskCopyValueForEntitlement(task, "keychain-access-groups" as CFString, nil) as? [String],
                  let group = groups.first(where: { $0.hasSuffix(".\(identifier).archive") }) else {
                throw MailFailure(message: "Check Mac archive signing settings.")
            }
            query[kSecAttrAccessGroup as String] = group
        }
        #endif
        return query
    }

    private static func check(_ status: OSStatus) throws {
        guard status != errSecSuccess else { return }
        switch status {
        case errSecInteractionNotAllowed:
            throw MailFailure(message: "Unlock the device to access Keychain.")
        case errSecMissingEntitlement:
            throw MailFailure(message: "Check the app and widget Keychain signing groups.")
        default:
            throw MailFailure(message: "Keychain unavailable (\(status)).")
        }
    }

    static func read<T: Decodable>(_ type: T.Type, _ key: String) throws -> T? {
        var request = try query(key)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        try check(status)
        guard let data = result as? Data, let item = try? JSONDecoder().decode(type, from: data)
        else { throw MailFailure(message: "Unable to read the saved Keychain item.") }
        return item
    }

    static func write<T: Encodable>(_ item: T, _ key: String) throws {
        let request = try query(key)
        let fields: [String: Any] = [
            kSecValueData as String: try JSONEncoder().encode(item),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let add = request.merging(fields) { _, value in value }
        let status = SecItemAdd(add as CFDictionary, nil)
        if status == errSecDuplicateItem {
            try check(SecItemUpdate(request as CFDictionary, fields as CFDictionary))
        } else {
            try check(status)
        }
    }

    static func remove(_ key: String) throws {
        let status = SecItemDelete(try query(key) as CFDictionary)
        if status != errSecItemNotFound { try check(status) }
    }
}

#endif

enum RelayBridge {
    static let kind = "InboxRelay.Mail"
    private static let reminderKey = "reminderSummary.v1"

    // Only the host changes credentials or settings. Rotate the revision
    // on either change so in-flight widget requests can never undo it.
    private struct Connection: Codable, Sendable {
        let revision: UUID
        let token: String
        let initial: Counts
        let countFlagged: Bool?
    }

    private struct CachedMail: Codable {
        let revision: UUID
        let counts: Counts
    }

    // Two processes may check Mail at once. Keep the previous host key
    // for upgrades. A late extension response cannot overwrite the host.
    private static let hostCache = "latest"
    private static let widgetCache = "latest.widget"

    private static func account() throws -> Connection? {
        try SharedVault.read(Connection.self, "connection")
    }

    struct Inspection {
        let snapshot: MailSnapshot
        let saved: Result<Bool, Error>
        let countFlagged: Bool
    }

    /// A single Keychain result supplies both controls and their readings.
    /// A locked account must never be mistaken for one that needs setup.
    static func inspect() -> Inspection {
        let saved = Result { try account() }
        let connection = try? saved.get()
        let reading = MailSnapshot(mail: connection.flatMap(latest), reminder: try? readReminder())
        return Inspection(snapshot: reading, saved: saved.map { $0 != nil },
                          countFlagged: connection?.countFlagged == true)
    }

    private static func discardCaches() throws {
        // Attempt both removals even when a Keychain operation fails.
        let host = Result { try SharedVault.remove(hostCache) }
        try SharedVault.remove(widgetCache)
        try host.get()
    }

    static func setFlaggedEnabled(_ enabled: Bool) throws {
        guard let current = try account() else { throw MailFailure(message: "Check JMAP token") }
        guard enabled != (current.countFlagged == true) else { return }
        // Carry forward the most recent verified counts but never retain
        // flagged data after the user disables this optional query.
        let counts = latest(current) ?? current.initial
        let base = Counts(inbox: counts.inbox, drafts: counts.drafts, unread: counts.unread, asOf: counts.asOf)
        let updated = Connection(revision: UUID(), token: current.token, initial: base, countFlagged: enabled)
        try SharedVault.write(updated, "connection")
        try? discardCaches()
    }

    private static func latest(_ account: Connection) -> Counts? {
        let now = Date()
        var chosen = account.initial.replacing(nil, now: now)
        for key in [hostCache, widgetCache] {
            guard let item = try? SharedVault.read(CachedMail.self, key),
                  item.revision == account.revision else { continue }
            chosen = item.counts.replacing(chosen, now: now)
        }
        return chosen
    }

    static func connect(token: String) async throws {
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let counts = try await Fastmail.fetch(token: token)
        try Task.checkCancellation()
        let next = Connection(revision: UUID(), token: token, initial: counts, countFlagged: false)
        try SharedVault.write(next, "connection")
        try? discardCaches()
    }

    static func disconnect() throws {
        try SharedVault.remove("connection")
        try discardCaches()
    }

    static func refresh(widget: Bool = false) async throws {
        guard let start = try account() else { return }
        let fresh = try await Fastmail.fetch(token: start.token, includeFlagged: start.countFlagged == true)
        try Task.checkCancellation()
        if let active = try account(), active.revision == start.revision,
           fresh.replacing(latest(active)) == fresh {
            try SharedVault.write(CachedMail(revision: active.revision, counts: fresh),
                                  widget ? widgetCache : hostCache)
        }
    }

    static func snapshot() -> MailSnapshot {
        inspect().snapshot
    }

    private static func validate(_ summary: ReminderSummary?) -> ReminderSummary? {
        guard let summary, summary.asOf.timeIntervalSince1970 >= 1_577_836_800,
              summary.count <= 9_007_199_254_740_991 else { return nil }
        return summary.replacing(nil)
    }

    private static func readReminder() throws -> ReminderSummary? {
        #if os(macOS)
        return validate(try SharedVault.read(ReminderSummary.self, reminderKey))
        #else
        guard let data = NSUbiquitousKeyValueStore.default.data(forKey: reminderKey),
              data.count <= 1024 else { return nil }
        return validate(try JSONDecoder().decode(ReminderSummary.self, from: data))
        #endif
    }

    #if os(macOS)
    static func publish(_ summary: ReminderSummary, sync: Bool) throws {
        guard let valid = validate(summary) else {
            throw MailFailure(message: "Invalid Remind Me reading.")
        }
        let prior = try readReminder()
        guard let selected = valid.replacing(prior) else { return }
        if selected != prior { try SharedVault.write(selected, reminderKey) }
        #if !INBOXRELAY_STANDALONE
        if sync {
            // The only cloud payload is count, reading time, and partial flag.
            let data = try JSONEncoder().encode(selected)
            NSUbiquitousKeyValueStore.default.set(data, forKey: reminderKey)
        }
        #endif
    }

    static func stopSharing() {
        #if !INBOXRELAY_STANDALONE
        NSUbiquitousKeyValueStore.default.removeObject(forKey: reminderKey)
        #endif
    }

    static func forgetReminders(sync: Bool) throws {
        if sync { stopSharing() }
        try SharedVault.remove(reminderKey)
    }
    #endif

    #if !INBOXRELAY_STANDALONE
    private static let checkInKey = "archiveCheckIn.v1"

    #if os(macOS)
    static func shareCheckIn(_ sample: RelayCheckIn?) {
        let store = NSUbiquitousKeyValueStore.default
        guard let sample else {
            store.removeObject(forKey: checkInKey)
            return
        }
        if let bytes = try? JSONEncoder().encode(sample) {
            store.set(bytes, forKey: checkInKey)
        }
    }
    #else
    static func archiveCheckIn() -> RelayCheckIn? {
        RelayCheckIn.decode(NSUbiquitousKeyValueStore.default.data(forKey: checkInKey))
    }
    #endif
    #endif

    // Call at app launch only. iCloud propagates subsequent changes on its own.
    static func synchronize() {
        #if !INBOXRELAY_STANDALONE
        _ = NSUbiquitousKeyValueStore.default.synchronize()
        #endif
    }
}
