import Foundation
import PillarStore

/// What a Gmail call can fail with, besides a `URLError` from the network and `AccessTokenError.refreshUnavailable`
/// from the token provider, which pass through.
public enum GmailError: Error, Sendable, Equatable {
    /// Gmail answered 401, or the token provider has no account: the user has to sign in again.
    case needsSignIn
    /// Gmail answered 404: the thread or message is gone, or `history.list`'s start history id is too old.
    case notFound
    /// Any other status that isn't a success, including a retryable status that outlasted the retries, with Gmail's
    /// machine-readable reason when its body gave one (`GmailErrorReason`: codes only, never Gmail's message text).
    case http(status: Int, reason: GmailErrorReason? = nil)
    /// The response wasn't HTTP, or its body didn't decode.
    case invalidResponse

    /// The HTTP status of an `http` error, whatever its reason.
    public var status: Int? {
        if case .http(let status, _) = self { status } else { nil }
    }
}

/// A Gmail API client for the calls the sync engine and the send service make, on `URLSession`.
///
/// Every call goes under `baseURL` with the provider's token. A read or label mutation that answers 429, 5xx or a
/// rate-limit 403 is retried with backoff (or after the response's `Retry-After`, when it gives seconds), up to
/// `RetryPolicy.maxAttempts` tries in all. A send makes one POST. The sender owns any later attempt so it
/// can check Sent for the message first.
public struct GmailClient: Sendable {
    /// The signed-in user's mailbox in the Gmail API.
    public static let defaultBaseURL = URL(string: "https://gmail.googleapis.com/gmail/v1/users/me/")!

    public struct RetryPolicy: Sendable {
        /// Tries per call, the first included.
        public var maxAttempts: Int
        /// The wait before the first retry. Each later wait doubles, up to `maxDelay`.
        public var initialDelay: Duration
        public var maxDelay: Duration
        /// Waits between tries. Tests pass one that records the delay and returns at once.
        public var sleep: @Sendable (Duration) async throws -> Void

        public init(
            maxAttempts: Int = 5,
            initialDelay: Duration = .seconds(1),
            maxDelay: Duration = .seconds(30),
            sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
        ) {
            self.maxAttempts = maxAttempts
            self.initialDelay = initialDelay
            self.maxDelay = maxDelay
            self.sleep = sleep
        }
    }

    private let baseURL: URL
    private let session: URLSession
    private let tokens: any AccessTokenProvider
    let retry: RetryPolicy

    /// - Parameter baseURL: the mailbox's API root, ending in `/`. Tests point it at a fake.
    public init(
        tokens: any AccessTokenProvider,
        baseURL: URL = GmailClient.defaultBaseURL,
        session: URLSession = .shared,
        retry: RetryPolicy = RetryPolicy()
    ) {
        self.tokens = tokens
        self.baseURL = baseURL
        self.session = session
        self.retry = retry
    }

    // MARK: Calls

    /// `users.getProfile`: the mailbox's current history id.
    public func profile() async throws -> GmailProfile {
        try await get("profile")
    }

    /// `labels.list`.
    public func labels() async throws -> [GmailLabel] {
        let list: GmailLabelList = try await get("labels")
        return list.labels ?? []
    }

    /// Uses the same Gmail label and thread operation as the service's scheduler.
    func setSnoozed(threadID: String, snoozed: Bool) async throws -> Label? {
        func existingLabel() async throws -> GmailLabel? {
            try await labels().first {
                $0.type == "user" && $0.name.caseInsensitiveCompare(Label.snoozedName) == .orderedSame
            }
        }
        var snoozedLabel = try await existingLabel()
        if snoozed, snoozedLabel == nil {
            do {
                let body = try JSONEncoder().encode(["name": Label.snoozedName])
                snoozedLabel = try await call("labels", method: "POST", body: body, retrying: .refusalsOnly)
            } catch let error as GmailError {
                guard case .http(status: 409, reason: _) = error,
                      let existing = try await existingLabel() else { throw error }
                snoozedLabel = existing
            }
        }
        let snoozedLabels = snoozedLabel.map { [$0.id] } ?? []
        let body = try JSONEncoder().encode([
            "addLabelIds": snoozed ? snoozedLabels : [Label.inboxID],
            "removeLabelIds": snoozed ? [Label.inboxID] : snoozedLabels,
        ])
        do {
            _ = try await request("threads/\(threadID)/modify", method: "POST", body: body, retrying: .all)
        } catch GmailError.notFound {
            // The service can still retire an earlier schedule for a thread Gmail has deleted.
        }
        return snoozedLabel?.storeLabel
    }

