import ArchiveEngine
import ArchiveLedger
import Foundation
import MailCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The only write operations are a blob upload and Email/import. Use a
/// separate personal JMAP token with read/write Email access on the Mac.
public struct FastmailArchive: ArchiveDestination {
    public let accountID: String
    public let username: String
    private let api: URL
    private let upload: URL
    private let archiveID: String
    private let client: Client
    private let includeContactNames: Bool

    public enum Failure: LocalizedError {
        case token, mailboxes, network, rateLimit, invalidReply

        public var errorDescription: String? {
            switch self {
            case .token: return "Check the archive token and its read/write Email permission."
            case .mailboxes: return "Check that Fastmail has an Archive mailbox where you can read, add and mark messages as read."
            case .network: return "Fastmail is unavailable. Check your connection."
            case .rateLimit: return "Fastmail rate limit reached. Try again later."
            case .invalidReply: return "Could not verify Fastmail’s response."
            }
        }
    }

    public static func connect(token: String, includeContactNames: Bool = false) async throws -> FastmailArchive {
        let session = Network()
        return try await connect(token: token, includeContactNames: includeContactNames) {
            try await session.session.data(for: $0)
        }
    }

    typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)
    static func connect(token: String, includeContactNames: Bool = false,
                        transport: @escaping Transport) async throws -> FastmailArchive {
        let credential = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !credential.isEmpty, credential.utf8.allSatisfy({ (33...126).contains($0) })
        else { throw Failure.token }

        let client = Client(token: credential, transport: transport)
        let session: Discovery = try await client.request(URL(string: "https://api.fastmail.com/jmap/session")!)
        guard let account = session.primaryAccounts[Client.mail], validID(account),
              let personal = session.accounts[account], personal.isPersonal, !personal.isReadOnly,
              !session.username.isEmpty else { throw Failure.token }
        guard let api = try? Fastmail.endpoint(session.apiUrl),
              let template = session.uploadUrl, template.contains("{accountId}"),
              let upload = try? Fastmail.endpoint(template.replacingOccurrences(of: "{accountId}", with: account),
                                                  basePath: "/jmap/upload/" + account)
        else { throw Failure.invalidReply }

        let folders = try await client.call(api, "Mailbox/get", [
            "accountId": account, "properties": ["id", "role", "myRights"]
        ])
        // Resolve by role even if the mailbox has a localized or custom name.
        guard let list = folders.list, let archive = list.first(where: { $0.role == "archive" }),
              validID(archive.id), list.filter({ $0.role == "archive" || $0.id == archive.id }).count == 1,
              let rights = archive.myRights, rights.mayAddItems, rights.mayReadItems, rights.maySetSeen
        else { throw Failure.mailboxes }
        return FastmailArchive(accountID: account, username: session.username, api: api,
                               upload: upload, archiveID: archive.id, client: client,
                               includeContactNames: includeContactNames)
    }

    /// Filter text matching is server-defined. Fetch only identifiers and
    /// inspect the actual Message-ID before confirming any candidate.
    public func contains(_ event: ArchiveEvent) async throws -> Bool {
        let result = try await client.call(api, "Email/query", [
            "accountId": accountID, "collapseThreads": false,
            "filter": ["header": ["Message-ID", event.messageID]],
            "calculateTotal": true, "limit": 32
        ])
        guard let ids = result.ids, result.total == ids.count, ids.count <= 32,
              Set(ids).count == ids.count, ids.allSatisfy(validID) else { throw Failure.invalidReply }
        if ids.isEmpty { return false }
        return try await matches(event, ids)
    }

    private func matches(_ event: ArchiveEvent, _ ids: [String]) async throws -> Bool {
        let result = try await client.call(api, "Email/get", [
            "accountId": accountID, "ids": ids, "properties": ["id", "messageId"]
        ])
        guard let list = result.list, list.count == ids.count, Set(list.map(\.id)) == Set(ids),
              result.notFound?.isEmpty != false
        else { throw Failure.invalidReply }
        // RFC 8621 §4.1.2.5 drops the angle brackets.
        let wanted = String(event.messageID.dropFirst().dropLast())
        if list.contains(where: { $0.messageId == [wanted] }) { return true }
        // A fuzzy hit is safe to dismiss only when we can read its ID.
        // Otherwise leave the item queued for a fresh check before import.
        let invalid = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "<>"))
        for candidate in list {
            guard let values = candidate.messageId, values.count == 1,
                  let id = values.first, !id.isEmpty, id.rangeOfCharacter(from: invalid) == nil
            else { throw Failure.invalidReply }
        }
        return false
    }

    /// A timed-out upload can leave an unreferenced blob but cannot create
    /// mail. Once Email/import starts, a timeout requires reconciliation.
    public func store(_ item: ArchiveItem) async -> ArchiveLedger.Outcome {
        let expected = ArchiveItem(accountID: accountID, record: item.record)
        guard !Task.isCancelled, item.event == expected.event, item.threadID == expected.threadID,
              let message = ArchiveMessage(item, lookup: includeContactNames ? ContactNames.name(for:) : nil)
        else { return .failedBeforeWrite }
        let blob: Upload
        do {
            blob = try await client.request(upload, body: message.bytes, contentType: "message/rfc822")
            guard blob.accountId == accountID, validID(blob.blobId), blob.size == message.bytes.count,
                  !Task.isCancelled else { return .failedBeforeWrite }
        } catch { return .failedBeforeWrite }

        // Set both at creation so a copy never briefly appears as new mail.
        let copy: [String: Any] = [
            "blobId": blob.blobId, "mailboxIds": [archiveID: true],
            "keywords": ["$seen": true], "receivedAt": message.receivedAt
        ]
        do {
            let result = try await client.call(api, "Email/import", [
                "accountId": accountID, "emails": ["copy": copy]
            ])
            if let created = result.created?["copy"], validID(created.id), result.notCreated?["copy"] == nil {
                return .confirmed
            }
            guard result.created?["copy"] == nil, let refusal = result.notCreated?["copy"]
            else { return .ambiguous }
            if refusal.type == "alreadyExists" {
                guard let id = refusal.existingId, validID(id), (try? await matches(item.event, [id])) == true
                else { return .ambiguous }
                return .confirmed
            }
            // A permanent problem with this copy must not block every later
            // event. Park it for review. Account-wide issues such as quota
            // exhaustion remain queued for an automatic retry.
            if ["invalidEmail", "tooManyKeywords", "tooManyMailboxes", "tooLarge"].contains(refusal.type) {
                return .requiresReview
            }
            return .failedBeforeWrite
        } catch Failure.token { return .failedBeforeWrite }
          catch Failure.rateLimit { return .failedBeforeWrite }
          catch { return .ambiguous }
    }
}

