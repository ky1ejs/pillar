import Foundation
import PillarSync
import Synchronization
import WebKit

enum RemoteImagePart: Sendable {
    case response(mimeType: String, expectedLength: Int)
    case data(Data)
}

/// Fetches one remote image the mail's check approved (FR-25, decision 0069). Tests serve bytes through it.
protocol RemoteImageFetching: Sendable {
    /// Delivers accepted headers and chunks while fetching. Returns the whole image only on completion.
    func image(at url: URL, trackers: TrackerHosts,
               receive: @MainActor @Sendable (RemoteImagePart) throws -> Void) async throws -> (data: Data, mimeType: String)
}

/// Where `RemoteImageFetcher` gets its answers: `URLSession` in the app, served bytes in tests.
protocol RemoteImageTransport: Sendable {
    /// The answer to `request`, and its body. A redirect is followed only to a URL `RemoteImages.allows`, or handed
    /// back as the answer by a transport that follows none. An answer with a `Content-Encoding` is refused before any
    /// of its body is unpacked, and the body ends with `RemoteImageFetcher.Failure.tooLarge` once it passes the
    /// transport's limit.
    func open(_ request: URLRequest, trackers: TrackerHosts) async throws
        -> (response: URLResponse, body: AsyncThrowingStream<Data, any Error>)
}

/// The app's own fetch of a remote image: over https only, never from a tracker host, with no cookie, credential
/// or cache, no `Referer`, and a `User-Agent` that doesn't name the app. A redirect is followed only to an https
/// URL at an unlisted host, so a tracker host is refused here as well as by the check. Only an image type is
/// taken, sent as it is with no `Content-Encoding`, and no more than `byteLimit` bytes of it, within
/// `timeLimit` seconds, so no mail can fill the app's memory or hold a fetch open.
struct RemoteImageFetcher: RemoteImageFetching {
    static let shared = RemoteImageFetcher(transport: SessionTransport())

    /// The most bytes one image may have: 10 MB, far above any real mail image (decision 0069).
    static let byteLimit = 10 * 1024 * 1024

    /// The longest one fetch may take, start to end, however steadily its host sends (decision 0069).
    static let timeLimit: TimeInterval = 30

    enum Failure: Error, Equatable {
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

    /// Whether `response` names a `Content-Encoding` other than `identity`.
    static func isEncoded(_ response: HTTPURLResponse) -> Bool {
        let encoding = (response.value(forHTTPHeaderField: "Content-Encoding") ?? "")
            .trimmingCharacters(in: .whitespaces).lowercased()
        return !encoding.isEmpty && encoding != "identity"
    }

    /// A browser's generic first word, not the app's name and build, which URLSession sends by default.
    static let userAgent = "Mozilla/5.0"

    /// The session's settings: nothing stored or sent from a store, and no cache.
    static func configuration(timeLimit: TimeInterval = timeLimit) -> URLSessionConfiguration {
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

    /// The request for `url`: no cookies, the generic agent, images only, sent as they are.
    static func request(for url: URL, timeLimit: TimeInterval = timeLimit) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData,
                                 timeoutInterval: timeLimit)
        request.httpShouldHandleCookies = false
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("image/*", forHTTPHeaderField: "Accept")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        return request
    }