    /// `messages.batchModify`: changes the same labels on each distinct message, in batches of at most 1,000.
    /// If a batch fails, earlier batches may already have succeeded. Reapplying the same label change is safe.
    func batchModify(messageIDs: [String], addLabelIDs: [String], removeLabelIDs: [String]) async throws {
        guard !messageIDs.isEmpty, !addLabelIDs.isEmpty || !removeLabelIDs.isEmpty else { return }
        var seen = Set<String>()
        let ids = messageIDs.filter { seen.insert($0).inserted }
        let limit = 1_000
        for start in stride(from: 0, to: ids.count, by: limit) {
            let body = GmailBatchModifyRequest(
                ids: Array(ids[start..<min(start + limit, ids.count)]),
                addLabelIds: addLabelIDs,
                removeLabelIds: removeLabelIDs
            )
            _ = try await request("messages/batchModify", method: "POST", body: try JSONEncoder().encode(body),
                                  retrying: .all)
        }
    }

    /// Moves one exact message to Trash using the gmail.modify scope.
    func trash(messageID: String) async throws {
        _ = try await request("messages/\(messageID)/trash", method: "POST", body: nil, retrying: .all)
    }

    /// `settings.sendAs.list`: the addresses the account can send from, the primary one included.
    public func sendAs() async throws -> [GmailSendAs] {
        let list: GmailSendAsList = try await get("settings/sendAs")
        return list.sendAs ?? []
    }

    /// `threads.list` for the inbox, one page.
    public func inboxThreads(pageToken: String?, maxResults: Int) async throws -> GmailThreadList {
        try await get("threads", [
            URLQueryItem(name: "labelIds", value: "INBOX"),
            URLQueryItem(name: "maxResults", value: String(maxResults)),
        ] + pageQuery(pageToken))
    }

