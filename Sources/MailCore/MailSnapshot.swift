import Foundation

public struct Counts: Codable, Sendable, Equatable {
    public let inbox: Int
    public let drafts: Int
    public let unread: Int
    public let asOf: Date
    /// Missing on pre-0.4 caches and when the optional query is off or unavailable.
    public let flagged: Int?

    public init(inbox: Int, drafts: Int, unread: Int, asOf: Date, flagged: Int? = nil) {
        self.inbox = inbox
        self.drafts = drafts
        self.unread = unread
        self.asOf = asOf
        self.flagged = flagged
    }

    /// A clock correction can put either the initial reading or a later
    /// refresh in the future. Compare only readings within the allowed skew.
    func replacing(_ prior: Self?, now: Date = Date()) -> Self? {
        let cutoff = now.addingTimeInterval(60)
        let validPrior = prior.flatMap { $0.asOf <= cutoff ? $0 : nil }
        guard asOf <= cutoff else { return validPrior }
        if let validPrior, validPrior.asOf > asOf { return validPrior }
        return self
    }
}

/// The only payload eligible for the private reminder bridge.
public struct ReminderSummary: Codable, Sendable, Equatable {
    public let count: Int
    public let asOf: Date
    public let partial: Bool

    public init(count: Int, asOf: Date, partial: Bool) {
        self.count = count
        self.asOf = asOf
        self.partial = partial
    }

    public func replacing(_ prior: Self?, now: Date = Date()) -> Self? {
        guard asOf <= now.addingTimeInterval(60), count >= 0,
              !partial || count > 0 else { return prior }
        if let prior, prior.asOf > asOf { return prior }
        return self
    }
}

/// Expiration of one data source must never reset the other to zero.
public struct MailSnapshot: Equatable, Sendable {
    public let inbox, drafts, unread, reminderCount, flagged: Int?
    public let mailDate, reminderDate: Date?
    public let reminderPartial: Bool

    public init(mail: Counts?, reminder: ReminderSummary?, now: Date = Date()) {
        let fresh = reminder?.replacing(nil, now: now)
        inbox = mail?.inbox
        drafts = mail?.drafts
        unread = mail?.unread
        flagged = mail?.flagged
        mailDate = mail?.asOf
        reminderCount = fresh?.count
        reminderDate = fresh?.asOf
        reminderPartial = fresh?.partial ?? false
    }
}

/// The app can be used without installing the widget. Reuse a recent
/// reading on activation and limit retries while offline or switching apps.
struct MailRefreshPolicy {
    private var lastAttempt: Date?
    private var pendingActivation = false

    mutating func recordAttempt(at now: Date = Date()) {
        lastAttempt = now
        pendingActivation = false
    }

    mutating func cancelled() {
        // A phase change can cancel a request before any response exists.
        // Keep actual transport failures on the normal backoff.
        lastAttempt = nil
        pendingActivation = true
    }

    mutating func due(connected: Bool, mailDate: Date?, activating: Bool,
                      busy: Bool, now: Date = Date()) -> Bool {
        if activating { pendingActivation = true }
        if !connected || mailDate.map({ (-60..<60).contains(now.timeIntervalSince($0)) }) == true {
            pendingActivation = false
        }
        return !busy && shouldRefresh(connected: connected, mailDate: mailDate,
                                      activating: pendingActivation, now: now)
    }

    func shouldRefresh(connected: Bool, mailDate: Date?, activating: Bool, now: Date = Date()) -> Bool {
        guard connected else { return false }
        if let lastAttempt, (0..<60).contains(now.timeIntervalSince(lastAttempt)) { return false }
        guard let mailDate else { return true }
        let age = now.timeIntervalSince(mailDate)
        return age < -60 || age >= (activating ? 60 : 900)
    }
}

/// Optional, read-only Mac heartbeat. No account, addresses, counts, source
/// names, error strings, message data or commands are part of the format.
struct RelayCheckIn: Codable, Equatable, Sendable {
    enum State: String, Codable, Sendable {
        case checked, catchingUp, needsAttention, paused
    }

    let state: State
    let asOf: Date

    static func decode(_ data: Data?, now: Date = Date()) -> Self? {
        guard let data, data.count <= 256,
              let sample = try? JSONDecoder().decode(Self.self, from: data),
              sample.asOf.timeIntervalSince1970 >= 1_577_836_800,
              sample.asOf <= now.addingTimeInterval(60) else { return nil }
        return sample
    }

    func isStale(at now: Date) -> Bool {
        now.timeIntervalSince(asOf) >= 600 || asOf > now.addingTimeInterval(60)
    }
}
