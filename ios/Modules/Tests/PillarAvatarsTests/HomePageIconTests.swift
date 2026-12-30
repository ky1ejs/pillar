import Foundation
import GRDB
@testable import PillarStore
import PillarSync
import Synchronization
import Testing
@testable import PillarAvatars

/// The fetch of a main domain's home page and of the icon it names (decision 0161).
@Suite(.timeLimit(.minutes(10)))
struct HomePageFetchTests {
    private static let page: String = "https://shop.example/", icon: String = "https://shop.example/i.png"

    private static func link(_ address: String, _ attributes: String = "rel=icon") -> String {
        "<link \(attributes) href=\"\(address)\">"
    }

    /// The icon of `shop.example`, whose page answers `reply`, and its other addresses an icon.
    private func fetch(_ sites: RecordingSites) async throws -> Data? { try await fetchNamed(sites)?.data }

    private func fetchNamed(_ sites: RecordingSites) async throws -> DomainIconFetcher.NamedIcon? {
        try await DomainIconFetcher(transport: sites, trackers: TrackerHosts(["click.shop.example"]))
            .iconNamedByHomePage(of: "shop.example", hasAnswered: true)
    }

    private func sites(page: RecordingSites.Reply) -> RecordingSites {
        RecordingSites { $0.absoluteString == Self.page ? page : .image(TestIcon.png(64, 64)) }
    }

    // MARK: The page