    /// `threads.list` with Gmail search query `query`, the user's text as typed, one page, newest first (decision
    /// 0070). No label filter, so it looks through all of the mail but Trash and Spam, which Gmail leaves out of a
    /// search by default. Paged like `inboxThreads`.
    public func searchThreads(query: String, pageToken: String?, maxResults: Int) async throws -> GmailThreadList {
        try await get("threads", [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "maxResults", value: String(maxResults)),
        ] + pageQuery(pageToken))
    }

    /// `threads.get`: every message of the thread, with headers and labels, and with body parts in `.full`.
    public func thread(id: String, format: MessageFormat = .full) async throws -> GmailThread {
        try await get("threads/\(id)", [URLQueryItem(name: "format", value: format.rawValue)])
    }

    /// How much of each message `messages.get` and `threads.get` return.
    public enum MessageFormat: String, Sendable {
        /// Headers, labels and body parts.
        case full
        /// Headers and labels, no body.
        case metadata
    }

    /// `messages.get`.
    public func message(id: String, format: MessageFormat = .full) async throws -> GmailMessage {
        try await get("messages/\(id)", [URLQueryItem(name: "format", value: format.rawValue)])
    }

    /// `messages.get` for the message's `Authentication-Results` headers alone, in the order Gmail gives them.
    func authenticationResults(messageID: String) async throws -> [GmailMessagePart.Header] {
        let message: GmailMessage = try await get("messages/\(messageID)", [
            URLQueryItem(name: "format", value: MessageFormat.metadata.rawValue),
            URLQueryItem(name: "metadataHeaders", value: AuthenticationResults.headerName),
        ])
        return message.payload?.headers ?? []
    }

    /// `messages.attachments.get`: the bytes of the part of message `messageID` that Gmail keeps behind
    /// `attachmentID`. Throws `GmailError.notFound` when the message or the attachment is gone.
    public func attachment(messageID: String, attachmentID: String) async throws -> Data {
        let body: GmailAttachmentBody = try await get("messages/\(messageID)/attachments/\(attachmentID)")
        // An empty part may come with no data at all; a part with a size must bring its bytes.
        guard let data = Data(base64URLEncoded: body.data ?? ""), data.count > 0 || (body.size ?? 0) == 0 else {
            throw GmailError.invalidResponse
        }
        return data
    }

    /// `messages.send`: sends `raw`, a whole RFC 5322 message in base64url, into thread `threadID` when given.
    /// Returns the sent message's id and thread. A refusal due to a rate limit tells the sender when to try again.
    func send(
        raw: String, threadID: String?, beforeDispatch: (@Sendable () throws -> Void)? = nil
    ) async throws -> GmailSentMessage {
        var body: [String: String] = ["raw": raw]
        if let threadID { body["threadId"] = threadID }
        return try await call(
            "messages/send", method: "POST", body: try JSONEncoder().encode(body), retrying: .sendOnce,
            beforeDispatch: beforeDispatch)
    }

    /// `messages.list` with Gmail search query `query`, such as `rfc822msgid:<id>`: the first page of matches, at most
    /// `maxResults`.
    func messages(matching query: String, maxResults: Int = 10, labelID: String? = nil) async throws -> [GmailRef] {
        let list: GmailMessageList = try await get("messages", [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "maxResults", value: String(maxResults)),
        ] + (labelID.map { [URLQueryItem(name: "labelIds", value: $0)] } ?? []))
        return list.messages ?? []
    }

    /// `history.list` from `startHistoryID`, one page. Throws `GmailError.notFound` when the id is too old.
    public func history(startHistoryID: String, pageToken: String?, maxResults: Int) async throws -> GmailHistoryList {
        try await get("history", [
            URLQueryItem(name: "startHistoryId", value: startHistoryID),
            URLQueryItem(name: "maxResults", value: String(maxResults)),
        ] + pageQuery(pageToken))
    }

    // MARK: Transport

    private func pageQuery(_ pageToken: String?) -> [URLQueryItem] {
        pageToken.map { [URLQueryItem(name: "pageToken", value: $0)] } ?? []
    }

    struct SendRateLimit: Error, Equatable {
        let retryAfter: Duration?
    }

    /// Only thrown before handing the send to URLSession.
    struct SendCancelledBeforeDispatch: Error {}

    private enum Retrying {
        /// 429, 5xx and a rate-limit 403: for calls that are safe to repeat.
        case all
        /// Label creation retries only a definitive rate-limit refusal.
        case refusalsOnly
        /// A send reports even definitive refusals to its caller on the first attempt.
        case sendOnce
    }

    private func get<Response: Decodable>(_ path: String, _ query: [URLQueryItem] = []) async throws -> Response {
        try await call(path, query, retrying: .all)
    }

    private func call<Response: Decodable>(
        _ path: String, _ query: [URLQueryItem] = [], method: String = "GET", body: Data? = nil,
        retrying: Retrying, beforeDispatch: (@Sendable () throws -> Void)? = nil
    ) async throws -> Response {
        let data = try await request(
            path, query, method: method, body: body, retrying: retrying, beforeDispatch: beforeDispatch)
        do {
            return try JSONDecoder().decode(Response.self, from: data)
        } catch {
            throw GmailError.invalidResponse
        }
    }

    private func request(
        _ path: String, _ query: [URLQueryItem] = [], method: String, body: Data?,
        retrying: Retrying, beforeDispatch: (@Sendable () throws -> Void)? = nil
    ) async throws -> Data {
        var url = baseURL.appending(path: path)
        if !query.isEmpty { url.append(queryItems: query) }

        var attempt = 1
        var delay = retry.initialDelay
        while true {
            let token: String
            do {
                token = try await tokens.accessToken()
            } catch {
                if retrying == .sendOnce, (Task.isCancelled || error is CancellationError) {
                    throw SendCancelledBeforeDispatch()
                }
                if let tokenError = error as? AccessTokenError, tokenError == .needsSignIn {
                    throw GmailError.needsSignIn
                }
                throw error
            }
            var request = URLRequest(url: url)
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.httpMethod = method
            if let body {
                request.httpBody = body
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            }

            do {
                try Task.checkCancellation()
                try beforeDispatch?()
            } catch is CancellationError where retrying == .sendOnce {
                throw SendCancelledBeforeDispatch()
            }
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw GmailError.invalidResponse }
            switch http.statusCode {
            case 200..<300:
                return data
            case 401:
                throw GmailError.needsSignIn
            case 404:
                throw GmailError.notFound
            case let status where retrying == .sendOnce && isRateLimit(status, data):
                throw SendRateLimit(retryAfter: retryAfter(http))
            case let status where retrying != .sendOnce && attempt < retry.maxAttempts &&
                (isRateLimit(status, data) || (retrying == .all && (500..<600).contains(status))):
                try await retry.sleep(min(retryAfter(http) ?? delay, retry.maxDelay))
                attempt += 1
                delay = min(delay * 2, retry.maxDelay)
            case let status:
                var reason = GmailErrorReason.parse(data)
                reason?.retryAfter = retryAfter(http)
                throw GmailError.http(status: status, reason: reason)
            }
        }
    }

    /// Gmail also uses 403 with a reason code for per-user and per-project rate limits.
    private func isRateLimit(_ status: Int, _ body: Data) -> Bool {
        status == 429 || (status == 403 && GmailErrorReason.parse(body)?.kind == .rateLimited)
    }

    /// The response's `Retry-After`, when it is a number of seconds.
    private func retryAfter(_ response: HTTPURLResponse) -> Duration? {
        guard let value = response.value(forHTTPHeaderField: "Retry-After"), let seconds = Int(value), seconds >= 0
        else { return nil }
        return .seconds(seconds)
    }
}
