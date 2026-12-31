import Foundation

public struct Counts: Codable, Sendable, Equatable {
    public let inbox: Int
    public let drafts: Int
    public let unread: Int
    public let asOf: Date
    public init(inbox: Int, drafts: Int, unread: Int, asOf: Date) {
        self.inbox = inbox
        self.drafts = drafts
        self.unread = unread
        self.asOf = asOf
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
    public let inbox, drafts, unread, reminderCount: Int?
    public let mailDate, reminderDate: Date?
    public let reminderPartial: Bool

    public init(mail: Counts?, reminder: ReminderSummary?, now: Date = Date()) {
        let fresh = reminder?.replacing(nil, now: now)
        inbox = mail?.inbox
        drafts = mail?.drafts
        unread = mail?.unread
        mailDate = mail?.asOf
        reminderCount = fresh?.count
        reminderDate = fresh?.asOf
        reminderPartial = fresh?.partial ?? false
    }
}
