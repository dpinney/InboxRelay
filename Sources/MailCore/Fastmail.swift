import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct MailFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

public enum Fastmail {
    private static let core = "urn:ietf:params:jmap:core"
    private static let mail = "urn:ietf:params:jmap:mail"
    private static let discovery = URL(string: "https://api.fastmail.com/jmap/session")!
    typealias Transport = (URLRequest) async throws -> (Data, URLResponse)

    // Only the authenticated session may choose a regional host. Never
    // follow an HTTP redirect with a bearer token or an account identifier.
    private final class NoRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    public static func fetch(token: String, includeFlagged: Bool = false) async throws -> Counts {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 12
        let session = URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        return try await fetch(token: token, includeFlagged: includeFlagged) { try await session.data(for: $0) }
    }

    private struct SessionInfo: Decodable {
        let apiUrl: String?
        let primaryAccounts: [String: String]?
    }

    private struct Mailbox: Decodable {
        let id: String
        let role: String?
        let totalEmails: Int
        let unreadEmails: Int
    }

    private struct Payload: Decodable {
        let type: String?
        let accountId: String?
        let list: [Mailbox]?
        let total: Int?
    }

    private struct Invocation: Decodable {
        let method: String
        let payload: Payload
        let tag: String

        init(from decoder: Decoder) throws {
            var parts = try decoder.unkeyedContainer()
            method = try parts.decode(String.self)
            payload = try parts.decode(Payload.self)
            tag = try parts.decode(String.self)
        }
    }

    // A failed optional method must not invalidate a good Mailbox/get.
    // Decode the two positions independently, keeping their invocation tags.
    private struct Response: Decodable {
        private enum CodingKeys: CodingKey { case methodResponses, status }
        let primary: Invocation?
        let secondary: Invocation?
        let status: Int?

        init(from decoder: Decoder) throws {
            let object = try decoder.container(keyedBy: CodingKeys.self)
            status = try object.decodeIfPresent(Int.self, forKey: .status)
            var methods = try? object.nestedUnkeyedContainer(forKey: .methodResponses)
            primary = try? methods?.decode(Invocation.self)
            secondary = methods?.count == 2 ? try? methods?.decode(Invocation.self) : nil
        }
    }

    // Inspect the original bytes first, then reconstruct the URL from the
    // approved hostname and path. Exclude user info, escapes and queries.
    public static func endpoint(_ raw: String?, basePath: String = "/jmap/api") throws -> URL {
        let invalid = MailFailure(message: "Check API address")
        guard let raw, raw.utf8.count <= 283, raw.utf8.allSatisfy({ (33...126).contains($0) }),
              raw.prefix(8).lowercased() == "https://",
              let slash = raw.dropFirst(8).firstIndex(of: "/") else { throw invalid }
        let path = raw[slash...]
        var host = raw[raw.index(raw.startIndex, offsetBy: 8)..<slash].lowercased()
        if host.hasSuffix(":443") { host.removeLast(4) }
        guard path == basePath + "/" || path == basePath,
              host.count <= 253,
              host == "api.fastmail.com" || host.hasSuffix(".api.fastmail.com"),
              host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({ part in
                  (1...63).contains(part.count) && part.first != "-" && part.last != "-" &&
                  part.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" }
              }),
              let url = URL(string: "https://" + host + path) else { throw invalid }
        return url
    }

    private static func check(_ status: Int, stage: String) throws {
        switch status {
        case 200: return
        case 401, 403: throw MailFailure(message: "Check JMAP token")
        case 429: throw MailFailure(message: "Fastmail rate limit")
        case 300...599: throw MailFailure(message: "\(stage) HTTP \(status)")
        default: throw MailFailure(message: stage + " format")
        }
    }

    // Never expose transport errors, server text, URLs or JSON to the UI.
    private static func networkFailure(_ error: Error, stage: String) -> MailFailure {
        let label: String
        switch (error as? URLError)?.code {
        case .timedOut: label = stage + " timeout"
        case .notConnectedToInternet: label = "Offline"
        case .cannotFindHost, .dnsLookupFailed: label = stage + " DNS"
        case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
             .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid: label = stage + " TLS"
        case .userAuthenticationRequired: label = "Check JMAP token"
        case .dataNotAllowed, .noPermissionsToReadFile: label = stage + " blocked"
        default: label = stage + " network"
        }
        return MailFailure(message: label)
    }

