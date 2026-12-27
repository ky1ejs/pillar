import Foundation
import Network
import Synchronization
import Testing
@testable import Pillar

/// FR-25: which of a mail's remote image references load, judged from the facts the check reads from WebKit's DOM
/// (`RemoteImages.decide`), what the app's fetch sends (`RemoteImageFetcher`), and the tracker host list
/// (`TrackerHosts`). Fixtures on example.com; nothing here leaves the device: the app's transport is tested against a
/// listener on the loopback. `MailWebViewTests` runs the check
/// itself in a real web view.
struct RemoteImagesTests {
    private let trackers = TrackerHosts(["tracker.example", "t.example.com"])
    private let real = URL(string: "https://www.example.com/i.png")!

    private func image(_ url: URL? = nil, hidden: Bool = false, width: Double?, height: Double?,
                       srcset: [URL?] = [], sources: [Int] = []) -> RemoteImages.Reference {
        RemoteImages.Reference(kind: .image(hidden: hidden, width: width, height: height, sources: sources),
                               urls: [url ?? real] + srcset)
    }

    private func isPixel(_ reference: RemoteImages.Reference) -> Bool {
        RemoteImages.decide([reference], trackers: trackers)[0].isPixel
    }

    // MARK: Declared tiny

    /// Width and height both 0 or 1, or one of them 0 or 1 and the other not declared.
    @Test(arguments: [(1.0, 1.0), (0, 0), (1, nil), (nil, 0), (0.5, 1), (1, 0)] as [(Double?, Double?)])
    func declaredTinyIsAPixel(width: Double?, height: Double?) {
        #expect(isPixel(image(width: width, height: height)), "\(String(describing: width)) by \(String(describing: height))")
    }

    @Test(arguments: [(2.0, 2.0), (600, 1), (1, 600), (nil, nil), (390, 10), (16, 16), (10, nil)] as [(Double?, Double?)])
    func anythingElseIsNot(width: Double?, height: Double?) {
        #expect(!isPixel(image(width: width, height: height)), "\(String(describing: width)) by \(String(describing: height))")
    }