    @Test func eachRequestIsAPlainGetThatNamesNothing() async throws {
        let sites = sites(page: .page(Self.link("/i.png")))
        #expect(TestIcon.size(try await fetch(sites)) == "64x64")
        #expect(sites.urls == [Self.page, Self.icon])
        for (request, accept) in zip(sites.requests, ["text/html", "image/*"]) {
            #expect(request.httpMethod == "GET" && request.httpBody == nil)
            #expect(request.timeoutInterval == 10 && !request.httpShouldHandleCookies)
            #expect(request.allHTTPHeaderFields == [
                "User-Agent": "Mozilla/5.0", "Accept": accept, "Accept-Encoding": "identity",
            ])
        }
    }

    @Test(arguments: [
        ("text/html", true), ("Text/HTML; charset=utf-8", true), (" text/html ;charset=utf-8", true),
        ("text/plain", false), ("image/png", false), ("text/htmlx", false), ("application/json; a=text/html", false), (nil, false),
    ])
    func onlyAnHTMLPageIsRead(type: String?, isRead: Bool) async throws {
        let sites = sites(page: .init(
            headers: type.map { ["Content-Type": $0] } ?? [:], chunks: [Data(Self.link("/i.png").utf8)]))
        #expect((try await fetch(sites) != nil) == isRead)
        #expect(sites.urls == (isRead ? [Self.page, Self.icon] : [Self.page]))
        #expect(isRead || sites.read == 0)
    }

    @Test func onlyA200Counts() async throws {
        for status in [201, 203, 206, 304, 401, 403, 404, 410] {
            var page = RecordingSites.Reply.page(Self.link("/i.png"))
            page.status = status
            let sites = sites(page: page)
            #expect(try await fetch(sites) == nil, "\(status)")
            #expect(sites.urls == [Self.page], "\(status)")
        }
        #expect(try await fetch(RecordingSites { _ in throw RemoteImageFetcher.Failure.encoded }) == nil, "Compressed")
    }

    /// A page like the two that led to this, whose length alone would refuse an image, declared or not.
    @Test(arguments: [false, true])
    func theStartOfALongPageIsEnough(isDeclared: Bool) async throws {
        let start = String(repeating: "<meta name=a content=b>", count: 25_000 / 23)
        var page = RecordingSites.Reply.page(start + Self.link("/i.png") + "</head>")
        page.chunks += Array(repeating: Data(repeating: 0x20, count: 65_536), count: 30)
        if isDeclared { page.headers["Content-Length"] = "2000000" }
        let sites = sites(page: page)
        #expect(try await fetch(sites) != nil)
        #expect(sites.read == 2, "The head's one chunk, and the icon")
    }

    @Test func readingStopsAt256Kibibytes() async throws {
        #expect(HomePageReader.byteLimit == 262_144)
        let endless = sites(page: .init(
            headers: ["Content-Type": "text/html"], chunks: Array(repeating: Data(repeating: 0x20, count: 16_384), count: 1_000)))
        #expect(try await fetch(endless) == nil)
        #expect(endless.read == 16, "Read \(endless.read) chunks of 16 KiB")
    }

    /// A page that passes the transport's own limit ends there. What came before it counts.
    @Test func aPagePastTheTransportsLimitEndsThere() async throws {
        final class Limited: RemoteImageTransport {
            let sites: RecordingSites
            init(_ sites: RecordingSites) { self.sites = sites }

            func open(_ request: URLRequest, trackers: TrackerHosts) async throws
                -> (response: URLResponse, body: AsyncThrowingStream<Data, any Error>) {
                let (response, body) = try await sites.open(request, trackers: trackers)
                guard request.url?.path() == "/" else { return (response, body) }
                let start = Data(HomePageFetchTests.link("/i.png").utf8), count = Mutex(0)
                return (response, AsyncThrowingStream {
                    let isFirst = count.withLock { count in
                        count += 1
                        return count == 1
                    }
                    if isFirst { return start }
                    throw RemoteImageFetcher.Failure.tooLarge
                })
            }
        }
        let sites = sites(page: .page(""))
        let fetcher = DomainIconFetcher(transport: Limited(sites), trackers: TrackerHosts([]))
        #expect(try await fetcher.iconNamedByHomePage(of: "shop.example", hasAnswered: true) != nil)
        #expect(sites.urls == [Self.page, Self.icon])
    }

    /// Only a main domain has a page to ask, and no tracker's or suffix's.
    @Test(arguments: ["mail.shop.example", "co.uk", "192.0.2.1", "click.shop.example", "tracker.example", ""])
    func onlyAMainDomainsPageIsAskedFor(host: String) async throws {
        let sites = sites(page: .page(Self.link("/i.png")))
        let fetcher = DomainIconFetcher(transport: sites, trackers: TrackerHosts(["click.shop.example", "tracker.example"]))
        #expect(try await fetcher.iconNamedByHomePage(of: host, hasAnswered: true) == nil)
        #expect(sites.urls.isEmpty)
    }

    /// Addresses count from where the page was found, not from where it was asked for or from what it says of itself.
    @Test func thePageMayRedirectWithinTheCompany() async throws {
        let html = "<base href=\"https://other.example/\">" + Self.link("i.png")
        let sites = RecordingSites { url in
            switch url.absoluteString {
            case Self.page: .redirect("https://www.shop.example/en/")
            case "https://www.shop.example/en/": .page(html)
            default: .image(TestIcon.png(64, 64))
            }
        }
        #expect(try await fetch(sites) != nil)
        #expect(sites.urls == [Self.page, "https://www.shop.example/en/", "https://www.shop.example/en/i.png"])
        #expect(sites.requests[1].value(forHTTPHeaderField: "Accept") == "text/html")

        for location in ["http://shop.example/en", "https://other.example/", "https://click.shop.example/", "https://shop.example:8443/"] {
            let sites = RecordingSites { $0.absoluteString == Self.page ? .redirect(location) : .page(Self.link("/i.png")) }
            #expect(try await fetch(sites) == nil)
            #expect(sites.urls == [Self.page], "\(location)")
        }
        let endless = RecordingSites { .redirect($0.path() + "x") }
        #expect(try await fetch(endless) == nil)
        #expect(endless.requests.count == 4)
    }

    // MARK: The icon

    @Test(arguments: [
        ("i.png", icon), ("/i.png", icon), ("//shop.example/cdn/i.png?v=1&amp;width=320", "https://shop.example/cdn/i.png?v=1&width=320"),
        ("https://cdn.shop.example/i.png", "https://cdn.shop.example/i.png"), ("https://SHOP.example:443/i.png", icon),
        ("HTTPS://www.shop.example/i", "https://www.shop.example/i"), ("?icon", "https://shop.example/?icon"),
        ("https://other.example/@shop.example/i.png", nil), ("//cdn.example/i.png", nil), ("https://shop.example.other.example/i.png", nil),
        ("https://myshop.example/i.png", nil), ("https://example/i.png", nil), ("http://shop.example/i.png", nil),
        ("https://shop.example:8443/i.png", nil), ("https://user:pass@shop.example/i.png", nil), ("https://user@shop.example/i.png", nil),
        ("https://click.shop.example/i.png", nil), ("https://a.click.shop.example/i.png", nil), ("https://192.0.2.1/i.png", nil),
        ("https://[2001:db8::1]/i.png", nil), ("https://localhost/i.png", nil), ("data:image/png;base64,iVBORw0KGgo=", nil),
        ("javascript:alert(1)", nil), ("file:///i.png", nil), ("ftp://shop.example/i.png", nil), ("blob:https://shop.example/1", nil),
        // Asked for before the page was.
        ("/favicon.ico", nil), ("https://shop.example/apple-touch-icon.png", nil),
        ("https://www.shop.example/favicon.ico", "https://www.shop.example/favicon.ico"),
        // Drawings, which the app doesn't take as icons.
        ("/i.svg", nil), ("/i.SVG?v=1", nil),
    ])
    func anIconIsAskedForOnlyAtTheCompanysHosts(address: String, asked: String?) async throws {
        let sites = sites(page: .page(Self.link(address)))
        #expect((try await fetch(sites) != nil) == (asked != nil))
        #expect(sites.urls == [Self.page] + (asked.map { [$0] } ?? []))
    }

    @Test func anIconMayRedirectWithinTheCompanyOnly() async throws {
        for (location, isFollowed) in [("https://cdn.shop.example/a.png", true), ("https://other.example/a.png", false)] {
            let sites = RecordingSites { url in
                switch url.absoluteString {
                case Self.page: .page(Self.link("/i.png"))
                case Self.icon: .redirect(location)
                default: .image(TestIcon.png(64, 64))
                }
            }
            #expect((try await fetch(sites) != nil) == isFollowed)
            #expect(sites.urls == [Self.page, Self.icon] + (isFollowed ? [location] : []))
        }
    }

    /// Of all a page names, the two with the most pixels an avatar can use, the page's order breaking a tie. An address that
    /// may not be asked, or that came before, doesn't count.
    @Test func atMostTwoIconsAreTried() async throws {
        let html = [
            Self.link("https://other.example/a.png", "rel=apple-touch-icon"), Self.link("/16.png", "rel=icon sizes=16x16"),
            Self.link("/plain.png"), Self.link("/192.png", "rel=icon sizes=192x192"),
            Self.link("/192.png", "rel=icon sizes=192x192"), Self.link("/touch.png", "rel=apple-touch-icon"),
            Self.link("/512.png", "rel=icon sizes=512x512"),
        ].joined()
        let none = RecordingSites { $0.absoluteString == Self.page ? .page(html) : .missing }
        #expect(try await fetch(none) == nil)
        #expect(none.urls == [Self.page, "https://shop.example/192.png", "https://shop.example/touch.png"])

        let second = RecordingSites { url in
            url.path() == "/" ? .page(html) : url.path() == "/touch.png" ? .image(TestIcon.png(64, 64)) : .image(Data(html.utf8))
        }
        #expect(try await fetch(second) != nil)
        let first = sites(page: .page(html))
        #expect(try await fetch(first) != nil)
        #expect(second.urls == none.urls && first.urls == Array(none.urls.prefix(2)))
    }

    /// Two spellings of one request are one icon, and one of the page or of a path isn't asked for again. Neither takes the
    /// place of an icon named later.
    @Test(arguments: [
        (["/i.png#a", "/i.png#b", "/b.png"], ["/i.png", "/b.png"]),
        (["/i.png", "https://Shop.example/i.png", "https://shop.example:443/i.png", "HTTPS://shop.example/a/../i.png", "./i.png", "/b.png"],
         ["/i.png", "/b.png"]),
        (["/favicon.ico#x", "https://Shop.example/favicon.ico", "https://shop.example:443/apple-touch-icon.png", "/i.png"], ["/i.png"]),
        (["/", "#", "#a", "https://shop.example", "https://SHOP.example:443/#b", "/i.png"], ["/i.png"]),
        // These are different requests, and are sent as the page has them.
        (["/i.png?v=1", "/i.png?v=2"], ["/i.png?v=1", "/i.png?v=2"]), (["/I.png", "/a//%69%2F.png?u=a%23b"], ["/I.png", "/a//%69%2F.png?u=a%23b"]),
    ])
    func eachRequestIsMadeOnce(addresses: [String], asked: [String]) async throws {
        let html = addresses.map { Self.link($0) }.joined()
        let sites = RecordingSites { $0.absoluteString == Self.page ? .page(html) : .missing }
        #expect(try await fetch(sites) == nil)
        #expect(sites.urls == [Self.page] + asked.map { "https://shop.example" + $0 })
    }

    /// The same for a page found somewhere else, which has two addresses.
    @Test func aPageFoundElsewhereIsNotAskedForAsAnIcon() async throws {
        let found = "https://www.shop.example/en/", html = ["#", ".", "https://shop.example", "i.png"].map { Self.link($0) }.joined()
        let sites = RecordingSites { url in
            switch url.absoluteString {
            case Self.page: .redirect("https://WWW.shop.example:443/en/#top")
            case found: .page(html)
            default: .missing
            }
        }
        #expect(try await fetch(sites) == nil)
        #expect(sites.urls == [Self.page, found, found + "i.png"])
    }

    /// What follows `//` in a path isn't a host, so it may be longer than one.
    @Test func aLongPartOfAPathIsAskedFor() async throws {
        let path = "/a//" + String(repeating: "b", count: 801), sites = sites(page: .page(Self.link(path)))
        #expect(try await fetch(sites) != nil)
        #expect(sites.urls == [Self.page, "https://shop.example" + path])
    }

    /// A host may be written in 800 bytes, with its port. The first of these is one over.
    @Test func aHostWrittenInTooManyBytesIsNotAskedFor() async throws {
        let html = [785, 784].map { Self.link("https://shop.example:" + String(repeating: "0", count: $0) + "443/\($0).png") }.joined()
        let sites = sites(page: .page(html))
        #expect(try await fetch(sites) != nil)
        #expect(sites.urls == [Self.page, "https://shop.example/784.png"])
    }

    /// The step from the page's bytes to the addresses to ask, on the pages that cost it the most: 64 addresses each, none of
    /// which is asked for. The time of the first went by the square of its host's labels.
    @Test func theCostliestAddressesAreJudgedInTime() async throws {
        func fill(_ part: String, _ bytes: Int) -> String { String(repeating: part, count: bytes / part.utf8.count) }
        func links(_ address: String) -> String { String(repeating: Self.link(address), count: HomePageReader.iconLimit) }
        func letters(from first: UInt32, _ count: UInt32) -> String {
            let letters = (first..<first + count).compactMap(Unicode.Scalar.init)
            // `URL` refuses a host with one of those at once, and converts nothing.
            #expect(!letters.contains { $0.properties.generalCategory == .unassigned })
            return String(String.UnicodeScalarView(letters))
        }
        let longest = "https://" + fill("a.", 240) + "shop.example/"
        let pages: [(name: String, html: String)] = [
            ("labels", links("https://" + fill("a.", 2_000) + "other.example/")),
            ("the company's labels", links("https://" + fill("a.", 2_000) + "shop.example/")),
            ("escaped labels", links("https://" + fill("%61.", 2_000) + "other.example/")),
            ("labels as references", links("https://" + fill("&#97;.", 2_000) + "other.example/")),
            ("the longest host", links(longest + "i.svg")), ("the longest host and a deep path", links(longest + fill("a/", 1_780) + "i.svg")),
            ("a path that goes up", links("/" + fill("a/", 800) + fill("../", 1_200) + "i.svg")),
            ("a path to escape", links("/" + fill("\u{516C}", 2_000) + "i.svg")),
            // `URL` turns these hosts into ASCII, in time by the square of the label. The first is the longest it is given.
            ("a label in another script", links("https://" + letters(from: 0x1F0, 392) + ".other.example/")),
            ("a longer label in another script", links("https://" + letters(from: 0x4E00, 666) + ".other.example/")),
        ]
        var times: [(String, Duration)] = []
        for page in pages {
            // Then what costs the reader the most, up to its limit.
            let html = page.html + fill("<link href=/a rel='\(fill("a ", 2_040))'>", HomePageReader.byteLimit)
            let sites = sites(page: .page(html))
            let stopwatch = Stopwatch()
            #expect(try await withTaskExecutorPreference(stopwatch) { try await fetch(sites) } == nil)
            times.append((page.name, stopwatch.time))
            #expect(sites.urls == [Self.page], "\(page.name)")
            // About 0.03 seconds in the app's optimised build. This one took up to 0.2 at background priority on a busy Mac.
            #expect(times.last!.1 < .seconds(4), "\(page.name)")
        }
        let costs = times.sorted { $0.1 > $1.1 }.map { "\($0): \($1)" }.joined(separator: "\n")
        Attachment.record(Data(costs.utf8), named: "home-page-address-costs.txt")
    }

    /// Each address on a page is read against the page's own, which a redirect gives. So that is refused when its host is too
    /// long for DNS or it is over 8 KiB.
    @Test func aRedirectToALongAddressIsRefused() async throws {
        func path(_ bytes: Int) -> String { Self.page + String(repeating: "a", count: bytes - Self.page.utf8.count) }
        let labels = String(repeating: "a.", count: 2_000)
        for (location, isFollowed) in [("https://\(labels)shop.example/", false), (path(8_192), true), (path(8_193), false)] {
            let sites = RecordingSites { $0.absoluteString == Self.page ? .redirect(location) : .page("") }
            #expect(try await fetch(sites) == nil)
            #expect(sites.urls == [Self.page] + (isFollowed ? [location] : []), "\(location.utf8.count) bytes")
        }
    }

    /// One of the shops' icons: a JPEG that says it is a PNG.
    @Test func anIconsBytesSayWhatItIs() async throws {
        let jpeg = try TestIcon.file(.jpeg, side: 32)
        let sites = RecordingSites { url in
            url.path() == "/" ? .page(Self.link("/i.png", "rel=icon type=image/png"))
                : .init(headers: ["Content-Type": "image/png"], chunks: [jpeg])
        }
        #expect(TestIcon.size(try await fetch(sites)) == "32x32")
    }

    // MARK: A larger size (decision 0179)

    /// Only a width's or height's own digits change, and only of one under 180. Nil for an address that stays as it is.
    @Test(arguments: [
        ("/i.png?crop=center&height=32&v=1700000000&width=32", "/i.png?crop=center&height=180&v=1700000000&width=180"),
        ("/i.png?width=32", "/i.png?width=180"), ("/i.png?w=16&h=16", "/i.png?w=180&h=180"), ("/i.png?h=179", "/i.png?h=180"),
        ("/i.png?width=1", "/i.png?width=180"), ("/i.png?width=032", "/i.png?width=180"),
        ("/i.png?width=32&width=64", "/i.png?width=180&width=180"),
        // One of the two is large enough.
        ("/i.png?width=32&height=200", "/i.png?width=180&height=200"),
        // The rest is kept to the letter: order, empty parts, escapes and a second `?`.
        ("/a%20b/i.png?&&u=a%26w=1&width=32&&x=%2f?&y", "/a%20b/i.png?&&u=a%26w=1&width=180&&x=%2f?&y"),
        ("/w=32/width=32.png?w=32", "/w=32/width=32.png?w=180"),
        ("/i.png", nil), ("/i.png?", nil), ("/i.png?v=32", nil), ("/width=32/h=32", nil),
        ("/i.png?width=180", nil), ("/i.png?width=512&height=512", nil), ("/i.png?width=99999999999999999999999", nil),
        ("/i.png?width=0", nil), ("/i.png?width=-32", nil), ("/i.png?width=+32", nil), ("/i.png?width=32.0", nil),
        ("/i.png?width=32px", nil), ("/i.png?width=%33%32", nil), ("/i.png?width=\u{0663}\u{0662}", nil), ("/i.png?width=", nil),
        ("/i.png?width", nil), ("/i.png?width=32=1", nil), ("/i.png?width=32,64", nil),
        // Other names, which may mean something else.
        ("/i.png?Width=32&W=32", nil), ("/i.png?size=32", nil), ("/i.png?s=32", nil), ("/i.png?maxwidth=32&line-height=32", nil),
        ("/i.png?width%20=32", nil), ("/i.png?resize=32x32", nil), ("/i_32x32.png", nil),
    ])
    func aSmallSizeInTheAddressIsRaisedTo180(address: String, larger: String?) async throws {
        let host = "https://shop.example", url = try #require(URL(string: host + address))
        #expect(DomainIconFetcher.atLargerSize(url)?.absoluteString == larger.map { host + $0 })
        // Then the requests, with a site that has no icon at either address.
        let none = RecordingSites { $0.absoluteString == Self.page ? .page(Self.link(address.replacing("&", with: "&amp;"))) : .missing }
        #expect(try await fetch(none) == nil)
        #expect(none.urls == [Self.page] + (larger.map { [host + $0] } ?? []) + [url.absoluteString])
    }

    private static let small = "https://shop.example/i.png?height=32&width=32"
    private static let large = "https://shop.example/i.png?height=180&width=180"

    /// What the larger address gives is taken at once, whatever its size, and kept at no more than 120 pixels.
    @Test(arguments: [(32, 32), (48, 48), (180, 120), (270, 120)])
    func aPictureAtTheLargerAddressIsTheOnlyOneAskedFor(side: Int, kept: Int) async throws {
        let sites = RecordingSites { $0.absoluteString == Self.page ? .page(Self.link(Self.small)) : .image(TestIcon.png(side, side)) }
        let icon = try await fetchNamed(sites)
        #expect(TestIcon.size(icon?.data) == "\(kept)x\(kept)")
        #expect(icon?.largerSize == .settled)
        #expect(sites.urls == [Self.page, Self.large])
        #expect(sites.requests[1].allHTTPHeaderFields == [
            "User-Agent": "Mozilla/5.0", "Accept": "image/*", "Accept-Encoding": "identity",
        ])
    }

    /// Whatever keeps the larger address from giving a picture, the page's own is asked next. Its answer alone says whether the
    /// icon can be had. The icon says whether the site has no larger one or gave no answer.
    @Test(arguments: ["404", "403", "500", "text", "too small", "timed out", "elsewhere"], [true, false])
    func thePagesOwnAddressIsAskedIfTheLargerGivesNoPicture(larger: String, hasIcon: Bool) async throws {
        let sites = RecordingSites { url in
            switch url.absoluteString {
            case Self.page: return .page(Self.link(Self.small))
            case Self.small: return hasIcon ? .image(TestIcon.png(32, 32)) : .missing
            default:
                switch larger {
                case "text": return .image(Data("No such size".utf8))
                case "too small": return .image(TestIcon.png(16, 16))
                case "timed out": throw URLError(.timedOut)
                case "elsewhere": return .redirect("https://other.example/i.png")
                default: return RecordingSites.Reply(status: Int(larger) ?? 0)
                }
            }
        }
        let icon = try await fetchNamed(sites)
        #expect(TestIcon.size(icon?.data) == (hasIcon ? "32x32" : nil))
        #expect(icon.map { $0.largerSize == (["500", "timed out"].contains(larger) ? .unanswered : .refused) } ?? !hasIcon)
        #expect(sites.urls == [Self.page, Self.large, Self.small])
    }

    @Test func anIconFailsOnlyIfThePagesOwnAddressDoes() async throws {
        let sites = RecordingSites { url in
            if url.absoluteString == Self.small { throw URLError(.timedOut) }
            return url.absoluteString == Self.page ? .page(Self.link(Self.small)) : .missing
        }
        await #expect(throws: DomainIconFetcher.NoAnswer.namedIconFailed) { try await fetch(sites) }
        #expect(sites.urls == [Self.page, Self.large, Self.small])

        // The larger address of one icon is the next one's own.
        let shared = RecordingSites { url in
            if url.absoluteString == Self.large { throw URLError(.timedOut) }
            return url.absoluteString == Self.page ? .page(Self.link(Self.small) + Self.link(Self.large)) : .missing
        }
        await #expect(throws: DomainIconFetcher.NoAnswer.namedIconFailed) { try await fetch(shared) }
        #expect(shared.urls == [Self.page, Self.large, Self.small], "An address was asked for twice")
    }

    /// With no connection, there is no use in the second.
    @Test func offlineEndsBothRequests() async throws {
        let sites = RecordingSites { url in
            guard url.absoluteString == Self.page else { throw URLError(.notConnectedToInternet) }
            return .page(Self.link(Self.small))
        }
        await #expect(throws: DomainIconFetcher.NoAnswer.offline) { try await fetch(sites) }
        #expect(sites.urls == [Self.page, Self.large])
    }

    /// Two icons that differ only in their size lead to one request for the larger, and still at most two icons are tried.
    @Test func iconsThatDifferInSizeShareTheLargerRequest() async throws {
        let html = [16, 32, 64].map { Self.link("/i.png?w=\($0)", "rel=icon sizes=\($0)x\($0)") }.joined()
        let sites = RecordingSites { $0.absoluteString == Self.page ? .page(html) : .missing }
        #expect(try await fetch(sites) == nil)
        #expect(sites.urls == [Self.page] + [180, 64, 32].map { "https://shop.example/i.png?w=\($0)" })
    }

    // MARK: No answer

    @Test func aFailureOfTheNetworkIsNoAnswer() async throws {
        for failing in [Self.page, Self.icon] {
            // The other icon the page names gives no picture.
            let all = failing == Self.page ? [Self.page] : [Self.page, Self.icon, "https://shop.example/b.png"]
            let html = Self.link("/i.png", "rel=apple-touch-icon") + Self.link("/b.png")
            for code in [URLError.notConnectedToInternet, .timedOut, .networkConnectionLost, .serverCertificateUntrusted] {
                // With no connection, there is nothing more to try.
                let asked = code == .notConnectedToInternet ? Array(all.prefix(2)) : all
                let sites = RecordingSites { url in
                    if url.absoluteString == failing { throw URLError(code) }
                    return .page(html)
                }
                await #expect(throws: DomainIconFetcher.NoAnswer.self, "\(code)") { try await fetch(sites) }
                #expect(sites.urls == asked)
            }
            let broken = RecordingSites { $0.absoluteString == failing ? .init(status: 503) : .page(html) }
            await #expect(throws: DomainIconFetcher.NoAnswer.self) { try await fetch(broken) }
            #expect(broken.urls == all)
        }
    }

    /// The first icon a page names fails, as one at an old host for pictures would. The second is asked for, and shows.
    @Test(arguments: [URLError.Code.timedOut, .serverCertificateUntrusted, nil])
    func anIconThatFailsDoesNotHideTheNext(code: URLError.Code?) async throws {
        let html = Self.link("/broken.png", "rel=apple-touch-icon") + Self.link("/i.png")
        let sites = RecordingSites { url in
            switch url.path() {
            case "/": return .page(html)
            case "/broken.png":
                if let code { throw URLError(code) }
                return .init(status: 503)
            default: return .image(TestIcon.png(64, 64))
            }
        }
        #expect(TestIcon.size(try await fetch(sites)) == "64x64")
        #expect(sites.urls == [Self.page, "https://shop.example/broken.png", Self.icon])
    }

    /// DNS doesn't find the main domain. Only if it hasn't just answered may that mean that it doesn't exist.
    @Test func aMissingMainDomainIsToldFromAFailingNetwork() async throws {
        let sites = RecordingSites { _ in throw URLError(.cannotFindHost) }
        let fetcher = DomainIconFetcher(transport: sites, trackers: TrackerHosts([]))
        await #expect(throws: DomainIconFetcher.NoAnswer.notFound) {
            try await fetcher.iconNamedByHomePage(of: "shop.example", hasAnswered: false)
        }
        await #expect(throws: DomainIconFetcher.NoAnswer.failed) {
            try await fetcher.iconNamedByHomePage(of: "shop.example", hasAnswered: true)
        }
    }

    /// The page names an icon at a host that DNS doesn't find. The site has answered, so there is no such host (decision
    /// 0124), and the next icon is tried.
    @Test func anIconAtAMissingHostIsNone() async throws {
        let html = Self.link("https://old.shop.example/i.png", "rel=apple-touch-icon") + Self.link("/i.png")
        let sites = RecordingSites { url in
            if url.host() == "old.shop.example" { throw URLError(.cannotFindHost) }
            return url.path() == "/" ? .page(html) : .image(TestIcon.png(64, 64))
        }
        #expect(try await fetch(sites) != nil)
        #expect(sites.urls == [Self.page, "https://old.shop.example/i.png", Self.icon])
    }

    @Test func ourOwnCancellationIsNoAnswer() async throws {
        let sites = RecordingSites { _ in
            withUnsafeCurrentTask { $0?.cancel() }
            return .page(Self.link("/i.png"))
        }
        await #expect(throws: CancellationError.self) { try await Task { try await fetch(sites) }.value }
        #expect(sites.urls == [Self.page])
    }
}

