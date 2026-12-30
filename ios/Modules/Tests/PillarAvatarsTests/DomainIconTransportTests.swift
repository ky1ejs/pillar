import Foundation
import PillarSyncTesting
import Testing
@testable import PillarAvatars
import PillarSync

/// The icons' and logos' fetch on the app's own transport, against a listener on the loopback. Nothing here leaves the
/// device.
struct DomainIconTransportTests {
    private let trackers = TrackerHosts(["tracker.example", "t.example.com"])

    /// Decision 0106: with the domain icons' settings, the app's own transport hands a redirect back without following
    /// it, and ends a body at their smaller limit. What the request carries over the wire names neither the app nor a
    /// referrer.
    @Test func theDomainIconsTransportFollowsNoRedirectAndStopsSooner() async throws {
        let target = try await BodyListener(headers: "Content-Type: image/png\r\n", body: Data(count: 4))
        defer { target.stop() }
        let redirect = try await BodyListener(
            status: "301 Moved Permanently", headers: "Location: https://127.0.0.1:\(target.port)/i.png\r\n", body: Data())
        defer { redirect.stop() }
        let (response, _) = try await LoopbackSite(base: "http://127.0.0.1:\(redirect.port)")
            .open(redirect.request, trackers: trackers)
        #expect((response as? HTTPURLResponse)?.statusCode == 301)
        try await Task.sleep(for: .milliseconds(100))
        #expect(target.asked.isEmpty, "The redirect was followed")
        let head = redirect.asked.lowercased()
        #expect(head.hasPrefix("get /i.png ") && head.contains("user-agent: mozilla/5.0\r\n"), "\(head)")
        for name in ["cookie:", "referer:", "authorization:", "pillar"] { #expect(!head.contains(name), "\(head)") }

        let large = try await BodyListener(headers: "Content-Type: image/png\r\n", body: Data(count: 4 << 20))
        defer { large.stop() }
        let (_, body) = try await LoopbackSite(base: "http://127.0.0.1:\(large.port)").open(large.request, trackers: trackers)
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

        init(base: String, byteLimit: Int = DomainIconFetcher.byteLimit, takesGzip: Bool = false,
             proxy: [AnyHashable: Any]? = nil) {
            self.base = base
            let configuration = RemoteImageFetcher.configuration(timeLimit: 60)
            configuration.connectionProxyDictionary = proxy
            transport = RemoteImageFetcher.SessionTransport(
                configuration: configuration, byteLimit: byteLimit, followsRedirects: false, takesGzip: takesGzip)
        }

        func open(_ request: URLRequest, trackers: TrackerHosts) async throws
            -> (response: URLResponse, body: AsyncThrowingStream<Data, any Error>) {
            var request = request
            request.url = URL(string: base + (request.url?.path() ?? ""))
            // Longer than the app's 10 s, which busy tests beside this one can use up on a pool of one thread.
            request.timeoutInterval = 60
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

    /// Decisions 0135 and 0185: a company's logo is fetched on the app's own transport, as it is or gzipped, whether or not the
    /// server says so. One sent in another way is refused, and so is one too large or that unpacks to too much, of which the
    /// transport passes on no more than the limit.
    @Test func aLogoIsTakenOnlySmallAndPlainOrGzipped() async throws {
        let logo = TestLogo.square, large = logo + Data(repeating: 0x20, count: CompanyLogoFile.byteLimit)
        let gzip = try CompanyLogoFileTests.gzipped(logo)
        // 24 MiB, in about 24 KB.
        let bomb = try CompanyLogoFileTests.gzipped(logo + Data(repeating: 0x20, count: 24 << 20))
        let said = "Content-Encoding: gzip\r\n"
        for (headers, body, isTaken) in [("", logo, true), (said, gzip, true), ("", gzip, true), (said, bomb, false), ("", bomb, false),
                                         (said, logo, false), ("Content-Encoding: other\r\n", logo, false),
                                         ("Content-Encoding: gzip, gzip\r\n", gzip, false), ("", large, false)] {
            let listener = try await BodyListener(headers: headers + "Content-Type: image/svg+xml\r\n", body: body)
            defer { listener.stop() }
            let site = LoopbackSite(
                base: "http://127.0.0.1:\(listener.port)", byteLimit: CompanyLogoFile.byteLimit, takesGzip: true)
            let url = try #require(URL(string: "https://files.example.com/logo.svg"))
            let isLogo = try await DomainIconFetcher(transport: site, trackers: trackers).logo(at: url) != nil
            #expect(isLogo == isTaken, "\(headers) \(body.count)")
            #expect(listener.asked.hasPrefix("GET /logo.svg "))
            guard body == large || (body == bomb && headers == said) else { continue }
            // The fetch and the reader refuse as large a file too, so the transport's own limit is checked by itself.
            let (_, passedOn) = try await site.open(URLRequest(url: url), trackers: trackers)
            var read = 0
            await #expect(throws: RemoteImageFetcher.Failure.tooLarge) {
                for try await chunk in passedOn { read += chunk.count }
            }
            #expect(read <= CompanyLogoFile.byteLimit, "Passed on \(read) bytes")
        }
    }

    /// An icon still has to come as it is.
    @Test func aGzippedIconIsRefused() async throws {
        let listener = try await BodyListener(
            headers: "Content-Encoding: gzip\r\nContent-Type: image/png\r\n",
            body: CompanyLogoFileTests.gzipped(TestIcon.png(64, 64)))
        defer { listener.stop() }
        let fetcher = DomainIconFetcher(
            transport: LoopbackSite(base: "http://127.0.0.1:\(listener.port)"), trackers: trackers)
        #expect(try await fetcher.icon(for: "shop.example.com") == nil)
    }

    /// Decision 0161: on the app's own transport, a page far longer than either limit is read up to the icon it names, which
    /// is then asked for, and its connection is ended.
    @Test func theStartOfALongPageIsRead() async throws {
        let start = Data(repeating: 0x20, count: 25_000) + Data("<link rel=icon href=/named.png>".utf8)
        let listener = try await BodyListener(
            headers: "Content-Type: text/html\r\n", body: start + Data(repeating: 0x20, count: 8 << 20))
        defer { listener.stop() }
        let fetcher = DomainIconFetcher(
            transport: LoopbackSite(base: "http://127.0.0.1:\(listener.port)"), trackers: trackers)
        #expect(try await fetcher.iconNamedByHomePage(of: "example.com", hasAnswered: true) == nil)
        #expect(listener.asked.hasPrefix("GET /named.png "), "\(listener.asked)")
    }

    /// Decision 0174: over the app's own transport, a connection that closes before all the declared bytes came is no answer, for
    /// an icon, a logo and a page. With the length right, the same bytes are one.
    @Test(arguments: [("image/png", false), ("image/png", true), ("image/svg+xml", false), ("image/svg+xml", true),
                      ("text/html", false), ("text/html", true)])
    func aBodyCutShortIsNoAnswer(type: String, isCut: Bool) async throws {
        let body = switch type {
        case "image/png": TestIcon.png(64, 64)
        case "text/html": Data("<title>Shop</title>".utf8)
        default: TestLogo.square
        }
        let listener = try await BodyListener(
            headers: "Content-Type: \(type)\r\n", body: body, declared: isCut ? body.count + 1 : nil)
        defer { listener.stop() }
        let fetcher = DomainIconFetcher(
            transport: LoopbackSite(base: "http://127.0.0.1:\(listener.port)"), trackers: trackers)
        func fetch() async throws -> Data? {
            switch type {
            case "image/png": try await fetcher.icon(for: "example.com")
            case "text/html": try await fetcher.iconNamedByHomePage(of: "example.com", hasAnswered: true)?.data
            default: try await fetcher.logo(at: #require(URL(string: "https://files.example.com/logo.svg")))
            }
        }
        if isCut {
            await #expect(throws: DomainIconFetcher.NoAnswer.failed) { try await fetch() }
        } else {
            #expect((try await fetch() == nil) == (type == "text/html"), "This page names no icon")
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
        let site = LoopbackSite(base: "https://shop.example.com", proxy: [
            "HTTPSEnable": 1, "HTTPSProxy": "127.0.0.1", "HTTPSPort": Int(proxy.port),
        ])
        let fetcher = DomainIconFetcher(transport: site, trackers: trackers)
        // Anything thrown leaves the domain with no result. The system has an error of its own for some of these.
        await #expect(throws: (any Error).self) { try await fetcher.icon(for: "shop.example.com") }
        #expect(proxy.asked.hasPrefix("CONNECT shop.example.com:443 "), "\(proxy.asked)")
    }
}
