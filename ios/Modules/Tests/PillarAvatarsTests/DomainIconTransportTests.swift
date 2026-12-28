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
                configuration: RemoteImageFetcher.configuration(timeLimit: 60),
                byteLimit: byteLimit, followsRedirects: false)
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

    /// Decision 0159: on the app's own transport, a page far longer than either limit is read up to the icon it names, which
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
}