    /// A pixel loads nothing: none of its URLs is allowed, and nor are its picture's sources.
    @Test func aPixelAndItsSourcesLoadNothing() {
        let source = RemoteImages.Reference(kind: .source(width: nil, height: nil),
                                            urls: [URL(string: "https://www.example.com/a.gif")])
        let decisions = RemoteImages.decide([source, image(width: 1, height: 1, sources: [0])], trackers: trackers)
        #expect(decisions == [RemoteImages.Decision(isPixel: false, allowed: [nil]),
                              RemoteImages.Decision(isPixel: true, allowed: [nil])])
    }

    @Test func aRealImageAndItsSourcesLoad() {
        let a = URL(string: "https://www.example.com/a.png")!, b = URL(string: "https://www.example.com/b.png")!
        let source = RemoteImages.Reference(kind: .source(width: nil, height: nil), urls: [a])
        let decisions = RemoteImages.decide([source, image(width: 160, height: 48, srcset: [b], sources: [0])],
                                            trackers: trackers)
        #expect(decisions == [RemoteImages.Decision(isPixel: false, allowed: [a]),
                              RemoteImages.Decision(isPixel: false, allowed: [real, b])])
    }

    /// FR-25: a `<picture>` whose source declares 1 by 1 is a pixel, whatever its `<img>` declares, since WebKit
    /// lays the `<img>` out at the source's size; a source that just misses leaves it to the `<img>`.
    @Test func aTinySourceMakesItsPictureAPixel() {
        let a = URL(string: "https://www.example.com/a.gif")!
        let tiny = RemoteImages.Reference(kind: .source(width: 1, height: 1), urls: [a])
        let decisions = RemoteImages.decide([tiny, image(width: 600, height: 400, sources: [0])], trackers: trackers)
        #expect(decisions == [RemoteImages.Decision(isPixel: false, allowed: [nil]),
                              RemoteImages.Decision(isPixel: true, allowed: [nil])])
        let wide = RemoteImages.Reference(kind: .source(width: 600, height: 1), urls: [a])
        #expect(!RemoteImages.decide([wide, image(width: 600, height: 400, sources: [0])], trackers: trackers)[1].isPixel)
    }

    // MARK: Hidden

    @Test func hiddenIsAPixel() {
        #expect(isPixel(image(hidden: true, width: 300, height: 100)))
        #expect(!isPixel(image(hidden: false, width: 300, height: 100)))
    }

    // MARK: Tracker hosts and schemes

    @Test(arguments: [
        "https://tracker.example/o.gif", "https://open.tracker.example/o.gif", "http://TRACKER.EXAMPLE/o.gif",
        "https://a.b.t.example.com/o", "https://user@tracker.example:8443/o", "https://tracker.example./o",
    ])
    func aListedHostOrItsSubdomainIsAPixel(url: String) {
        #expect(isPixel(image(URL(string: url), width: 600, height: 200)), "\(url)")
        #expect(isPixel(image(width: 600, height: 200, srcset: [URL(string: url)])), "\(url) in srcset")
    }

    @Test(arguments: [
        "https://nottracker.example/o.gif", "https://tracker.example.evil.example/o",
        "https://example.com/t.example.com", "https://www.example.com/?u=tracker.example", "https://ttracker.example/o",
    ])
    func anyOtherHostIsNot(url: String) {
        #expect(!isPixel(image(URL(string: url), width: 600, height: 200)), "\(url)")
    }

    /// Only https at an unlisted host loads; http, `cid:`, the app's own scheme and anything WebKit couldn't
    /// resolve stay blocked. A CSS or `background` URL at a tracker host stays blocked, and its reference isn't a pixel.
    @Test func onlyHTTPSAtAnUnlistedHostIsAllowed() {
        let urls = ["https://www.example.com/a.png", "http://www.example.com/a.png", "cid:logo@example.com",
                    "pillar-image:0123", "https://tracker.example/b.png", "data:image/gif;base64,R0lGOD"]
            .map { URL(string: $0) } + [nil]
        let decision = RemoteImages.decide([RemoteImages.Reference(kind: .url, urls: urls)], trackers: trackers)[0]
        #expect(!decision.isPixel)
        #expect(decision.allowed == [urls[0]] + Array(repeating: nil, count: 6))
    }

    /// The check's message, as WebKit hands it over, read into references: JavaScript's `null` is `NSNull`.
    @Test func theChecksMessageIsRead() {
        let body: [Any] = [
            ["kind": "image", "urls": ["https://www.example.com/i.png", NSNull()], "hidden": false,
             "width": NSNumber(value: 1), "height": NSNull(), "sources": [NSNumber(value: 2)]],
            ["kind": "url", "urls": ["https://www.example.com/b.png"]],
            ["kind": "source", "urls": [], "width": NSNumber(value: 1), "height": NSNull()],
            "not a reference",
        ]
        #expect(RemoteImages.references(from: body) == [
            RemoteImages.Reference(kind: .image(hidden: false, width: 1, height: nil, sources: [2]), urls: [real, nil]),
            RemoteImages.Reference(kind: .url, urls: [URL(string: "https://www.example.com/b.png")]),
            RemoteImages.Reference(kind: .source(width: 1, height: nil), urls: []),
            RemoteImages.Reference(kind: .url, urls: []),
        ])
        #expect(RemoteImages.references(from: ["done": true]).isEmpty)
    }

    // MARK: The fetch

    /// FR-25: the app's fetch keeps no cookie, credential or cache, and sends no `Referer` and no `User-Agent`
    /// that names the app.
    @Test func theFetchSendsAndKeepsNothing() throws {
        let request = RemoteImageFetcher.request(for: real)
        #expect(request.value(forHTTPHeaderField: "User-Agent") == "Mozilla/5.0")
        #expect(request.value(forHTTPHeaderField: "Referer") == nil)
        #expect(request.value(forHTTPHeaderField: "Cookie") == nil)
        #expect(!request.httpShouldHandleCookies)
        #expect(request.cachePolicy == .reloadIgnoringLocalAndRemoteCacheData)
        #expect(request.value(forHTTPHeaderField: "Accept-Encoding") == "identity")
        let configuration = RemoteImageFetcher.configuration()
        #expect(configuration.timeoutIntervalForResource == 30, "A trickling host could hold a fetch open")
        #expect(configuration.timeoutIntervalForRequest == 30)
        #expect(configuration.urlCache == nil)
        #expect(configuration.httpCookieStorage == nil)
        #expect(configuration.urlCredentialStorage == nil)
        #expect(!configuration.httpShouldSetCookies)
        #expect(configuration.httpCookieAcceptPolicy == .never)
    }

    /// The fetch refuses http and tracker hosts itself, before any request.
    @Test(arguments: ["http://www.example.com/a.png", "https://t.example.com/o.gif", "https://open.tracker.example./o",
                      "cid:logo@example.com"])
    func theFetchRefusesWhatTheCheckWould(url: String) async {
        await #expect(throws: RemoteImageFetcher.Failure.refused) {
            try await RemoteImageFetcher.shared.image(at: URL(string: url)!, trackers: trackers)
        }
    }

    /// FR-25, decision 0069: an image is kept to `RemoteImageFetcher.byteLimit` bytes. A body that runs past it
    /// fails the image once the limit is passed, without reading the rest; one sent compressed, a declared length
    /// over it, and a type that isn't an image fail before any of the body is read.
    @Test func theFetchStopsAtTheByteLimit() async throws {
        let chunk = 65_536, limit = RemoteImageFetcher.byteLimit
        let mostChunks = limit / chunk + 1
        let endless = ServedBody(headers: ["Content-Type": "image/png"], chunk: chunk, chunks: 1_000)
        await #expect(throws: RemoteImageFetcher.Failure.tooLarge) {
            try await RemoteImageFetcher(transport: endless).image(at: real, trackers: trackers)
        }
        #expect(endless.read <= mostChunks, "Read \(endless.read) chunks of \(chunk) bytes")
        let compressed = ServedBody(headers: ["Content-Type": "image/png", "Content-Encoding": "gzip",
                                              "Content-Length": "20000"], chunk: chunk, chunks: 1_000)
        await #expect(throws: RemoteImageFetcher.Failure.encoded) {
            try await RemoteImageFetcher(transport: compressed).image(at: real, trackers: trackers)
        }
        #expect(compressed.read == 0)
        let declared = ServedBody(headers: ["Content-Type": "image/png", "Content-Length": "\(limit + 1)"],
                                  chunk: chunk, chunks: 1)
        await #expect(throws: RemoteImageFetcher.Failure.tooLarge) {
            try await RemoteImageFetcher(transport: declared).image(at: real, trackers: trackers)
        }
        #expect(declared.read == 0)
        let page = ServedBody(headers: ["Content-Type": "text/html"], chunk: chunk, chunks: 1)
        await #expect(throws: RemoteImageFetcher.Failure.notAnImage) {
            try await RemoteImageFetcher(transport: page).image(at: real, trackers: trackers)
        }
        #expect(page.read == 0)
    }

    /// An image under the limit comes through whole, with its type.
    @Test func anImageUnderTheLimitLoads() async throws {
        let body = ServedBody(headers: ["Content-Type": "IMAGE/PNG"], chunk: 1_000, chunks: 3)
        let image = try await RemoteImageFetcher(transport: body).image(at: real, trackers: trackers)
        #expect(image.data.count == 3_000)
        #expect(image.mimeType == "image/png")
    }

    /// FR-25: a body cut short cannot be mistaken for a complete image and kept on disk.
    @Test func aCutOffImageFails() async {
        let body = ServedBody(headers: ["Content-Type": "image/png", "Content-Length": "4000"],
                              chunk: 1000, chunks: 3)
        await #expect(throws: URLError(.networkConnectionLost)) {
            try await RemoteImageFetcher(transport: body).image(at: real, trackers: trackers)
        }
    }

    /// FR-25, decision 0069: the app's own transport asks for an image as it is, and refuses one sent with
    /// `Content-Encoding: gzip` before URLSession unpacks any of it: 24 MiB of zeros, under 30 KB on the wire,
    /// would otherwise be unpacked far past the limit before a reader could count it.
    @Test func theTransportRefusesACompressedBody() async throws {
        let zeros = try (Data(count: 24 << 20) as NSData).compressed(using: .zlib) as Data
        // A gzip header and the deflated zeros. The trailer's checksum is left off: nothing reads that far.
        let gzip = Data([0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 0, 0xff]) + zeros
        let listener = try await BodyListener(headers: "Content-Type: image/png\r\nContent-Encoding: gzip\r\n",
                                              body: gzip)
        defer { listener.stop() }
        await #expect(throws: RemoteImageFetcher.Failure.encoded) {
            _ = try await RemoteImageFetcher.SessionTransport().open(listener.request, trackers: trackers)
        }
        #expect(listener.asked.lowercased().contains("accept-encoding: identity"), "\(listener.asked)")
    }

    /// FR-25, decision 0069: the app's own transport ends a body that passes `RemoteImageFetcher.byteLimit`, so no
    /// more than that reaches the fetch, whatever the server sends.
    @Test func theTransportStopsAtTheByteLimit() async throws {
        let listener = try await BodyListener(headers: "Content-Type: image/png\r\n", body: Data(count: 24 << 20))
        defer { listener.stop() }
        let (_, body) = try await RemoteImageFetcher.SessionTransport().open(listener.request, trackers: trackers)
        var read = 0
        await #expect(throws: RemoteImageFetcher.Failure.tooLarge) {
            for try await chunk in body { read += chunk.count }
        }
        #expect(read <= RemoteImageFetcher.byteLimit, "Passed on \(read) bytes")
    }

    /// Decision 0106: with the domain icons' settings, the app's own transport hands a redirect back without following
    /// it, and ends a body at their smaller limit. What the request carries over the wire names neither the app nor a
    /// referrer.
    @Test func theDomainIconsTransportFollowsNoRedirectAndStopsSooner() async throws {
        let transport = RemoteImageFetcher.SessionTransport(
            configuration: RemoteImageFetcher.configuration(timeLimit: DomainIconFetcher.timeLimit),
            byteLimit: DomainIconFetcher.byteLimit, followsRedirects: false)
        let target = try await BodyListener(headers: "Content-Type: image/png\r\n", body: Data(count: 4))
        defer { target.stop() }
        let redirect = try await BodyListener(
            status: "301 Moved Permanently", headers: "Location: https://127.0.0.1:\(target.port)/i.png\r\n", body: Data())
        defer { redirect.stop() }
        let (response, _) = try await transport.open(redirect.request, trackers: trackers)
        #expect((response as? HTTPURLResponse)?.statusCode == 301)
        try await Task.sleep(for: .milliseconds(100))
        #expect(target.asked.isEmpty, "The redirect was followed")
        let head = redirect.asked.lowercased()
        #expect(head.hasPrefix("get /i.png ") && head.contains("user-agent: mozilla/5.0\r\n"), "\(head)")
        for name in ["cookie:", "referer:", "authorization:", "pillar"] { #expect(!head.contains(name), "\(head)") }

        let large = try await BodyListener(headers: "Content-Type: image/png\r\n", body: Data(count: 4 << 20))
        defer { large.stop() }
        let (_, body) = try await transport.open(large.request, trackers: trackers)
        var read = 0
        await #expect(throws: RemoteImageFetcher.Failure.tooLarge) {
            for try await chunk in body { read += chunk.count }
        }
        #expect(read <= DomainIconFetcher.byteLimit, "Passed on \(read) bytes")
    }

    /// The icons' fetch on the app's own transport, sent to a server on the loopback in place of the domain's site.
    private struct LoopbackSite: RemoteImageTransport {
        let base: String
        private let transport: RemoteImageFetcher.SessionTransport

        init(base: String, byteLimit: Int = DomainIconFetcher.byteLimit) {
            self.base = base
            transport = RemoteImageFetcher.SessionTransport(
                configuration: RemoteImageFetcher.configuration(timeLimit: DomainIconFetcher.timeLimit),
                byteLimit: byteLimit, followsRedirects: false)
        }

        func open(_ request: URLRequest, trackers: TrackerHosts) async throws
            -> (response: URLResponse, body: AsyncThrowingStream<Data, any Error>) {
            var request = request
            request.url = URL(string: base + (request.url?.path() ?? ""))
            return try await transport.open(request, trackers: trackers)
        }
    }

    /// Decision 0106: a site that asks for a password has answered that it has no icon. The transport cancels the
    /// request to refuse, which isn't the app cancelling it.
    @Test(arguments: ["Basic realm=\"x\"", "Digest realm=\"x\", nonce=\"abc\"", "Negotiate"])
    func aSiteThatAsksForAPasswordHasNoIcon(challenge: String) async throws {
        let listener = try await BodyListener(
            status: "401 Unauthorized", headers: "WWW-Authenticate: \(challenge)\r\n", body: Data())
        defer { listener.stop() }
        let fetcher = DomainIconFetcher(
            transport: LoopbackSite(base: "http://127.0.0.1:\(listener.port)"), trackers: trackers)
        #expect(try await fetcher.icon(for: "shop.example.com") == nil)
        #expect(listener.asked.hasPrefix("GET /favicon.ico "), "The second path wasn't asked: \(listener.asked)")
    }

    /// Decision 0135: a company's logo is fetched on the app's own transport, as it is. One sent compressed is refused, and
    /// so is one too large, of which the transport passes on no more than the limit.
    @Test func aLogoIsTakenOnlyUncompressedAndSmall() async throws {
        let logo = TestLogo.square, large = logo + Data(repeating: 0x20, count: CompanyLogoFile.byteLimit)
        // Unpacked, this is the logo, so only the header refuses it.
        let gzip = try Data([0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 0, 0xff]) + (logo as NSData).compressed(using: .zlib) as Data
        for (headers, body, isTaken) in [("", logo, true), ("Content-Encoding: gzip\r\n", gzip, false),
                                         ("Content-Encoding: other\r\n", logo, false), ("", large, false)] {
            let listener = try await BodyListener(headers: headers + "Content-Type: image/svg+xml\r\n", body: body)
            defer { listener.stop() }
            let site = LoopbackSite(base: "http://127.0.0.1:\(listener.port)", byteLimit: CompanyLogoFile.byteLimit)
            let url = try #require(URL(string: "https://files.example.com/logo.svg"))
            let isLogo = try await DomainIconFetcher(transport: site, trackers: trackers).logo(at: url) != nil
            #expect(isLogo == isTaken, "\(headers) \(body.count)")
            #expect(listener.asked.hasPrefix("GET /logo.svg "))
            guard body.count > CompanyLogoFile.byteLimit else { continue }
            // The fetch and the reader refuse as large a file too, so the transport's own limit is checked by itself.
            let (_, passedOn) = try await site.open(URLRequest(url: url), trackers: trackers)
            var read = 0
            await #expect(throws: RemoteImageFetcher.Failure.tooLarge) {
                for try await chunk in passedOn { read += chunk.count }
            }
            #expect(read <= CompanyLogoFile.byteLimit, "Passed on \(read) bytes")
        }
    }

    /// Decision 0106: a server that breaks off the TLS handshake, here with a plain answer as a sign-in page may, hasn't
    /// answered for the domain.
    @Test func aBrokenTLSHandshakeIsNoAnswer() async throws {
        let listener = try await BodyListener(headers: "Content-Type: text/html\r\n", body: Data())
        defer { listener.stop() }
        let fetcher = DomainIconFetcher(
            transport: LoopbackSite(base: "https://127.0.0.1:\(listener.port)"), trackers: trackers)
        await #expect(throws: DomainIconFetcher.NoAnswer.self) { try await fetcher.icon(for: "shop.example.com") }
    }

    /// Decision 0106: a network's proxy that asks for a password, or refuses, never reached the site, so the domain
    /// hasn't answered. It is refused as a site's request for a password is, but isn't one.
    @Test(arguments: [
        ("407 Proxy Authentication Required", "Proxy-Authenticate: Basic realm=\"x\"\r\n"),
        ("407 Proxy Authentication Required", "Proxy-Authenticate: Digest realm=\"x\", nonce=\"abc\"\r\n"),
        ("407 Proxy Authentication Required", "Proxy-Authenticate: Negotiate\r\n"),
        ("407 Proxy Authentication Required", "Proxy-Authenticate: NTLM\r\n"),
        ("407 Proxy Authentication Required", ""), ("403 Forbidden", ""), ("502 Bad Gateway", ""),
    ])
    func aProxyThatRefusesIsNoAnswer(status: String, headers: String) async throws {
        let proxy = try await BodyListener(status: status, headers: headers, body: Data())
        defer { proxy.stop() }
        let configuration = RemoteImageFetcher.configuration(timeLimit: DomainIconFetcher.timeLimit)
        configuration.connectionProxyDictionary = [
            "HTTPSEnable": 1, "HTTPSProxy": "127.0.0.1", "HTTPSPort": Int(proxy.port),
        ]
        let fetcher = DomainIconFetcher(
            transport: RemoteImageFetcher.SessionTransport(
                configuration: configuration, byteLimit: DomainIconFetcher.byteLimit, followsRedirects: false),
            trackers: trackers)
        // Anything thrown leaves the domain with no result. The system has an error of its own for some of these.
        await #expect(throws: (any Error).self) { try await fetcher.icon(for: "shop.example.com") }
        #expect(proxy.asked.hasPrefix("CONNECT shop.example.com:443 "), "\(proxy.asked)")
    }

    // MARK: The list

    @Test func theListSkipsCommentsAndAnythingButPlainHosts() {
        let list = TrackerHosts(text: """
            # A comment
            Track.Example.com   # Its service
            track.example.com
            *.wild.example
            ^evil\\.example
            bad host.example
            -lead.example

            ok-host.example.net
            """)
        #expect(list.hosts == ["track.example.com", "ok-host.example.net"])
    }

    @Test func aHostMatchesItselfAndItsSubdomainsOnly() {
        #expect(trackers.contains(host: "tracker.example"))
        #expect(trackers.contains(host: "a.b.TRACKER.example."))
        #expect(!trackers.contains(host: "nottracker.example"))
        #expect(!trackers.contains(host: "tracker.example.evil.example"))
    }

    /// The list the app ships: at least 15 tracking hosts, each a plain host name, none twice, and none a domain
    /// whose subdomains serve senders' ordinary images. All 19 count, those sourced for clicks only too (PILLAR-D56,
    /// A; decision 0069).
    @Test func theShippedListHasAtLeastFifteenHosts() throws {
        let text = try String(contentsOf: #require(Bundle.main.url(forResource: "TrackerHosts", withExtension: "txt")),
                              encoding: .utf8)
        let lines = text.split(whereSeparator: \.isNewline).map { $0.prefix { $0 != "#" }.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let list = try TrackerHosts.bundled()
        #expect(list.hosts.count >= 15, "\(list.hosts.count) hosts")
        #expect(list.hosts == lines, "A line in the file isn't a plain host, or is there twice")
        #expect(list.hosts.allSatisfy { $0.contains(".") }, "A one-label host would block a whole top-level domain")
        for broad in ["appspot.com", "amazonaws.com", "cloudfront.net", "googleusercontent.com", "sendgrid.net",
                      "customeriomail.com", "mailchimp.com", "mcusercontent.com", "hubspot.com", "example.com"] {
            #expect(!list.hosts.contains(broad), "\(broad) serves ordinary images too")
        }
    }
}