    func image(at url: URL, trackers: TrackerHosts,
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
    struct SessionTransport: RemoteImageTransport {
        private let session: URLSession
        private let byteLimit: Int
        private let followsRedirects: Bool

        init(configuration: URLSessionConfiguration = RemoteImageFetcher.configuration(),
             byteLimit: Int = RemoteImageFetcher.byteLimit, followsRedirects: Bool = true) {
            session = URLSession(configuration: configuration)
            self.byteLimit = byteLimit
            self.followsRedirects = followsRedirects
        }

        func open(_ request: URLRequest, trackers: TrackerHosts) async throws
            -> (response: URLResponse, body: AsyncThrowingStream<Data, any Error>) {
            let (body, continuation) = AsyncThrowingStream<Data, any Error>.makeStream()
            let task = session.dataTask(with: request)
            let policy = Policy(
                trackers: trackers, byteLimit: byteLimit, followsRedirects: followsRedirects, body: continuation)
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
        private let body: AsyncThrowingStream<Data, any Error>.Continuation
        /// The caller waiting for the answer, and the body's bytes so far.
        private let state = Mutex<(answer: CheckedContinuation<URLResponse, any Error>?, count: Int)>((nil, 0))

        init(trackers: TrackerHosts, byteLimit: Int, followsRedirects: Bool,
             body: AsyncThrowingStream<Data, any Error>.Continuation) {
            self.trackers = trackers
            self.byteLimit = byteLimit
            self.followsRedirects = followsRedirects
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
            if let http = response as? HTTPURLResponse, RemoteImageFetcher.isEncoded(http) {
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

/// Answers a mail web view's `pillar-image:` requests (decision 0069). A token exists only once the check approved
/// its image, and only for the load it was issued in, so a URL the mail wrote itself, or one from an earlier load,
/// fails at once with no connection. An approved token's image is fetched in the app (`RemoteImageFetching`),
/// when `RemoteImageFetchSlots` has a place for it. The load's hold request stays open until the check is done.
@MainActor
final class RemoteImageSchemeHandler: NSObject, WKURLSchemeHandler {
    private let fetcher: any RemoteImageFetching
    private let slots: RemoteImageFetchSlots
    private let page = UUID()
    private let cache: RemoteImageCache?
    private let cacheGeneration: Int?
    /// The current load's tracker list, which every fetch is checked against again.
    private(set) var trackers = TrackerHosts(text: "")
    /// The current load's approved URLs by token, and the token issued for each URL.
    private var approved: [String: URL] = [:]
    private var tokens: [URL: String] = [:]
    private var hold: String?
    private var held: [ObjectIdentifier: any WKURLSchemeTask] = [:]
    /// Requests being fetched, by the task WebKit gave, with their place in `slots`. WebKit's `stop` removes one,
    /// after which it gets nothing.
    private var running: [ObjectIdentifier: Task<Void, Never>] = [:]
    /// Each request's place in `slots`, held or waited for, by the task WebKit gave.
    private var places: [ObjectIdentifier: UUID] = [:]

    init(fetcher: any RemoteImageFetching, slots: RemoteImageFetchSlots, cache: RemoteImageCache?) {
        self.fetcher = fetcher
        self.slots = slots
        self.cache = cache
        cacheGeneration = cache?.generation
    }

    /// A new load of the mail: every earlier token stops working, and the new load's hold token is returned.
    func begin(trackers: TrackerHosts) -> String {
        release()
        self.trackers = trackers
        approved = [:]
        tokens = [:]
        let token = Self.newToken()
        hold = token
        return token
    }

    /// The token for an approved URL in this load, the same one each time the URL comes up.
    func token(for url: URL) -> String {
        if let token = tokens[url] { return token }
        let token = Self.newToken()
        tokens[url] = token
        approved[token] = url
        return token
    }

    func knownDimensions(for urls: [URL]) async -> [URL: RemoteImageCache.ImageDimensions] {
        guard !urls.isEmpty, let cache, let cacheGeneration else { return [:] }
        let hints = await cache.knownDimensions(for: urls, generation: cacheGeneration)
        return cache.generation == cacheGeneration ? hints : [:]
    }

    /// The check is done: the hold request ends, and nothing more is held this load.
    func release() {
        hold = nil
        let waiting = held
        held = [:]
        for task in waiting.values { task.didFailWithError(URLError(.cancelled)) }
    }

    /// 128 random bits, in hex: no mail can guess one.
    private static func newToken() -> String {
        var generator = SystemRandomNumberGenerator()
        return (0..<2).map { _ in String(format: "%016llx", generator.next() as UInt64) }.joined()
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        let key = ObjectIdentifier(urlSchemeTask)
        let url = urlSchemeTask.request.url
        let token = url.map { String($0.absoluteString.drop { $0 != ":" }.dropFirst()) } ?? ""
        if let hold, token == hold {
            held[key] = urlSchemeTask
            return
        }
        guard let url, let remote = approved[token], RemoteImages.allows(remote, trackers: trackers) else {
            urlSchemeTask.didFailWithError(URLError(.resourceUnavailable))
            return
        }
        if let cache, let generation = cacheGeneration {
            running[key] = Task { [weak self] in
                let image = await cache.image(at: remote, generation: generation)
                guard let self, running.removeValue(forKey: key) != nil else { return }
                guard cache.generation == generation else {
                    urlSchemeTask.didFailWithError(CancellationError())
                    return
                }
                if let image {
                    serve(image, at: url, to: urlSchemeTask)
                } else {
                    fetch(remote, at: url, to: urlSchemeTask)
                }
            }
        } else {
            fetch(remote, at: url, to: urlSchemeTask)
        }
    }

    private func serve(_ image: (data: Data, mimeType: String), at url: URL, to task: any WKURLSchemeTask) {
        task.didReceive(URLResponse(
            url: url, mimeType: image.mimeType, expectedContentLength: image.data.count, textEncodingName: nil))
        task.didReceive(image.data)
        task.didFinish()
    }

    private func fetch(_ remote: URL, at url: URL, to urlSchemeTask: any WKURLSchemeTask) {
        let key = ObjectIdentifier(urlSchemeTask)
        let fetcher = fetcher, trackers = trackers, slots = slots, place = UUID()
        places[key] = place
        slots.wait(place, on: page) { [weak self] in
            guard let self, places[key] == place else { return false }
            running[key] = Task { [weak self] in
                let result: Result<(data: Data, mimeType: String)?, any Error>
                do {
                    let cache = self?.cache
                    let generation = self?.cacheGeneration
                    if let cache, let generation, cache.generation != generation { throw CancellationError() }
                    // Another page may have filled the cache while this request waited for a slot.
                    if let cache, let generation, let image = await cache.image(at: remote, generation: generation) {
                        guard cache.generation == generation else { throw CancellationError() }
                        result = .success(image)
                    } else {
                        try Task.checkCancellation()
                        if let cache, let generation, cache.generation != generation { throw CancellationError() }
                        let image = try await fetcher.image(at: remote, trackers: trackers) { [weak self] part in
                            try Task.checkCancellation()
                            guard self?.places[key] == place, cache?.generation == generation else {
                                throw CancellationError()
                            }
                            switch part {
                            case .response(let mimeType, let expectedLength):
                                urlSchemeTask.didReceive(URLResponse(url: url, mimeType: mimeType,
                                                                     expectedContentLength: expectedLength,
                                                                     textEncodingName: nil))
                            case .data(let chunk):
                                urlSchemeTask.didReceive(chunk)
                            }
                        }
                        try Task.checkCancellation()
                        if let cache, let generation {
                            try? await cache.store(image.data, mimeType: image.mimeType, at: remote, generation: generation)
                            guard cache.generation == generation else { throw CancellationError() }
                        }
                        result = .success(nil)
                    }
                } catch {
                    result = .failure(error)
                }
                slots.leave(place)
                guard let self, places[key] == place, running.removeValue(forKey: key) != nil else { return }
                places[key] = nil
                switch result {
                case .success(let image):
                    if let image {
                        serve(image, at: url, to: urlSchemeTask)
                    } else {
                        urlSchemeTask.didFinish()
                    }
                case .failure(let error):
                    urlSchemeTask.didFailWithError(error)
                }
            }
            return true
        }
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {
        let key = ObjectIdentifier(urlSchemeTask)
        held.removeValue(forKey: key)
        let task = running.removeValue(forKey: key)
        task?.cancel()
        if let place = places.removeValue(forKey: key), task == nil {
            slots.cancelWaiting(place, on: page)
        }
    }
}

/// The places for remote image fetches, shared by every mail page in the app (decision 0069): at most `limit`
/// run at once, whichever pages asked, so all fetches together hold at most `limit` times
/// `RemoteImageFetcher.byteLimit` in memory. Waiting pages take turns, oldest request first within each page.
@MainActor
final class RemoteImageFetchSlots {
    static let shared = RemoteImageFetchSlots(limit: 6)

    let limit: Int
    private var running: Set<UUID> = []
    private var waiting: [UUID: [(place: UUID, start: () -> Bool)]] = [:]
    private var turns: [UUID] = []

    #if DEBUG
    var waitingPages: Int { turns.count }
    #endif

    init(limit: Int) {
        self.limit = limit
    }

    /// Queues `place`; `start` runs once a place is free, and returns false if the request no longer wants it.
    func wait(_ place: UUID, on page: UUID, start: @escaping () -> Bool) {
        if waiting[page] == nil { turns.append(page) }
        waiting[page, default: []].append((place, start))
        startWaiting()
    }

    /// Removes a queued request. A cancelled running fetch keeps its slot until its task returns.
    func cancelWaiting(_ place: UUID, on page: UUID) {
        waiting[page]?.removeAll { $0.place == place }
        if waiting[page]?.isEmpty == true {
            waiting[page] = nil
            turns.removeAll { $0 == page }
        }
    }

    /// Frees a slot once its task returns.
    func leave(_ place: UUID) {
        if running.remove(place) != nil { startWaiting() }
    }

    private func startWaiting() {
        while running.count < limit, !turns.isEmpty {
            let page = turns.removeFirst()
            guard let next = waiting[page]?.removeFirst() else { continue }
            if waiting[page]?.isEmpty == true {
                waiting[page] = nil
            } else {
                turns.append(page)
            }
            running.insert(next.place)
            if !next.start() { running.remove(next.place) }
        }
    }
}
