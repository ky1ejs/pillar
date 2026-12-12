import Foundation

/// What a Gmail call can fail with, besides a `URLError` from the network and `AccessTokenError.refreshUnavailable`
/// from the token provider, which pass through.
public enum GmailError: Error, Sendable, Equatable {
    /// Gmail answered 401, or the token provider has no account: the user has to sign in again.
    case needsSignIn
    /// Gmail answered 404: the thread or message is gone, or `history.list`'s start history id is too old.
    case notFound
    /// Any other status that isn't a success, including a retryable status that outlasted the retries.
    case http(status: Int)
    /// The response wasn't HTTP, or its body didn't decode.
    case invalidResponse
}

/// A Gmail API client for the calls the sync engine makes, on `URLSession`.
///
/// Every call is a GET under `baseURL` with the provider's token. A 429, 5xx or rate-limit 403 is retried with backoff
/// (or after the response's `Retry-After`, when it gives seconds), up to `RetryPolicy.maxAttempts` tries in all.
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
    private let retry: RetryPolicy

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

    /// `threads.list` for the inbox, one page.
    public func inboxThreads(pageToken: String?, maxResults: Int) async throws -> GmailThreadList {
        try await get("threads", [
            URLQueryItem(name: "labelIds", value: "INBOX"),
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

    private func get<Response: Decodable>(_ path: String, _ query: [URLQueryItem] = []) async throws -> Response {
        var url = baseURL.appending(path: path)
        if !query.isEmpty { url.append(queryItems: query) }

        var attempt = 1
        var delay = retry.initialDelay
        while true {
            let token: String
            do {
                token = try await tokens.accessToken()
            } catch AccessTokenError.needsSignIn {
                throw GmailError.needsSignIn
            }
            var request = URLRequest(url: url)
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Accept")

            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw GmailError.invalidResponse }
            switch http.statusCode {
            case 200..<300:
                do {
                    return try JSONDecoder().decode(Response.self, from: data)
                } catch {
                    throw GmailError.invalidResponse
                }
            case 401:
                throw GmailError.needsSignIn
            case 404:
                throw GmailError.notFound
            case let status where isRetryable(status, data) && attempt < retry.maxAttempts:
                try await retry.sleep(min(retryAfter(http) ?? delay, retry.maxDelay))
                attempt += 1
                delay = min(delay * 2, retry.maxDelay)
            case let status:
                throw GmailError.http(status: status)
            }
        }
    }

    /// 429, 5xx, and a 403 whose reason is a rate limit: Gmail reports per-user and per-project rate limits as 403
    /// `rateLimitExceeded` or `userRateLimitExceeded`. Other 403s, such as a missing scope, are not retried.
    private func isRetryable(_ status: Int, _ body: Data) -> Bool {
        if status == 429 || (500..<600).contains(status) { return true }
        guard status == 403, let error = try? JSONDecoder().decode(GmailErrorBody.self, from: body) else { return false }
        return (error.error.errors ?? []).contains { ["rateLimitExceeded", "userRateLimitExceeded"].contains($0.reason) }
    }

    /// The response's `Retry-After`, when it is a number of seconds.
    private func retryAfter(_ response: HTTPURLResponse) -> Duration? {
        guard let value = response.value(forHTTPHeaderField: "Retry-After"), let seconds = Int(value), seconds >= 0
        else { return nil }
        return .seconds(seconds)
    }
}

/// Gmail's error body: `{"error": {"code": 403, "errors": [{"reason": "rateLimitExceeded", ...}], ...}}`.
private struct GmailErrorBody: Decodable {
    struct Detail: Decodable {
        var errors: [Reason]?
    }

    struct Reason: Decodable {
        var reason: String?
    }

    var error: Detail
}