/// Serves a 200 answer with `headers` and a body of `chunks` chunks of zeros, `chunk` bytes each, made only as they
/// are read, and counts the chunks read.
private final class ServedBody: RemoteImageTransport {
    private let headers: [String: String]
    private let chunk: Int
    private let chunks: Int
    private let count = Mutex(0)

    init(headers: [String: String], chunk: Int, chunks: Int) {
        self.headers = headers
        self.chunk = chunk
        self.chunks = chunks
    }

    var read: Int { count.withLock { $0 } }

    func open(_ request: URLRequest, trackers: TrackerHosts) async throws
        -> (response: URLResponse, body: AsyncThrowingStream<Data, any Error>) {
        let url = try #require(request.url)
        let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                                    headerFields: headers))
        let chunk = chunk, chunks = chunks
        let body = AsyncThrowingStream<Data, any Error> { [self] in
            let index = self.count.withLock { read in
                read += 1
                return read
            }
            return index <= chunks ? Data(count: chunk) : nil
        }
        return (response, body)
    }
}

/// A TCP listener on the loopback that answers each connection over plain HTTP with `headers` and `body`, and keeps
/// the last request's head.
private final class BodyListener: Sendable {
    let port: UInt16
    private let listener: NWListener
    private let head = Head()

    var asked: String { head.value.withLock { $0 } }

