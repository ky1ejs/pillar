import Foundation
import WebKit

/// Fetches one remote image the mail's check approved (FR-25, decision 0069). Tests serve bytes through it.
protocol RemoteImageFetching: Sendable {
    /// The bytes at `url` and their MIME type. Throws for a URL `RemoteImages.allows` refuses, and for any failure.
    func image(at url: URL, trackers: TrackerHosts) async throws -> (data: Data, mimeType: String)
}

/// The app's own fetch of a remote image: over https only, never from a tracker host, with no cookie, credential
/// or cache, no `Referer`, and a `User-Agent` that doesn't name the app. A redirect is followed only to an https
/// URL at an unlisted host, so a tracker host is refused here as well as by the check.
struct RemoteImageFetcher: RemoteImageFetching {
    static let shared = RemoteImageFetcher()

    enum Failure: Error, Equatable {
        /// Not https, or at a tracker host.
        case refused
        /// The server answered with something other than a 2xx response.
        case status(Int)
    }

    /// A browser's generic first word, not the app's name and build, which URLSession sends by default.
    static let userAgent = "Mozilla/5.0"

    /// The session's settings: nothing stored or sent from a store, and no cache.
    static var configuration: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.timeoutIntervalForRequest = 30
        return configuration
    }

    private let session = URLSession(configuration: configuration)

    /// The request for `url`: no cookies, the generic agent, images only.
    static func request(for url: URL) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 30)
        request.httpShouldHandleCookies = false
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("image/*", forHTTPHeaderField: "Accept")
        return request
    }

    func image(at url: URL, trackers: TrackerHosts) async throws -> (data: Data, mimeType: String) {
        guard RemoteImages.allows(url, trackers: trackers) else { throw Failure.refused }
        let (data, response) = try await session.data(for: Self.request(for: url), delegate: Policy(trackers: trackers))
        guard let http = response as? HTTPURLResponse else { throw Failure.status(0) }
        guard (200..<300).contains(http.statusCode) else { throw Failure.status(http.statusCode) }
        guard let final = http.url, RemoteImages.allows(final, trackers: trackers) else { throw Failure.refused }
        return (data, http.mimeType ?? "application/octet-stream")
    }

    /// Each request's redirects and challenges: a redirect goes ahead only to a URL `RemoteImages.allows`, with the
    /// app's own headers again; a challenge other than the server's certificate is cancelled.
    private final class Policy: NSObject, URLSessionTaskDelegate, Sendable {
        let trackers: TrackerHosts

        init(trackers: TrackerHosts) {
            self.trackers = trackers
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? {
            guard let url = request.url, RemoteImages.allows(url, trackers: trackers) else { return nil }
            return RemoteImageFetcher.request(for: url)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge)
            async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
            challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
                ? (.performDefaultHandling, nil) : (.cancelAuthenticationChallenge, nil)
        }
    }
}

/// Answers a mail web view's `pillar-image:` requests (decision 0069). A token exists only once the check approved
/// its image, and only for the load it was issued in, so a URL the mail wrote itself, or one from an earlier load,
/// fails at once with no connection. An approved token's image is fetched in the app (`RemoteImageFetching`). The
/// load's hold request stays open until the check is done.
@MainActor
final class RemoteImageSchemeHandler: NSObject, WKURLSchemeHandler {
    private let fetcher: any RemoteImageFetching
    /// The current load's tracker list, which every fetch is checked against again.
    private(set) var trackers = TrackerHosts(text: "")
    /// The current load's approved URLs by token, and the token issued for each URL.
    private var approved: [String: URL] = [:]
    private var tokens: [URL: String] = [:]
    private var hold: String?
    private var held: [ObjectIdentifier: any WKURLSchemeTask] = [:]
    /// Requests being fetched, by the task WebKit gave. WebKit's `stop` removes one, after which it gets nothing.
    private var running: [ObjectIdentifier: Task<Void, Never>] = [:]

    init(fetcher: any RemoteImageFetching) {
        self.fetcher = fetcher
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
        guard let url, let remote = approved[token] else {
            urlSchemeTask.didFailWithError(URLError(.resourceUnavailable))
            return
        }
        let fetcher = fetcher, trackers = trackers
        running[key] = Task { [weak self] in
            let result: Result<(data: Data, mimeType: String), any Error>
            do {
                result = .success(try await fetcher.image(at: remote, trackers: trackers))
            } catch {
                result = .failure(error)
            }
            guard let self, running.removeValue(forKey: key) != nil else { return }
            switch result {
            case .success(let image):
                urlSchemeTask.didReceive(URLResponse(
                    url: url, mimeType: image.mimeType, expectedContentLength: image.data.count, textEncodingName: nil))
                urlSchemeTask.didReceive(image.data)
                urlSchemeTask.didFinish()
            case .failure(let error):
                urlSchemeTask.didFailWithError(error)
            }
        }
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {
        let key = ObjectIdentifier(urlSchemeTask)
        held.removeValue(forKey: key)
        running.removeValue(forKey: key)?.cancel()
    }
}