    static func fetch(token: String, includeFlagged: Bool = false, transport: Transport) async throws -> Counts {
        let credential = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !credential.isEmpty, credential.utf8.allSatisfy({ (33...126).contains($0) })
        else { throw MailFailure(message: "Check JMAP token") }

        func request<T: Decodable>(_ url: URL, stage: String, body: [String: Any]? = nil) async throws -> T {
            try Task.checkCancellation()
            var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
            req.setValue("Bearer " + credential, forHTTPHeaderField: "Authorization")
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            req.setValue("no-store", forHTTPHeaderField: "Cache-Control")
            if let body {
                req.httpMethod = "POST"
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                guard let bytes = try? JSONSerialization.data(withJSONObject: body)
                else { throw MailFailure(message: stage + " arguments") }
                req.httpBody = bytes
            }
            let (data, reply): (Data, URLResponse)
            do { (data, reply) = try await transport(req) }
            catch { throw networkFailure(error, stage: stage) }
            guard let http = reply as? HTTPURLResponse, http.url == url
            else { throw MailFailure(message: stage + " mismatch") }
            try check(http.statusCode, stage: stage)
            guard let result = try? JSONDecoder().decode(T.self, from: data)
            else { throw MailFailure(message: stage + " format") }
            return result
        }

        let info: SessionInfo = try await request(discovery, stage: "Session")
        guard let account = info.primaryAccounts?[mail], !account.isEmpty
        else { throw MailFailure(message: "Check mail access") }
        let api = try endpoint(info.apiUrl)

        func call(_ method: String, _ arguments: [String: Any], _ tag: String) async throws -> (Payload, Int?) {
            let stage = tag == "counts" ? "Counts" : "Unread"
            var calls: [[Any]] = [[method, arguments, tag]]
            let flags = includeFlagged && tag == "counts"
            if flags {
                // Batch with mailbox totals. Ask only for a count and
                // avoid another network round trip, even on a slow link.
                let query: [String: Any] = [
                    "accountId": account, "limit": 0, "calculateTotal": true,
                    "collapseThreads": false, "filter": ["hasKeyword": "$flagged"]
                ]
                calls.append(["Email/query", query, "flags"])
            }
            let result: Response = try await request(api, stage: stage, body: [
                "using": [core, mail], "methodCalls": calls
            ])
            if let status = result.status { try check(status, stage: stage) }
            guard let response = result.primary, response.tag == tag
            else { throw MailFailure(message: stage + " format") }
            if response.method == "error" {
                let label: String
                switch response.payload.type {
                case "forbidden", "accountNotFound", "accountNotSupported", "accountReadOnly":
                    label = "Check mail access"
                case "rateLimit": label = "Fastmail rate limit"
                case "invalidArguments": label = stage + " arguments"
                default: label = stage + " JMAP error"
                }
                throw MailFailure(message: label)
            }
            guard response.method == method, response.payload.accountId == account
            else { throw MailFailure(message: stage + " mismatch") }
            guard flags, let extra = result.secondary,
                  extra.method == "Email/query", extra.tag == "flags",
                  extra.payload.accountId == account, let total = extra.payload.total,
                  (0...9_007_199_254_740_991).contains(total)
            else { return (response.payload, nil) }
            return (response.payload, total)
        }

        func mailbox(_ role: String, in list: [Mailbox]) throws -> Mailbox {
            let matching = list.filter { $0.role == role }
            guard matching.count == 1, let box = matching.first, !box.id.isEmpty
            else { throw MailFailure(message: "Check mailboxes") }
            guard box.unreadEmails >= 0, box.unreadEmails <= box.totalEmails,
                  box.totalEmails <= 9_007_199_254_740_991
            else { throw MailFailure(message: "Counts format") }
            return box
        }

        // A read or delivery between the two calls can invalidate the union.
        // Retry the pair once, never retry an HTTP, JMAP or format error.
        for _ in 0..<2 {
            // A slow follow-up query should not make an earlier mailbox
            // sample supersede a newer app or widget refresh.
            let asOf = Date()
            let (folders, flagged) = try await call("Mailbox/get", [
                "accountId": account, "properties": ["id", "role", "totalEmails", "unreadEmails"]
            ], "counts")
            guard let list = folders.list else { throw MailFailure(message: "Counts format") }
            let inbox = try mailbox("inbox", in: list)
            let drafts = try mailbox("drafts", in: list)
            guard inbox.id != drafts.id else { throw MailFailure(message: "Check mailboxes") }
            let unread = inbox.unreadEmails + drafts.unreadEmails
            func counts(_ unique: Int) -> Counts {
                Counts(inbox: inbox.totalEmails, drafts: drafts.totalEmails, unread: unique, asOf: asOf,
                       flagged: flagged)
            }
            guard inbox.unreadEmails > 0 && drafts.unreadEmails > 0 else { return counts(unread) }

            // Only overlapping unread sets need a union. Request no IDs.
            let conditions: [[String: Any]] = [
                ["operator": "OR", "conditions": [["inMailbox": inbox.id], ["inMailbox": drafts.id]]],
                ["notKeyword": "$seen"], ["notKeyword": "$draft"]
            ]
            let (union, _) = try await call("Email/query", [
                "accountId": account, "limit": 0, "calculateTotal": true, "collapseThreads": false,
                "filter": ["operator": "AND", "conditions": conditions]
            ], "unique")
            guard let total = union.total, (0...9_007_199_254_740_991).contains(total)
            else { throw MailFailure(message: "Unread format") }
            if total >= max(inbox.unreadEmails, drafts.unreadEmails), total <= unread {
                return counts(total)
            }
        }
        throw MailFailure(message: "Counts changed")
    }
}
