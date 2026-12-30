import Foundation
import Synchronization

public enum RemoteImagePart: Sendable {
    case response(mimeType: String, expectedLength: Int)
    case data(Data)
}

/// Fetches one remote image the mail's check approved (FR-25, decision 0069). Tests serve bytes through it.
public protocol RemoteImageFetching: Sendable {
    /// Delivers accepted headers and chunks while fetching. Returns the whole image only on completion.
    func image(at url: URL, trackers: TrackerHosts,
               receive: @MainActor @Sendable (RemoteImagePart) throws -> Void) async throws -> (data: Data, mimeType: String)
}

/// Where `RemoteImageFetcher` gets its answers: `URLSession` in the app, served bytes in tests.
public protocol RemoteImageTransport: Sendable {
    /// The answer to `request`, and its body. A redirect is followed only to a URL `RemoteImages.allows`, or handed
    /// back as the answer by a transport that follows none. An answer with a `Content-Encoding` is refused before any
    /// of its body is unpacked, unless the transport takes gzip and that is what it names: its body then comes unpacked. The
    /// body ends with `RemoteImageFetcher.Failure.tooLarge` once it passes the
    /// transport's limit, after the bytes within it.
    func open(_ request: URLRequest, trackers: TrackerHosts) async throws
        -> (response: URLResponse, body: AsyncThrowingStream<Data, any Error>)
}

/// The app's own fetch of a remote image: over https only, never from a tracker host, with no cookie, credential
/// or cache, no `Referer`, and a `User-Agent` that doesn't name the app. A redirect is followed only to an https
/// URL at an unlisted host, so a tracker host is refused here as well as by the check. Only an image type is
/// taken, sent as it is with no `Content-Encoding`, and no more than `byteLimit` bytes of it, within
/// `timeLimit` seconds, so no mail can fill the app's memory or hold a fetch open.
public struct RemoteImageFetcher: RemoteImageFetching {
    public static let shared = RemoteImageFetcher(transport: SessionTransport())

    /// The most bytes one image may have: 10 MB, far above any real mail image (decision 0069).
    package static let byteLimit = 10 * 1024 * 1024

    /// The longest one fetch may take, start to end, however steadily its host sends (decision 0069).
    package static let timeLimit: TimeInterval = 30

    package enum Failure: Error, Equatable {
        /// Not https, or at a tracker host.
        case refused
        /// The server did not answer with a complete representation.
        case status(Int)
        /// The answer's type isn't an image.
        case notAnImage
        /// The answer declared, or sent, more than `byteLimit` bytes.
        case tooLarge
        /// The answer came compressed, which would be unpacked to an unknown size before it could be counted.
        case encoded
        /// The network's proxy asked for a password, so the server was never reached.
        case proxyAuthentication
    }

    /// Whether `response` names a `Content-Encoding` other than `identity`, or than `gzip` if `takesGzip`.
    static func isEncoded(_ response: HTTPURLResponse, takesGzip: Bool = false) -> Bool {
        let encoding = (response.value(forHTTPHeaderField: "Content-Encoding") ?? "")
            .trimmingCharacters(in: .whitespaces).lowercased()
        return !encoding.isEmpty && encoding != "identity" && !(takesGzip && encoding == "gzip")
    }

    /// A browser's generic first word, not the app's name and build, which URLSession sends by default.
    static let userAgent = "Mozilla/5.0"