/// Runs a task and adds up the processor time it takes. `time` waits for the part of the task that is ending.
private final class Stopwatch: TaskExecutor {
    private let queue = DispatchQueue(label: "stopwatch"), spent = Mutex(Duration.zero)
    var time: Duration { queue.sync { spent.withLock { $0 } } }

    func enqueue(_ job: UnownedJob) {
        queue.async {
            let start = Duration.onThisThread
            job.runSynchronously(on: self.asUnownedTaskExecutor())
            self.spent.withLock { $0 += .onThisThread - start }
        }
    }
}

/// When a main domain's home page is asked for, and what is kept of it (decision 0161).
@MainActor
@Suite(.timeLimit(.minutes(10)))
struct HomePageIconTests {
    private nonisolated static func paths(_ host: String) -> [String] {
        ["https://\(host)/apple-touch-icon.png", "https://\(host)/favicon.ico"]
    }

    private nonisolated static let page = "https://shop.example/", icon = "https://shop.example/files/i.png"
    private nonisolated static let logo = "https://files.example.com/logo.svg"
    private nonisolated static let start = Date(timeIntervalSince1970: 1_797_000_000)
    private typealias Reply = RecordingSites.Reply

    private struct Records: CompanyLogoRecords {
        let answer: @Sendable () async throws -> URL?
        func logoURL(for mainDomain: String) async throws -> URL? { try await answer() }
    }

    /// What DNS says of the logo's name.
    enum Record: Sendable { case names(String), missing, fails }

    /// Made-up DNS that answers every name alike, and counts them.
    private final class DNS: Sendable {
        private let record: Mutex<Record>
        private let count = Mutex(0)
        private let event = Mutex<(@Sendable () async throws -> Void)?>(nil)

        init(_ record: Record) { self.record = Mutex(record) }

        var asked: Int { count.withLock { $0 } }
        func answer(_ record: Record) { self.record.withLock { $0 = record } }
        /// Does `event` before each answer.
        func before(_ event: @escaping @Sendable () async throws -> Void) { self.event.withLock { $0 = event } }