private func validID(_ value: String) -> Bool {
    (1...255).contains(value.utf8.count) && value.utf8.allSatisfy {
        (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
    }
}

private struct Discovery: Decodable {
    struct Account: Decodable { let isPersonal, isReadOnly: Bool }
    let username: String
    let accounts: [String: Account]
    let primaryAccounts: [String: String]
    let apiUrl, uploadUrl: String?
}

private struct Upload: Decodable {
    let accountId, blobId: String
    let size: Int
}

private struct Reply: Decodable {
    struct Object: Decodable {
        struct Rights: Decodable { let mayAddItems, mayReadItems, maySetSeen: Bool }
        let id: String
        let role: String?
        let myRights: Rights?
        let messageId: [String]?
    }

    struct Refusal: Decodable {
        let type: String
        let existingId: String?
    }

    let accountId, type: String?
    let list: [Object]?
    let notFound: [String]?
    let ids: [String]?
    let total: Int?
    let created: [String: Object]?
    let notCreated: [String: Refusal]?
}

private struct Response: Decodable {
    struct Invocation: Decodable {
        let method: String
        let reply: Reply
        let tag: String

        init(from decoder: Decoder) throws {
            var parts = try decoder.unkeyedContainer()
            method = try parts.decode(String.self)
            reply = try parts.decode(Reply.self)
            tag = try parts.decode(String.self)
        }
    }
    let methodResponses: [Invocation]
}

private struct Client: Sendable {
    typealias Failure = FastmailArchive.Failure
    static let mail = "urn:ietf:params:jmap:mail"
    let token: String
    let transport: FastmailArchive.Transport

    func call(_ api: URL, _ method: String, _ arguments: [String: Any]) async throws -> Reply {
        let call: [Any] = [method, arguments, "relay"]
        let envelope: [String: Any] = [
            "using": ["urn:ietf:params:jmap:core", Self.mail], "methodCalls": [call]
        ]
        guard let bytes = try? JSONSerialization.data(withJSONObject: envelope)
        else { throw Failure.invalidReply }
        let response: Response = try await request(api, body: bytes)
        guard response.methodResponses.count == 1, let first = response.methodResponses.first,
              first.tag == "relay" else { throw Failure.invalidReply }
        if first.method == "error" {
            switch first.reply.type {
            case "accountNotFound", "accountNotSupported", "accountReadOnly", "forbidden": throw Failure.token
            case "rateLimit": throw Failure.rateLimit
            default: throw Failure.invalidReply
            }
        }
        guard first.method == method, let account = arguments["accountId"] as? String,
              first.reply.accountId == account else { throw Failure.invalidReply }
        return first.reply
    }

    func request<T: Decodable>(_ url: URL, body: Data? = nil,
                               contentType: String = "application/json") async throws -> T {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        if let body {
            request.httpMethod = "POST"
            request.setValue(contentType, forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }
        let (bytes, response): (Data, URLResponse)
        do { (bytes, response) = try await transport(request) }
        catch { throw Failure.network }
        guard let http = response as? HTTPURLResponse, http.url == url else { throw Failure.invalidReply }
        switch http.statusCode {
        case 200, 201: break
        case 401, 403: throw Failure.token
        case 429: throw Failure.rateLimit
        default: throw Failure.network
        }
        guard let object = try? JSONDecoder().decode(T.self, from: bytes) else { throw Failure.invalidReply }
        return object
    }
}

private final class Network: Sendable {
    private final class NoRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    let session: URLSession
    init() {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 30
        session = URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
    }
    deinit { session.invalidateAndCancel() }
}