    /// The session's settings: nothing stored or sent from a store, and no cache.
    package static func configuration(timeLimit: TimeInterval = timeLimit) -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.timeoutIntervalForRequest = timeLimit
        configuration.timeoutIntervalForResource = timeLimit
        return configuration
    }

    let transport: any RemoteImageTransport

    init(transport: SessionTransport) { self.transport = transport }

    #if DEBUG
    /// Tests, the app's of its mail web view among them.
    public init(transport: any RemoteImageTransport) { self.transport = transport }
    #endif

    /// The request for `url`: no cookies, the generic agent, images only, sent as they are.
    package static func request(for url: URL, timeLimit: TimeInterval = timeLimit) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData,
                                 timeoutInterval: timeLimit)
        request.httpShouldHandleCookies = false
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("image/*", forHTTPHeaderField: "Accept")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        return request
    }

    public func image(at url: URL, trackers: TrackerHosts,
               receive: @MainActor @Sendable (RemoteImagePart) throws -> Void = { _ in }) async throws
        -> (data: Data, mimeType: String) {
        guard RemoteImages.allows(url, trackers: trackers) else { throw Failure.refused }
        let (response, body) = try await transport.open(Self.request(for: url), trackers: trackers)
        guard let http = response as? HTTPURLResponse else { throw Failure.status(0) }
        guard http.statusCode == 200, http.value(forHTTPHeaderField: "Content-Range") == nil else {
            throw Failure.status(http.statusCode)
        }
        guard let final = http.url, RemoteImages.allows(final, trackers: trackers) else { throw Failure.refused }
        guard let mimeType = http.mimeType?.lowercased(), mimeType.hasPrefix("image/") else { throw Failure.notAnImage }
        guard !Self.isEncoded(http) else { throw Failure.encoded }
        guard http.expectedContentLength <= Self.byteLimit else { throw Failure.tooLarge }
        let expectedLength = Int(http.expectedContentLength)
        try Task.checkCancellation()
        try await receive(.response(mimeType: mimeType, expectedLength: expectedLength))
        var data = Data()
        for try await chunk in body {
            try Task.checkCancellation()
            let count = data.count + chunk.count
            guard count <= Self.byteLimit else { throw Failure.tooLarge }
            guard expectedLength < 0 || count <= expectedLength else { throw URLError(.badServerResponse) }
            data.append(chunk)
            try await receive(.data(chunk))
        }
        try Task.checkCancellation()
        guard !data.isEmpty, expectedLength < 0 || data.count == expectedLength else {
            throw URLError(.networkConnectionLost)
        }
        return (data, mimeType)
    }

    /// The app's transport: an ephemeral `URLSession`. Its task's own delegate sees the answer before any of the body
    /// is unpacked, and refuses one with a `Content-Encoding`; it counts the body as it arrives and cancels the task
    /// once it passes `byteLimit`, so no more than that is ever held. The domain icons' requests use it with limits of
    /// their own, and follow redirects themselves (decision 0106).
    ///
    /// With `takesGzip`, `URLSession` unpacks a gzipped body whatever was asked for, and `byteLimit` counts what comes out. It
    /// hands over all that one read from the network unpacks to, so up to some 16 MB can be held before the count ends it
    /// (decision 0183).
    package struct SessionTransport: RemoteImageTransport {
        private let session: URLSession
        private let byteLimit: Int
        private let followsRedirects: Bool
        private let takesGzip: Bool

        package init(configuration: URLSessionConfiguration = RemoteImageFetcher.configuration(),
                     byteLimit: Int = RemoteImageFetcher.byteLimit, followsRedirects: Bool = true, takesGzip: Bool = false) {
            self.takesGzip = takesGzip
            session = URLSession(configuration: configuration)
            self.byteLimit = byteLimit
            self.followsRedirects = followsRedirects
        }

        package func open(_ request: URLRequest, trackers: TrackerHosts) async throws
            -> (response: URLResponse, body: AsyncThrowingStream<Data, any Error>) {
            let (body, continuation) = AsyncThrowingStream<Data, any Error>.makeStream()
            let task = session.dataTask(with: request)
            let policy = Policy(
                trackers: trackers, byteLimit: byteLimit, followsRedirects: followsRedirects, takesGzip: takesGzip,
                body: continuation)
            task.delegate = policy
            continuation.onTermination = { _ in task.cancel() }
            let response = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { answer in
                    policy.awaitAnswer(answer)
                    task.resume()
                }
            } onCancel: {
                task.cancel()
            }
            return (response, body)
        }
    }

    /// Each request's redirects, challenges, answer and body: a redirect goes ahead only to a URL
    /// `RemoteImages.allows`, with the app's own headers again; a challenge other than the server's certificate is
    /// cancelled; an encoded answer is cancelled before its body; the body is passed on until it passes `byteLimit`.
    private final class Policy: NSObject, URLSessionDataDelegate, Sendable {
        let trackers: TrackerHosts
        private let byteLimit: Int
        private let followsRedirects: Bool
        private let takesGzip: Bool
        private let body: AsyncThrowingStream<Data, any Error>.Continuation
        /// The caller waiting for the answer, and the body's bytes so far.
        private let state = Mutex<(answer: CheckedContinuation<URLResponse, any Error>?, count: Int)>((nil, 0))

        init(trackers: TrackerHosts, byteLimit: Int, followsRedirects: Bool, takesGzip: Bool,
             body: AsyncThrowingStream<Data, any Error>.Continuation) {
            self.trackers = trackers
            self.byteLimit = byteLimit
            self.followsRedirects = followsRedirects
            self.takesGzip = takesGzip
            self.body = body
        }

        func awaitAnswer(_ answer: CheckedContinuation<URLResponse, any Error>) {
            state.withLock { $0.answer = answer }
        }

        private func answer(_ result: Result<URLResponse, any Error>) {
            let answer = state.withLock { state in
                defer { state.answer = nil }
                return state.answer
            }
            answer?.resume(with: result)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? {
            guard followsRedirects, let url = request.url, RemoteImages.allows(url, trackers: trackers)
            else { return nil }
            return RemoteImageFetcher.request(for: url)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge)
            async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
            if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust {
                return (.performDefaultHandling, nil)
            }
            // Cancelling ends the request with the same error for a proxy as for a server, so the caller is told first.
            if challenge.protectionSpace.isProxy() { answer(.failure(Failure.proxyAuthentication)) }
            return (.cancelAuthenticationChallenge, nil)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse)
            async -> URLSession.ResponseDisposition {
            if let http = response as? HTTPURLResponse,
               RemoteImageFetcher.isEncoded(http, takesGzip: takesGzip) {
                answer(.failure(Failure.encoded))
                body.finish(throwing: Failure.encoded)
                return .cancel
            }
            answer(.success(response))
            return .allow
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            let count = state.withLock { state in
                state.count += data.count
                return state.count
            }
            guard count <= byteLimit else {
                // The part within the limit still counts for a reader that wants only the start, however large the chunk.
                let rest = byteLimit - (count - data.count)
                if rest > 0 { body.yield(data.prefix(rest)) }
                body.finish(throwing: Failure.tooLarge)
                dataTask.cancel()
                return
            }
            body.yield(data)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
            answer(.failure(error ?? URLError(.badServerResponse)))
            if let error { body.finish(throwing: error) } else { body.finish() }
        }
    }
}