        var records: Records {
            Records { [self] in
                count.withLock { $0 += 1 }
                try await event.withLock { $0 }?()
                switch record.withLock({ $0 }) {
                case .names(let url): return URL(string: url)
                case .missing: throw DomainIconFetcher.NoAnswer.notFound
                case .fails: throw DomainIconFetcher.NoAnswer.failed
                }
            }
        }
    }

    /// An account whose mail a test stores and opens, with the app in use. `shop.example` has no icon at the usual paths,
    /// and its page names one.
    @MainActor
    private final class Fixture {
        let store: MailStore
        let folder = FileManager.default.temporaryDirectory.appending(path: "HomePageIconTests-\(UUID().uuidString)")
            .appending(path: "DomainIcons", directoryHint: .isDirectory)
        let clock = Mutex(start), instant = Mutex(ContinuousClock.now)
        /// What each URL answers; any other is missing.
        let answers: Mutex<[String: @Sendable () async throws -> Reply]>
        var sites: RecordingSites!
        var icons: DomainIcons!

        init(store: MailStore? = nil, records: Records? = nil) throws {
            self.store = try store ?? .inMemory()
            try self.store.replaceSendAs([SendAsAddress(address: "sam@own.example", isPrimary: true, isDefault: true)])
            answers = Mutex([
                page: { .page("<link rel=icon href=\"/files/i.png\">") }, icon: { .image(TestIcon.png(64, 64)) },
            ])
            sites = RecordingSites { [self] url in
                try await answers.withLock { $0[url.absoluteString] }?() ?? .missing
            }
            icons = make(records: records)
        }

        /// As another launch would make them.
        func make(records: Records? = nil) -> DomainIcons {
            let icons = DomainIcons(
                store: store, fetcher: DomainIconFetcher(transport: sites, trackers: TrackerHosts([])), logoRecords: records,
                folder: folder, instant: { [self] in instant.withLock { $0 } }, isOnline: { true },
                now: { [self] in clock.withLock { $0 } })
            icons.isActive = true
            return icons
        }

        nonisolated func add(_ domain: String, labels: Set<String> = [Label.inboxID], at date: Date = start) throws {
            try store.apply(SyncBatch(messages: [Message(
                id: domain, threadID: domain, internalDate: date, labelIDs: labels, snippet: "",
                headers: MessageHeaders(subject: "Sale", from: EmailAddress(address: "news@\(domain)")), dmarcVerdict: .pass)]))
        }

        func answer(_ url: String, _ answer: @escaping @Sendable () async throws -> Reply) {
            answers.withLock { $0[url] = answer }
        }

        func pass(days: Double) {
            clock.withLock { $0 += days * 86_400 }
            instant.withLock { $0 += .seconds(days * 86_400) }
        }

        func startWalk(_ domain: String, with icons: DomainIcons? = nil) throws {
            try add(domain)
            (icons ?? self.icons).opened(
                try store.recordOpenedDomains(messageIDs: [domain], at: clock.withLock { $0 }) { _ in false })
        }

        /// Opens verified mail from `domain` and waits for the walk to end.
        func open(_ domain: String, with icons: DomainIcons? = nil) async throws {
            try startWalk(domain, with: icons)
            try await end(icons)
        }

        /// Reads the inbox and waits for the lookups it leads to.
        func lookUpInbox(with icons: DomainIcons? = nil) async throws {
            (icons ?? self.icons).inboxChanged()
            try await end(icons)
        }

        func end(_ icons: DomainIcons? = nil) async throws {
            try await wait("the lookups to end", seen: { "Asked \(sites.urls)" }) {
                let mirror = Mirror(reflecting: icons ?? self.icons!)
                return ["walks", "inboxLookups"].allSatisfy {
                    (mirror.descendant($0) as? [String: Task<Void, Never>])?.isEmpty == true
                } && mirror.descendant("inboxRead").map { Mirror(reflecting: $0).children.isEmpty } == true
            }
        }

        /// A request that asked nothing, since the store refused it, and that others can still join.
        @MainActor
        final class HeldRefusal {
            private(set) var isHeld = false
            private let gate: AsyncStream<Void>, end: AsyncStream<Void>.Continuation

            init() { (gate, end) = AsyncStream<Void>.makeStream() }

            func release() { end.finish() }

            /// Ignores a cancellation, as a request about to end would.
            func hold() async {
                isHeld = true
                await Task { [gate] in for await _ in gate {} }.value
            }
        }

        func holdNextRefusal() -> HeldRefusal {
            let refusal = HeldRefusal()
            icons.beforeRefusal = { [unowned icons = icons!] in
                icons.beforeRefusal = nil
                await refusal.hold()
            }
            return refusal
        }

        /// Looks up the company of `news.shop.example`, by an open or for the inbox.
        func ask(_ isOpened: Bool) async throws {
            if isOpened { try await open("news.shop.example") } else { try await lookUpInbox() }
        }

        /// Stores its mail, as if both paths had answered on an earlier day.
        func keepNoIcon() throws {
            try add("news.shop.example")
            let date = start - 86_400
            #expect(try store.claimIconHost("shop.example", forInboxMessage: "news.shop.example", at: date, askingAgainUpTo: .distantPast) == .claimed)
            try store.recordIconAnswer(.noIcon, host: "shop.example", claimedAt: date)
        }

        /// What is kept of the company's logo. Nil if nothing is.
        var logo: String? {
            get throws {
                try store.reader.read { db in
                    try Row.fetchOne(db, sql: "SELECT * FROM companyLogo WHERE domain = 'shop.example'").map { row in
                        let hasLogo = (row["hasLogo"] as Bool?).map { $0 ? "logo" : "none" } ?? "unknown"
                        return "\(hasLogo), \(row["daysWithoutRecord"] as Int) without a record, "
                            + "\(row["daysWithoutAnswer"] as Int) without an answer"
                    }
                }
            }
        }

        /// What `table` has for each host.
        func results(_ table: String, _ key: String) throws -> [String: String] {
            try store.reader.read { db in
                Dictionary(uniqueKeysWithValues: try Row.fetchAll(db, sql: "SELECT \(key) name, result FROM \(table)")
                    .map { ($0["name"] as String, $0["result"] as String? ?? "-") })
            }
        }

        var hosts: [String: String] { get throws { try results("iconHost", "host") } }
        var pages: [String: String] { get throws { try results("homePage", "domain") } }

        var files: [String] {
            (try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) ?? []
        }

        func remove() { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }
    }

    // MARK: Order

    /// Before an open and after one: the paths, the page, the icon, and nothing below the main domain. The icon is then the
    /// main domain's as any other is: in one file, for each sender below it, and never asked for again.
    @Test(arguments: [false, true])
    func thePageComesAfterBothPaths(isOpened: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.add("news.shop.example")
        if isOpened { try await fixture.open("news.shop.example") } else { try await fixture.lookUpInbox() }
        let asked = Self.paths("shop.example") + [Self.page, Self.icon]
        #expect(fixture.sites.urls == asked)
        #expect(fixture.icons.version == 1, "Avatars weren't told")
        #expect(try fixture.hosts == ["shop.example": "icon"] && fixture.pages == ["shop.example": "icon"])
        #expect(fixture.files.count == 1)

        fixture.pass(days: 365)
        let relaunched = fixture.make()
        for icons in [fixture.icons!, relaunched] {
            for domain in ["news.shop.example", "never.shop.example", "shop.example"] {
                #expect(await icons.icon(for: domain)?.width == 64, "\(domain)")
            }
            try await fixture.lookUpInbox(with: icons)
            for domain in ["news.shop.example", "mail.shop.example"] { try await fixture.open(domain, with: icons) }
        }
        #expect(fixture.sites.urls == asked)
    }

    @Test(arguments: ["logo", "/apple-touch-icon.png", "/favicon.ico"], [false, true])
    func noPageIsAskedForWhereAnythingBeforeItGaveAPicture(source: String, isOpened: Bool) async throws {
        let fixture = try Fixture(records: Records { source == "logo" ? URL(string: Self.logo) : nil })
        defer { fixture.remove() }
        fixture.answer(Self.logo) { .image(TestLogo.square) }
        if source != "logo" { fixture.answer("https://shop.example\(source)") { .image(TestIcon.png(64, 64)) } }
        try fixture.add("news.shop.example")
        if isOpened { try await fixture.open("news.shop.example") } else { try await fixture.lookUpInbox() }
        let expected = source == "logo" ? [Self.logo] : source == "/favicon.ico" ? Self.paths("shop.example")
            : [Self.paths("shop.example")[0]]
        #expect(fixture.sites.urls == expected)
        #expect(try fixture.pages.isEmpty)
    }

    /// The hosts below a main domain whose page names no icon are walked as before, and their pages are never asked for,
    /// though each names an icon.
    @Test func noPageBelowTheMainDomainIsAskedFor() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        fixture.answer(Self.page) { .page("<title>Shop</title>") }
        for host in ["a.mail.shop.example", "mail.shop.example"] {
            fixture.answer("https://\(host)/") { .page("<link rel=icon href=\"\(Self.icon)\">") }
        }
        try await fixture.open("a.mail.shop.example")
        let asked = Self.paths("shop.example") + [Self.page] + Self.paths("a.mail.shop.example") + Self.paths("mail.shop.example")
        #expect(fixture.sites.urls == asked)
        #expect(try fixture.pages == ["shop.example": "noIcon"])
        #expect(try fixture.hosts.values.allSatisfy { $0 == "noIcon" })