    private final class Head: Sendable {
        let value = Mutex("")
    }

    /// A request for an image at the listener, as the app's fetch makes it.
    var request: URLRequest { RemoteImageFetcher.request(for: URL(string: "http://127.0.0.1:\(port)/i.png")!) }

    init(status: String = "200 OK", headers: String, body: Data) async throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters)
        self.listener = listener
        let head = self.head
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global())
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, _, _ in
                // A connection can close with nothing sent, as when a proxy's challenge is refused.
                if let data, !data.isEmpty { head.value.withLock { $0 = String(decoding: data, as: UTF8.self) } }
                let answer = "HTTP/1.1 \(status)\r\n" + headers + "Content-Length: \(body.count)\r\nConnection: close\r\n\r\n"
                connection.send(content: Data(answer.utf8) + body, completion: .contentProcessed { _ in
                    connection.cancel()
                })
            }
        }
        let ready = AsyncStream<NWListener.State>.makeStream()
        listener.stateUpdateHandler = { ready.continuation.yield($0) }
        listener.start(queue: .global())
        for await state in ready.stream {
            if case .ready = state { break }
            if case .failed(let error) = state { throw error }
        }
        listener.stateUpdateHandler = nil
        port = try #require(listener.port?.rawValue)
    }

    func stop() { listener.cancel() }
}