        fixture.pass(days: 365)
        try await fixture.open("a.mail.shop.example")
        #expect(fixture.sites.urls == asked, "Asked again")
        // By then a lookup for the inbox asks the main domain again, and nothing below it (decision 0174).
        try await fixture.lookUpInbox(with: fixture.make())
        #expect(fixture.sites.urls == asked + asked.prefix(3))
    }

    /// The company may publish a logo, which couldn't be told: its page isn't asked for, nor anything below, until that is
    /// known. The paths don't wait.
    @Test(arguments: [false, true])
    func thePageWaitsUntilTheLogoIsKnown(isOpened: Bool) async throws {
        let fails = Mutex(true)
        let fixture = try Fixture(records: Records {
            if fails.withLock({ $0 }) { throw URLError(.timedOut) }
            return nil
        })
        defer { fixture.remove() }
        func ask() async throws {
            if isOpened { try await fixture.open("news.shop.example") } else { try await fixture.lookUpInbox() }
        }
        try fixture.add("news.shop.example")
        try await ask()
        try await ask()
        #expect(fixture.sites.urls == Self.paths("shop.example"))
        #expect(try fixture.pages.isEmpty)

        fails.withLock { $0 = false }
        fixture.pass(days: 1)
        try await ask()
        #expect(fixture.sites.urls == Self.paths("shop.example") + [Self.page, Self.icon])
    }

    // MARK: A store from before

    /// A store as an earlier version leaves it, by default the one that didn't look for logos: a company kept as having no icon, which has had all
    /// its lookups for the inbox, and whose sender's walk is settled.
    private func storeFromBefore(
        at url: URL, settled: Bool = true, version: String = Schema.inboxLookups,
        adding add: @escaping @Sendable (Database) throws -> Void = { _ in }
    ) async throws -> MailStore {
        let queue = try DatabaseQueue(path: url.path(percentEncoded: false))
        try Schema.migrator.migrate(queue, upTo: version)
        let asked = Self.start.millisecondsSince1970 - 2 * 86_400_000
        try await queue.write { db in
            try db.execute(sql: """
                INSERT INTO iconHost (host, askedAt, result) VALUES ('shop.example', ?, 'noIcon'), ('news.shop.example', ?, 'noIcon'),
                  ('good.example', ?, 'icon');
                INSERT INTO inboxLookup (domain, askedAt, tries) VALUES ('shop.example', ?, 3), ('good.example', ?, 3);
                """, arguments: [asked, asked, asked, asked, asked])
            try add(db)
            if settled {
                try db.execute(sql: """
                    INSERT INTO openedDomain (domain, openedAt, iconAskedAt, iconResult) VALUES ('news.shop.example', 5, ?, 'noIcon')
                    """, arguments: [asked])
            }
        }
        try queue.close()
        // Opened, which migrates it, then copied to memory: a file's connections are shared between priorities, which the
        // checker of decision 0065 reports.
        let store = try MailStore.inMemory()
        try MailStore(url: url).reader.backup(to: #require(store.reader as? DatabaseQueue))
        return store
    }

    /// It is asked for its page once, by an open or for the inbox, which also asks for its paths again (decision 0174).
    @Test(arguments: [false, true], [false, true])
    func aCompanyKeptWithNoIconIsAskedOnceMore(isOpened: Bool, hasIcon: Bool) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "HomePageIconTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let fixture = try Fixture(store: try await storeFromBefore(at: folder.appending(path: "Before.sqlite")))
        defer { fixture.remove() }
        if !hasIcon { fixture.answer(Self.page) { .page("<title>Shop</title>") } }
        for domain in ["news.shop.example", "good.example"] { try fixture.add(domain) }
        func ask() async throws {
            if isOpened {
                for domain in ["news.shop.example", "good.example"] { try await fixture.open(domain) }
            } else {
                try await fixture.lookUpInbox()
            }
        }
        // A push can sync with the app not in use.
        fixture.icons.isActive = false
        if !isOpened { try await ask() }
        #expect(fixture.sites.urls.isEmpty)
        fixture.icons.isActive = true
        try await ask()
        let asked = (isOpened ? [] : Self.paths("shop.example")) + [Self.page] + (hasIcon ? [Self.icon] : [])
        #expect(fixture.sites.urls == asked)
        // The first open of the other company settles its walk, which tells the avatars too.
        #expect(fixture.icons.version == (hasIcon ? 1 : 0) + (isOpened ? 1 : 0))
        for _ in 0..<5 {
            fixture.pass(days: 1)
            try await ask()
        }
        #expect(fixture.sites.urls == asked)
        #expect((await fixture.icons.icon(for: "news.shop.example") != nil) == hasIcon)
    }

    /// DNS never found the main domain, which was then kept as having no icon. Its page can't be found either: the hosts below
    /// are still asked, and once one answers it is asked for no more.
    @Test func aMissingMainDomainKeptFromBeforeHoldsNothingUp() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "HomePageIconTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let fixture = try Fixture(store: try await storeFromBefore(at: folder.appending(path: "Before.sqlite"), settled: false))
        defer { fixture.remove() }
        fixture.answer(Self.page) { throw URLError(.cannotFindHost) }
        let below = "https://mail.shop.example/apple-touch-icon.png"
        fixture.answer(below) { .image(TestIcon.png(64, 64)) }
        try await fixture.open("news.shop.example")
        #expect(fixture.sites.urls == [Self.page])
        #expect(try fixture.pages == ["shop.example": "notFound"])

        fixture.pass(days: 1)
        try await fixture.open("mail.shop.example")
        #expect(fixture.sites.urls == [Self.page, Self.page, below])
        #expect(try fixture.pages == ["shop.example": "noIcon"])
        fixture.pass(days: 1)
        try await fixture.open("news.shop.example")
        #expect(fixture.sites.urls.count == 3)
    }

    /// The same where this version finds that there is no main domain: no page of it is ever asked for.
    @Test func aMissingMainDomainHasNoPage() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        fixture.answer(Self.paths("shop.example")[0]) { throw URLError(.cannotFindHost) }
        try await fixture.open("news.shop.example")
        #expect(try fixture.hosts["shop.example"] == "noIcon")
        fixture.pass(days: 2)
        try await fixture.open("mail.shop.example")
        try await fixture.lookUpInbox()
        #expect(!fixture.sites.urls.contains(Self.page))
    }

    // MARK: With the logo's record (decision 0155)

    /// No such record, then neither path: the page is asked for in the same lookup, and the site's answer settles that there is
    /// no logo, whatever becomes of the page.
    @Test(arguments: [false, true], [false, true])
    func withNoRecordThePageIsAskedForInTheSameLookup(isOpened: Bool, pageAnswers: Bool) async throws {
        let dns = DNS(.missing), fixture = try Fixture(records: dns.records)
        defer { fixture.remove() }
        if !pageAnswers { fixture.answer(Self.page) { throw URLError(.timedOut) } }
        try fixture.add("news.shop.example")
        try await fixture.ask(isOpened)
        #expect(fixture.sites.urls == Self.paths("shop.example") + [Self.page] + (pageAnswers ? [Self.icon] : []))
        #expect(try fixture.logo == "none, 1 without a record, 0 without an answer")
        #expect(try fixture.pages == ["shop.example": pageAnswers ? "icon" : "-"])
        fixture.pass(days: 1)
        try await fixture.ask(isOpened)
        #expect(dns.asked == 1)
        #expect(fixture.sites.urls.filter { $0 == Self.page }.count == (pageAnswers ? 1 : 2))
    }

    /// The paths answered before, so only the page can show that the network works. Until it answers, "no such record" isn't
    /// kept.
    @Test(arguments: [false, true], [URLError.Code.timedOut, .cannotFindHost, nil])
    func thePagesAnswerSettlesThatThereIsNoRecord(isOpened: Bool, code: URLError.Code?) async throws {
        let dns = DNS(.missing), fixture = try Fixture(records: dns.records)
        defer { fixture.remove() }
        try fixture.keepNoIcon()
        let page = try #require(fixture.answers.withLock { $0 }[Self.page])
        // Nothing below answers either.
        for url in Self.paths("news.shop.example") { fixture.answer(url) { throw URLError(.timedOut) } }
        if let code { fixture.answer(Self.page) { throw URLError(code) } }
        try await fixture.ask(isOpened)
        #expect(fixture.sites.urls.first == Self.page)
        #expect(try fixture.logo == "\(code == nil ? "none" : "unknown"), 1 without a record, 0 without an answer")
        guard code != nil else {
            #expect(fixture.sites.urls == [Self.page, Self.icon])
            return
        }
        fixture.answer(Self.page, page)
        fixture.pass(days: 1)
        try await fixture.ask(isOpened)
        #expect(dns.asked == 2)
        #expect(fixture.sites.urls.suffix(2) == [Self.page, Self.icon])
        #expect(try fixture.logo == "none, 2 without a record, 0 without an answer")
    }

    /// The logo can never be looked up, by its name or by its file. The page waits for two days, and is asked for on the third:
    /// before an open that is the last of the three lookups. The logo is still asked for, and shows once there is one.
    @Test(arguments: [Record.fails, .names(logo)], [false, true])
    func aLogoThatNeverAnswersDoesNotHideTheIcon(record: Record, isOpened: Bool) async throws {
        let dns = DNS(record), fixture = try Fixture(records: dns.records)
        defer { fixture.remove() }
        fixture.answer(Self.logo) { .init(status: 503) }
        try fixture.add("news.shop.example")
        for day in 1...3 {
            for _ in 0..<2 { try await fixture.ask(isOpened) }
            #expect(dns.asked == day)
            #expect(fixture.sites.urls.filter { $0 != Self.logo }
                == Self.paths("shop.example") + (day == 3 ? [Self.page, Self.icon] : []), "Day \(day)")
            #expect(try fixture.logo == "unknown, 0 without a record, \(day) without an answer")
            fixture.pass(days: 1)
        }
        #expect(await fixture.icons.icon(for: "news.shop.example") != nil)

        fixture.answer(Self.logo) { .image(TestLogo.square) }
        dns.answer(.names(Self.logo))
        try await fixture.ask(true)
        #expect(await fixture.icons.logo(for: "shop.example") != nil)
        #expect(fixture.sites.urls.filter { $0 == Self.page }.count == 1)
    }

    /// Nor does it hide an icon at a host below: with none on the page either, the hosts below are walked that day.
    @Test func aLogoThatNeverAnswersDoesNotHideAnIconBelow() async throws {
        let dns = DNS(.fails), fixture = try Fixture(records: dns.records)
        defer { fixture.remove() }
        fixture.answer(Self.page) { .page("") }
        let below = "https://news.shop.example/apple-touch-icon.png"
        fixture.answer(below) { .image(TestIcon.png(64, 64)) }
        for _ in 1...3 {
            #expect(!fixture.sites.urls.contains(below))
            try await fixture.open("news.shop.example")
            fixture.pass(days: 1)
        }
        #expect(fixture.sites.urls == Self.paths("shop.example") + [Self.page, below])
    }

    /// Mail archived while the logo is asked for ends the lookup, which says nothing of the logo, so no day is counted.
    @Test func aLookupThatMayNotGoOnIsNoFailureOfTheLogo() async throws {
        let dns = DNS(.names(Self.logo)), fixture = try Fixture(records: dns.records)
        defer { fixture.remove() }
        try fixture.add("news.shop.example")
        dns.before { [unowned fixture] in try fixture.add("news.shop.example", labels: []) }
        try await fixture.lookUpInbox()
        #expect(fixture.sites.urls.isEmpty)
        #expect(try fixture.logo == "unknown, 0 without a record, 0 without an answer")
    }

    /// A record whose logo the app can't take gives no picture, so the lookup goes on to the paths and the page. All of it is
    /// settled at once.
    @Test(arguments: ["http://files.example.com/logo.svg", logo], [false, true])
    func aRefusedLogoLeadsToThePage(url: String, isOpened: Bool) async throws {
        let dns = DNS(.names(url)), fixture = try Fixture(records: dns.records)
        defer { fixture.remove() }
        fixture.answer(Self.logo) { .image(TestLogo.file("<image/>")) }
        try fixture.add("news.shop.example")
        for _ in 0..<3 {
            try await fixture.ask(isOpened)
            fixture.pass(days: 1)
        }
        #expect(fixture.sites.urls
            == (url == Self.logo ? [Self.logo] : []) + Self.paths("shop.example") + [Self.page, Self.icon])
        #expect(dns.asked == 1)
        #expect(try fixture.logo == "none, 0 without a record, 0 without an answer")
    }

    /// One walk finds that there is no record. Another starts as the paths are asked, when that isn't settled and the name was
    /// asked today already. The second doesn't keep the first from the page.
    @Test func aWalkThatDoesNotKnowTheLogoHoldsNoOtherUp() async throws {
        let (gate, release) = AsyncStream<Void>.makeStream()
        let dns = DNS(.missing), fixture = try Fixture(records: dns.records)
        defer { fixture.remove() }
        fixture.answer(Self.paths("shop.example")[1]) {
            for await _ in gate { break }
            return .missing
        }
        try fixture.startWalk("news.shop.example")
        try await wait("the second path") { fixture.sites.urls.count == 2 }
        let joins = fixture.icons.countJoins()
        try fixture.startWalk("mail.shop.example")
        try await wait("the second walk to wait for the paths") { joins.count == 1 }
        release.finish()
        try await fixture.end()
        #expect(dns.asked == 1)
        #expect(fixture.sites.urls == Self.paths("shop.example") + [Self.page, Self.icon])
    }

    /// A store from the version that first looked for logos in DNS, by what it kept of the logo of a company with no icon. An
    /// open asks only for what isn't known. A lookup for the inbox asks for all of it again, unless there is a logo (decision
    /// 0174).
    struct KeptLogo: Sendable {
        let hasLogo: String, daysWithoutRecord: Int, names: Int, urls: [String]
    }

    @Test(arguments: [
        KeptLogo(hasLogo: "0", daysWithoutRecord: 1, names: 0, urls: [page, icon]),
        KeptLogo(hasLogo: "1", daysWithoutRecord: 0, names: 0, urls: []),
        KeptLogo(hasLogo: "NULL", daysWithoutRecord: 2, names: 1, urls: [page, icon]),
        KeptLogo(hasLogo: "NULL", daysWithoutRecord: 0, names: 1, urls: [page, icon]),
    ], [false, true])
    func aStoreThatKnowsOfLogosIsAskedForThePage(kept: KeptLogo, isOpened: Bool) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "HomePageIconTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = try await storeFromBefore(at: folder.appending(path: "Before.sqlite"), version: Schema.logoRecordsMissing) {
            try $0.execute(sql: """
                INSERT INTO companyLogo (domain, askedAt, hasLogo, daysWithoutRecord)
                VALUES ('shop.example', 5, \(kept.hasLogo), \(kept.daysWithoutRecord))
                """)
        }
        let dns = DNS(.missing), fixture = try Fixture(store: store, records: dns.records)
        defer { fixture.remove() }
        try fixture.add("news.shop.example")
        for _ in 0..<3 {
            try await fixture.ask(isOpened)
            fixture.pass(days: 1)
        }
        let asksAgain = !isOpened && kept.hasLogo != "1"
        #expect(dns.asked == (asksAgain ? 1 : kept.names))
        #expect(fixture.sites.urls == (asksAgain ? Self.paths("shop.example") : []) + kept.urls)
        #expect(try fixture.logo?.hasPrefix(kept.hasLogo == "1" ? "logo" : "none") == true)
    }

    // MARK: A lookup with every step

    /// Before an open, one lookup with every redirect: one name, then 24 requests, for the main domain and its logo's file.
    @Test func aWholeLookupHasALimit() async throws {
        let dns = DNS(.names("https://files.example.com/0")), fixture = try Fixture(records: dns.records)
        defer { fixture.remove() }
        let links = (1...5).map { "<link rel=icon href=/icon\($0)>" }.joined()
        fixture.sites = RecordingSites { url in
            let redirects = url.query()?.count ?? 0
            if redirects < 3 { return .redirect(url.path() + "?" + String(repeating: "x", count: redirects + 1)) }
            return url.path() == "/" ? .page(links) : .image(Data("no picture".utf8))
        }
        fixture.icons = fixture.make(records: dns.records)
        try fixture.add("k7f3.mail.shop.example")
        for _ in 0..<5 {
            try await fixture.lookUpInbox()
            fixture.pass(days: 1)
        }
        #expect(dns.asked == 1)
        let urls = fixture.sites.requests.compactMap(\.url)
        #expect(urls.filter { $0.query() == nil }.map(\.absoluteString) == ["https://files.example.com/0"]
            + Self.paths("shop.example") + [Self.page, "https://shop.example/icon1", "https://shop.example/icon2"])
        #expect(urls.count == 24)
        #expect(Set(urls.compactMap { $0.host() }) == ["files.example.com", "shop.example"])
    }

    /// Each step of a lookup that comes to the last: the name, the logo's file, both paths, the page and the icon.
    private nonisolated static let steps = ["name", logo] + paths("shop.example") + [page, icon]

    /// A fixture whose lookup goes through every step, and does `event` right before the one at `step` is answered.
    private func fixture(
        at step: String, _ event: @escaping @Sendable (Fixture) async throws -> Void
    ) throws -> Fixture {
        let dns = DNS(.names(Self.logo)), fixture = try Fixture(records: dns.records)
        fixture.answer(Self.logo) { .image(TestLogo.file("<image/>")) }
        if step == "name" {
            dns.before { [unowned fixture] in try await event(fixture) }
        } else {
            let before = fixture.answers.withLock { $0 }[step]
            fixture.answer(step) { [unowned fixture] in
                try await event(fixture)
                return try await before?() ?? .missing
            }
        }
        return fixture
    }

    private func stepsUpTo(_ step: String) throws -> [String] {
        Array(Self.steps.prefix(through: try #require(Self.steps.firstIndex(of: step))))
    }

    @Test(arguments: steps)
    func mailArchivedAtAnyStepEndsTheLookup(step: String) async throws {
        let fixture = try fixture(at: step) { try $0.add("news.shop.example", labels: []) }
        defer { fixture.remove() }
        try fixture.add("news.shop.example")
        try await fixture.lookUpInbox()
        #expect(try ["name"] + fixture.sites.urls == stepsUpTo(step))
    }

    /// Sign-out as a step is answered: nothing more is asked, and nothing is kept.
    @Test(arguments: steps, [false, true])
    func signOutAtAnyStepKeepsNothing(step: String, isOpened: Bool) async throws {
        let (over, isOver) = AsyncStream<Void>.makeStream()
        let fixture = try fixture(at: step) { fixture in
            // In a task of its own, which ignores the cancellation, as an answer already on its way would.
            try await Task { @MainActor in
                fixture.icons.cancelRequests()
                try fixture.store.eraseAll()
                try await fixture.icons.removeAll()
            }.value
            isOver.finish()
        }
        defer { fixture.remove() }
        try fixture.add("news.shop.example")
        if isOpened { try fixture.startWalk("news.shop.example") } else { fixture.icons.inboxChanged() }
        for await _ in over {}
        try await Task.sleep(for: .milliseconds(200))
        #expect(try ["name"] + fixture.sites.urls == stepsUpTo(step))
        #expect(try fixture.pages.isEmpty && fixture.hosts.isEmpty && fixture.logo == nil && fixture.files.isEmpty)
    }

    /// The app is left as a step is answered: that lookup ends as it would have, and the next company's starts only once the
    /// app is in use again.
    @Test(arguments: steps)
    func leavingTheAppAtAnyStepStartsNoOtherLookup(step: String) async throws {
        let fixture = try fixture(at: step) { fixture in
            await MainActor.run { fixture.icons.isActive = false }
            try fixture.add("other.example")
            await MainActor.run { fixture.icons.inboxChanged() }
        }
        defer { fixture.remove() }
        try fixture.add("news.shop.example")
        try await fixture.lookUpInbox()
        #expect(["name"] + fixture.sites.urls == Self.steps)
        #expect(await fixture.icons.icon(for: "news.shop.example") != nil)
        fixture.icons.isActive = true
        try await wait("the other company") { fixture.sites.urls.contains("https://other.example/") }
        try await fixture.end()
        #expect(!fixture.sites.urls.dropFirst(Self.steps.count - 1).contains { $0.contains("shop.example") })
    }

    // MARK: Suspension

    /// The app is left as each kind of request is under way: the logo's DNS record and file, the icon at both paths, the
    /// page and the icon it names. Each then ends in a way that says "none". It isn't kept where the app was away long enough
    /// to be suspended, on three days after an open, and the picture shows once the request is answered. An app away for a
    /// second keeps it.
    @Test(arguments: steps, [(false, 60.0), (true, 60.0), (false, 1.0), (true, 1.0)])
    func anAnswerThatASuspensionMayHaveCutOffIsNotKept(step: String, _ way: (isOpened: Bool, away: Double)) async throws {
        let (isOpened, away) = way, isOfTheLogo = step == "name" || step == Self.logo
        let dns = DNS(step == "name" ? .missing : .names(Self.logo)), fixture = try Fixture(records: dns.records)
        defer { fixture.remove() }
        fixture.answer(Self.logo) { .image(TestLogo.file("<image/>")) }
        if step != Self.page, step != Self.icon { fixture.answer(Self.page) { .page("<title>Shop</title>") } }
        let working = fixture.answers.withLock { $0 }[step]
        let leave: @Sendable () async -> Void = { [unowned fixture] in
            await MainActor.run {
                fixture.icons.isActive = false
                fixture.pass(days: away / 86_400)
            }
        }
        if step == "name" {
            dns.before(leave)
        } else {
            fixture.answer(step) {
                await leave()
                // One of the system's errors that count as the site's answer.
                throw URLError(.unknown)
            }
        }
        try fixture.add("news.shop.example")
        // Three lookups for the inbox are all that a company gets.
        let isKept = away < 5, days = isKept || !isOpened ? 1 : 3
        for _ in 0..<days {
            try await fixture.ask(isOpened)
            fixture.icons.isActive = true
            fixture.pass(days: 1)
        }
        dns.before {}
        dns.answer(.names(Self.logo))
        fixture.answer(step) { try await working?() ?? .image(TestIcon.png(64, 64)) }
        if isOfTheLogo { fixture.answer(Self.logo) { .image(TestLogo.square) } }
        try await fixture.ask(isOpened)
        let isShown = isOfTheLogo ? await fixture.icons.logo(for: "news.shop.example") != nil
            : await fixture.icons.icon(for: "news.shop.example") != nil
        #expect(isShown != isKept, "Asked \(fixture.sites.urls)")
    }

    /// DNS doesn't find the logo's record or the main domain, and then the app is suspended. A site that answers once it is
    /// back says nothing of the network from before.
    @Test func anAnswerAfterASuspensionSettlesNothingFromBeforeIt() async throws {
        let dns = DNS(.missing), fixture = try Fixture(records: dns.records), below = Self.paths("news.shop.example")[0]
        defer { fixture.remove() }
        for path in Self.paths("shop.example") { fixture.answer(path) { throw URLError(.cannotFindHost) } }
        fixture.answer(below) { [unowned fixture] in
            await MainActor.run {
                fixture.icons.isActive = false
                fixture.pass(days: 1.0 / 24)
                fixture.icons.isActive = true
            }
            return .image(TestIcon.png(64, 64))
        }
        try await fixture.open("news.shop.example")
        #expect(fixture.sites.urls == [Self.paths("shop.example")[0], below])
        #expect(await fixture.icons.icon(for: "news.shop.example") != nil)
        #expect(try fixture.logo == "unknown, 1 without a record, 0 without an answer")
        #expect(try fixture.hosts["shop.example"] == "notFound")
    }

    /// Nor is a day on which it cuts off the icon a page names one of the three after which the page counts as naming none.
    /// Also where the phone's clock is set back meanwhile, by more than the time away.
    @Test(arguments: [0.0, 2]) func aSuspensionIsNoDayWithoutTheIcon(hoursSetBack: Double) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        fixture.answer(Self.icon) { [unowned fixture] in
            await MainActor.run {
                fixture.icons.isActive = false
                fixture.pass(days: 1.0 / 24)
                fixture.clock.withLock { $0 -= hoursSetBack * 3_600 }
            }
            throw URLError(.networkConnectionLost)
        }
        for _ in 0..<4 {
            try await fixture.open("news.shop.example")
            fixture.icons.isActive = true
            fixture.pass(days: 2)
        }
        fixture.answer(Self.icon) { .image(TestIcon.png(64, 64)) }
        try await fixture.open("news.shop.example")
        #expect(await fixture.icons.icon(for: "news.shop.example") != nil)
    }

    // MARK: No answer

    /// The page or the icon it names can't be reached: nothing is kept, nothing below is asked, and the page is asked for
    /// again a day later at the earliest.
    @Test(arguments: [page, icon], [URLError.Code.timedOut, .serverCertificateUntrusted, nil])
    func aFailureKeepsNothingAndIsTriedOnceADay(failing: String, code: URLError.Code?) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        fixture.answer(failing) {
            if let code { throw URLError(code) }
            return .init(status: 503)
        }
        let attempt = failing == Self.page ? [Self.page] : [Self.page, Self.icon]
        try await fixture.open("news.shop.example")
        #expect(fixture.sites.urls == Self.paths("shop.example") + attempt)
        #expect(try fixture.pages == ["shop.example": "-"] && fixture.hosts == ["shop.example": "noIcon"])
        fixture.pass(days: 0.99)
        for domain in ["news.shop.example", "mail.shop.example"] { try await fixture.open(domain) }
        try await fixture.lookUpInbox(with: fixture.make())
        #expect(fixture.sites.urls == Self.paths("shop.example") + attempt, "Asked again within a day")

        fixture.pass(days: 0.02)
        try await fixture.open("news.shop.example")
        #expect(fixture.sites.urls == Self.paths("shop.example") + attempt + attempt)
        fixture.answer(failing) { failing == Self.page ? .page("") : .image(TestIcon.png(64, 64)) }
        fixture.pass(days: 1)
        try await fixture.open("news.shop.example")
        #expect(try fixture.pages == ["shop.example": failing == Self.page ? "noIcon" : "icon"])
    }

    /// The page comes, but the icon it names always fails. The page is asked for on three days, and then counts as naming none:
    /// it is never asked for again, and the hosts below have their turn that day, or at an open if that came of the inbox.
    @Test(arguments: [false, true])
    func anIconThatAlwaysFailsHoldsTheHostsBelowForTwoDays(isOpened: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        fixture.answer(Self.icon) { .init(status: 503) }
        let below = "https://news.shop.example/apple-touch-icon.png"
        fixture.answer(below) { .image(TestIcon.png(48, 48)) }
        try fixture.add("news.shop.example")
        var asked = Self.paths("shop.example")
        for day in 1...3 {
            for _ in 0..<2 { try await fixture.ask(isOpened) }
            asked += [Self.page, Self.icon]
            if day == 3, isOpened { asked.append(below) }
            #expect(fixture.sites.urls == asked, "Day \(day)")
            #expect(try fixture.pages == ["shop.example": day == 3 ? "noIcon" : "-"], "Day \(day)")
            fixture.pass(days: 1)
        }
        if !isOpened { asked.append(below) }
        for _ in 0..<4 {
            try await fixture.lookUpInbox(with: fixture.make())
            try await fixture.open("news.shop.example")
            #expect(fixture.sites.urls == asked)
            fixture.pass(days: 1)
        }
        #expect(await fixture.icons.icon(for: "news.shop.example")?.width == 48)
    }

    /// Only days on which the page came count, and they needn't follow each other. An icon that works again by the third day
    /// is kept.
    @Test func aDayWithoutThePageSaysNothingOfItsIcon() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let page = try #require(fixture.answers.withLock { $0 }[Self.page])
        fixture.answer(Self.icon) { .init(status: 503) }
        for pageComes in [true, false, false, true, false] {
            fixture.answer(Self.page) { pageComes ? try await page() : .init(status: 503) }
            try await fixture.open("news.shop.example")
            #expect(try fixture.pages == ["shop.example": "-"])
            fixture.pass(days: 1)
        }
        fixture.answer(Self.page, page)
        fixture.answer(Self.icon) { .image(TestIcon.png(64, 64)) }
        try await fixture.open("news.shop.example")
        #expect(try fixture.pages == ["shop.example": "icon"])
        #expect(await fixture.icons.icon(for: "news.shop.example")?.width == 64)
    }

    /// Before an open, a page that never answers is asked for within the three lookups of decision 0157.
    @Test func thePageHasNoMoreTriesBeforeAnOpen() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        fixture.answer(Self.page) { throw URLError(.timedOut) }
        try fixture.add("news.shop.example")
        for _ in 0..<6 {
            for _ in 0..<2 { try await fixture.lookUpInbox(with: fixture.make()) }
            fixture.pass(days: 1)
        }
        #expect(fixture.sites.urls == Self.paths("shop.example") + Array(repeating: Self.page, count: 3))
        try await fixture.open("news.shop.example")
        #expect(fixture.sites.urls.filter { $0 == Self.page }.count == 4)
    }

    // MARK: The right to ask

    /// The mail that led to a lookup is archived as the site answers: no further request is made, unless mail from the company
    /// was opened.
    @Test(arguments: [paths("shop.example")[1], page], [false, true])
    func mailArchivedDuringALookupEndsIt(at url: String, isOpened: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let before = try #require(fixture.answers.withLock { $0 }[Self.page])
        fixture.answer(url) { [fixture] in
            if isOpened {
                try fixture.store.recordOpenedDomains(messageIDs: ["news.shop.example"], at: Self.start) { _ in false }
            }
            try fixture.add("news.shop.example", labels: [])
            return url == Self.page ? try await before() : .missing
        }
        try fixture.add("news.shop.example")
        try await fixture.lookUpInbox()
        let all = Self.paths("shop.example") + [Self.page, Self.icon]
        #expect(fixture.sites.urls == (isOpened ? all : Array(all.prefix(url == Self.page ? 3 : 2))))
    }

    // MARK: Two lookups at once

    /// A walk begins while another, or a lookup for the inbox, asks for the page. Both get its answer. After a failure neither
    /// asks again that day. The next test has the lookup for the inbox come second.
    @Test(arguments: [false, true], [false, true])
    func twoLookupsAtOnceAskForThePageOnce(isFirstOpened: Bool, pageAnswers: Bool) async throws {
        let (gate, release) = AsyncStream<Void>.makeStream()
        let fixture = try Fixture()
        defer { fixture.remove() }
        fixture.answer(Self.page) {
            for await _ in gate { break }
            return pageAnswers ? .page("<link rel=icon href=\"/files/i.png\">") : .init(status: 503)
        }
        try fixture.add("news.shop.example")
        if isFirstOpened { try fixture.startWalk("news.shop.example") } else { fixture.icons.inboxChanged() }
        try await wait("the page") { fixture.sites.urls.contains(Self.page) }
        let joins = fixture.icons.countJoins()
        try fixture.startWalk("mail.shop.example")
        try await wait("the walk to join the first lookup") { joins.count == 1 }
        release.finish()
        try await fixture.end()
        let asked = Self.paths("shop.example") + [Self.page] + (pageAnswers ? [Self.icon] : [])
        #expect(fixture.sites.urls == asked)

        fixture.pass(days: 0.99)
        for domain in ["news.shop.example", "mail.shop.example"] { try await fixture.open(domain) }
        #expect(fixture.sites.urls == asked, "Asked again within a day")
        fixture.pass(days: 0.02)
        for domain in ["news.shop.example", "mail.shop.example"] { try await fixture.open(domain) }
        #expect(fixture.sites.urls == asked + (pageAnswers ? [] : [Self.page]))
    }

    /// Three newer companies have every place, so this one waits, on a list read before anything asked it. A walk then asks for
    /// its page, and the company's turn for the inbox comes meanwhile, once a place is free. All that it may be asked has been
    /// asked that day, so no lookup is made. After a failure the next day's asks.
    @Test(arguments: [false, true])
    func aLookupForTheInboxLeavesThePageToAWalk(pageAnswers: Bool) async throws {
        let (gate, release) = AsyncStream<Void>.makeStream(), (place, freePlace) = AsyncStream<Void>.makeStream()
        let fixture = try Fixture()
        defer { fixture.remove() }
        let before = try #require(fixture.answers.withLock { $0 }[Self.page])
        fixture.answer(Self.page) {
            for await _ in gate { break }
            return pageAnswers ? try await before() : .init(status: 503)
        }
        let newer = (0..<3).map { "firm\($0).example" }
        for domain in newer {
            try fixture.add(domain, at: Self.start + 60)
            fixture.answer(Self.paths(domain)[0]) {
                for await _ in place { break }
                return .image(TestIcon.png(64, 64))
            }
        }
        try fixture.add("news.shop.example")
        func asked() -> [String] { fixture.sites.urls.filter { $0.contains("shop.example") } }
        fixture.icons.inboxChanged()
        try await wait("the newer companies") { fixture.sites.urls.count == newer.count }
        #expect(asked().isEmpty)
        try fixture.startWalk("mail.shop.example")
        try await wait("the page") { asked().last == Self.page }
        freePlace.finish()
        try await wait("the company's turn") {
            (Mirror(reflecting: fixture.icons!).descendant("inboxLookups") as? [String: Task<Void, Never>])?.isEmpty == true
        }
        release.finish()
        try await fixture.end()
        let first = Self.paths("shop.example") + [Self.page] + (pageAnswers ? [Self.icon] : [])
        #expect(asked() == first)

        fixture.pass(days: 0.99)
        try await fixture.lookUpInbox()
        #expect(asked() == first, "Asked again within a day")
        fixture.pass(days: 0.02)
        try await fixture.lookUpInbox()
        #expect(asked() == first + (pageAnswers ? [] : [Self.page]))
    }

    /// `mail` asks for the page before the main domain has answered at the paths, so it may not. `news` asks once it has, and
    /// finds the request of `mail` still there. Returns with `news` waiting for it.
    private func joinARefusedRequest(_ fixture: Fixture) async throws -> Fixture.HeldRefusal {
        let (gate, release) = AsyncStream<Void>.makeStream()
        fixture.answer(Self.paths("shop.example")[1]) {
            for await _ in gate { break }
            return .missing
        }
        try fixture.startWalk("news.shop.example")
        try await wait("the second path") { fixture.sites.urls.count == 2 }
        let refusal = fixture.holdNextRefusal()
        try fixture.startWalk("mail.shop.example")
        try await wait("the refusal") { refusal.isHeld }
        let joins = fixture.icons.countJoins()
        release.finish()
        try await wait("the walk to join the request") { joins.count == 1 }
        return refusal
    }

    /// The other walk's "not yet" isn't "no icon": the page is asked for, once, and nothing below the main domain.
    @Test func aWalkDoesNotTakeAnothersRefusalOfThePageForItsOwn() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let refusal = try await joinARefusedRequest(fixture)
        #expect(fixture.sites.urls == Self.paths("shop.example"))
        refusal.release()
        try await fixture.end()
        #expect(fixture.sites.urls == Self.paths("shop.example") + [Self.page, Self.icon])
        #expect(try fixture.pages == ["shop.example": "icon"])
    }

    /// Sign-out while one walk waits for the other's refusal: neither asks for anything, though the next account has the same
    /// mail and could.
    @Test func signOutDuringARefusalAsksAndKeepsNothing() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let refusal = try await joinARefusedRequest(fixture)
        let walks = try #require(
            Mirror(reflecting: fixture.icons!).descendant("walks") as? [String: Task<Void, Never>])
        #expect(walks.count == 2)
        fixture.icons.cancelRequests()
        try fixture.store.eraseAll()
        try await fixture.icons.removeAll()
        #expect(try fixture.pages.isEmpty && fixture.hosts.isEmpty && fixture.files.isEmpty)

        try fixture.store.replaceSendAs([SendAsAddress(address: "sam@own.example", isPrimary: true, isDefault: true)])
        try fixture.keepNoIcon()
        try fixture.store.recordOpenedDomains(messageIDs: ["news.shop.example"], at: Self.start) { _ in false }
        refusal.release()
        for walk in walks.values { await walk.value }
        #expect(fixture.sites.urls == Self.paths("shop.example"))
        #expect(try fixture.pages.isEmpty && fixture.files.isEmpty)
    }

    /// The mail that led to a lookup for the inbox is archived before the main domain is asked, so it may not be. An opened
    /// mail's walk, which waits for that lookup, may ask.
    @Test func aWalkDoesNotTakeAnArchivedMailsRefusalOfTheHostForItsOwn() async throws {
        let dns = DNS(.missing), fixture = try Fixture(records: dns.records)
        defer { fixture.remove() }
        let path = Self.paths("shop.example")[0]
        fixture.answer(path) { .image(TestIcon.png(64, 64)) }
        try fixture.add("news.shop.example")
        dns.before { [unowned fixture] in try fixture.add("news.shop.example", labels: []) }
        let refusal = fixture.holdNextRefusal(), joins = fixture.icons.countJoins()
        fixture.icons.inboxChanged()
        try await wait("the refusal") { refusal.isHeld }
        try fixture.startWalk("mail.shop.example")
        try await wait("the walk to join the request") { joins.count == 1 }
        #expect(fixture.sites.urls.isEmpty)
        refusal.release()
        try await fixture.end()
        #expect(fixture.sites.urls == [path])
        #expect(await fixture.icons.icon(for: "mail.shop.example") != nil)
    }

    /// The same for the logo, with the mail archived right after its lookup was allowed.
    @Test func aWalkDoesNotTakeAnArchivedMailsRefusalOfTheLogoForItsOwn() async throws {
        let dns = DNS(.names(Self.logo)), fixture = try Fixture(records: dns.records)
        defer { fixture.remove() }
        fixture.answer(Self.logo) { .image(TestLogo.square) }
        try fixture.add("news.shop.example")
        try await #require(fixture.store.reader as? DatabaseQueue).write { db in
            try db.execute(sql: """
                CREATE TRIGGER archive AFTER INSERT ON inboxLookup BEGIN UPDATE thread SET isInInbox = 0; END
                """)
        }
        let refusal = fixture.holdNextRefusal(), joins = fixture.icons.countJoins()
        fixture.icons.inboxChanged()
        try await wait("the refusal") { refusal.isHeld }
        try fixture.startWalk("mail.shop.example")
        try await wait("the walk to join the request") { joins.count == 1 }
        #expect(dns.asked == 0)
        refusal.release()
        try await fixture.end()
        #expect(dns.asked == 1)
        // The first lookup may go on to the paths, now that mail from the company was opened.
        #expect(fixture.sites.urls.filter { $0 == Self.logo }.count == 1)
        #expect(await fixture.icons.logo(for: "mail.shop.example") != nil)
    }

    /// The same for the page, with the mail archived as the last path answers.
    @Test func aWalkDoesNotTakeAnArchivedMailsRefusalOfThePageForItsOwn() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        fixture.answer(Self.paths("shop.example")[1]) { [unowned fixture] in
            try fixture.add("news.shop.example", labels: [])
            return .missing
        }
        try fixture.add("news.shop.example")
        let refusal = fixture.holdNextRefusal(), joins = fixture.icons.countJoins()
        fixture.icons.inboxChanged()
        try await wait("the refusal") { refusal.isHeld }
        try fixture.startWalk("mail.shop.example")
        try await wait("the walk to join the request") { joins.count == 1 }
        #expect(fixture.sites.urls == Self.paths("shop.example"))
        refusal.release()
        try await fixture.end()
        #expect(fixture.sites.urls == Self.paths("shop.example") + [Self.page, Self.icon])
        #expect(await fixture.icons.icon(for: "mail.shop.example") != nil)
    }

    /// The paths have no icon, and another lookup's icon from the page is kept before the walk asks whether it may ask for the
    /// page. The walk ends with that icon, and asks for neither the page nor a host below. A trigger stands for the other
    /// lookup: it writes as this walk keeps that there is no logo, which comes between the two.
    @Test func aWalkTakesThePagesIconThatCameAfterThePaths() async throws {
        let dns = DNS(.missing), fixture = try Fixture(records: dns.records)
        defer { fixture.remove() }
        try await #require(fixture.store.reader as? DatabaseQueue).write { db in
            try db.execute(sql: """
                CREATE TRIGGER land AFTER UPDATE OF hasLogo ON companyLogo WHEN NEW.hasLogo = 0 BEGIN
                  INSERT INTO homePage (domain, askedAt, result) VALUES ('shop.example', NEW.askedAt, 'icon');
                  UPDATE iconHost SET result = 'icon' WHERE host = 'shop.example';
                END
                """)
        }
        try await fixture.open("news.shop.example")
        #expect(fixture.sites.urls == Self.paths("shop.example"))
        #expect(try fixture.hosts == ["shop.example": "icon"] && fixture.pages == ["shop.example": "icon"])
        #expect(try fixture.store.iconHost(for: "news.shop.example") == "shop.example")
    }

    // MARK: Sign-out

    /// Sign-out removes the icon and what is kept of the page, and the next account's mail asks afresh.
    @Test func signOutRemovesTheIconAndTheAnswer() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try await fixture.open("news.shop.example")
        #expect(await fixture.icons.icon(for: "news.shop.example") != nil)
        fixture.icons.cancelRequests()
        try fixture.store.eraseAll()
        try await fixture.icons.removeAll()
        #expect(try fixture.pages.isEmpty && fixture.hosts.isEmpty && fixture.files.isEmpty)
        #expect(await fixture.icons.icon(for: "news.shop.example") == nil)
        let count = fixture.sites.requests.count
        try await fixture.open("news.shop.example")
        #expect(fixture.sites.requests.count == 2 * count)
    }

    /// The page or its icon comes after sign-out: nothing is kept, and nothing more is asked.
    @Test(arguments: [page, icon])
    func anAnswerAfterSignOutKeepsNothing(at url: String) async throws {
        let (gate, release) = AsyncStream<Void>.makeStream()
        let fixture = try Fixture()
        defer { fixture.remove() }
        let before = try #require(fixture.answers.withLock { $0 }[url])
        let answered = Mutex(false)
        fixture.answer(url) {
            // Ignores its cancellation, as an answer already on its way would.
            await Task { for await _ in gate { break } }.value
            answered.withLock { $0 = true }
            return try await before()
        }
        try fixture.startWalk("news.shop.example")
        try await wait("the held request") { fixture.sites.urls.last == url }
        let asked = fixture.sites.urls
        fixture.icons.cancelRequests()
        try fixture.store.eraseAll()
        try await fixture.icons.removeAll()
        release.finish()
        try await wait("the held answer") { answered.withLock { $0 } }
        try await Task.sleep(for: .milliseconds(200))
        #expect(fixture.sites.urls == asked)
        #expect(try fixture.pages.isEmpty && fixture.hosts.isEmpty && fixture.files.isEmpty)
    }
}
