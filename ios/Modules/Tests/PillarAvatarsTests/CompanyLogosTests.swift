import Foundation
import GRDB
import PillarStore
import PillarSync
import Synchronization
import Testing
@testable import PillarAvatars

/// The fetch of the file a company's logo record names (decision 0135).
@Suite(.timeLimit(.minutes(1)))
struct CompanyLogoFetchTests {
    private static let url = "https://files.example.com/logo.svg"

    private func logo(_ sites: RecordingSites, at url: String = url, trackers: [String] = ["example.net"]) async throws -> Data? {
        try await DomainIconFetcher(transport: sites, trackers: TrackerHosts(trackers))
            .logo(at: #require(URL(string: url)))
    }

    @Test func aLogoIsKeptAsAPNGOfOneSize() async throws {
        let sites = RecordingSites { _ in .image(TestLogo.square) }
        let logo = try #require(await logo(sites))
        #expect(logo.starts(with: [0x89, 0x50, 0x4E, 0x47]) && TestIcon.size(logo) == "120x120")
        #expect(sites.urls == [Self.url])
    }

    /// Any public host may hold a logo, a storage service's among them, whose name is a public suffix.
    @Test(arguments: [
        "https://d1234.cloudfront.net/a/logo.svg?v=2", "https://s3.amazonaws.com/shop/logo.svg", "https://EXAMPLE.com/logo.svg",
        "https://files.example.co.uk/logo.svg", "https://shop.xn--fiqs8s/logo.svg", "https://shop.example.ck/logo.svg",
    ])
    func aPublicHostIsAsked(url: String) async throws {
        let sites = RecordingSites { _ in .image(TestLogo.square) }
        #expect(try await logo(sites, at: url) != nil)
        #expect(sites.urls == [url])
    }

    @Test(arguments: [
        "http://example.com/logo.svg", "ftp://example.com/logo.svg", "file:///logo.svg", "data:image/svg+xml,a", "logo.svg",
        "//example.com/logo.svg", "https:///logo.svg", "https:logo.svg",
        "https://192.0.2.1/logo.svg", "https://[2001:db8::1]/logo.svg", "https://3221225985/logo.svg", "https://0xc0000201/logo.svg",
        "https://127.0x1/logo.svg", "https://example.com:443/logo.svg", "https://example.com:8443/logo.svg",
        "https://user@example.com/logo.svg", "https://user:pass@example.com/logo.svg", "https://:pass@example.com/logo.svg",
        "https://example.net/logo.svg", "https://a.example.net/logo.svg", "https://example.net./logo.svg",
        "https://localhost/logo.svg", "https://printer.local/logo.svg", "https://nas.home.arpa/logo.svg",
        "https://router.lan/logo.svg", "https://a.internal/logo.svg", "https://com/logo.svg", "https://shop..com/logo.svg",
        "https://example.com./logo.svg", "https://ex%61mple.com/logo.svg", "https://shop_a.example.com/logo.svg",
        // Top-level names that no public host has, listed as reserved or made up by a network.
        "https://nas.localdomain/logo.svg", "https://localhost.localdomain/logo.svg", "https://nas.mynet/logo.svg",
        "https://router.domain/logo.svg", "https://wpad.dhcp/logo.svg", "https://kubernetes.default.svc/logo.svg",
        "https://a.test/logo.svg", "https://a.b.invalid/logo.svg", "https://shop.example/logo.svg", "https://a.onion/logo.svg",
    ])
    func anyOtherURLIsNotAsked(url: String) async throws {
        let sites = RecordingSites { _ in .image(TestLogo.square) }
        #expect(try await logo(sites, at: url) == nil)
        #expect(sites.urls.isEmpty)
    }

    @Test func withoutEitherListNothingIsAsked() async throws {
        let sites = RecordingSites { _ in .image(TestLogo.square) }
        let url = try #require(URL(string: Self.url))
        #expect(try await DomainIconFetcher(transport: sites, trackers: nil).logo(at: url) == nil)
        #expect(try await DomainIconFetcher(transport: sites, trackers: TrackerHosts([]), suffixes: { nil }).logo(at: url) == nil)
        #expect(sites.urls.isEmpty)
    }

    @Test func theRequestIsAPlainGetThatNamesNothing() async throws {
        let sites = RecordingSites { url in url.path() == "/logo.svg" ? .redirect("/b.svg") : .image(TestLogo.square) }
        #expect(try await logo(sites) != nil)
        #expect(sites.requests.count == 2)
        for request in sites.requests {
            #expect(request.httpMethod == "GET" && request.httpBody == nil)
            #expect(request.timeoutInterval == 10 && !request.httpShouldHandleCookies)
            #expect(request.allHTTPHeaderFields == [
                "User-Agent": "Mozilla/5.0", "Accept": "image/*", "Accept-Encoding": "identity",
            ])
        }
    }

    // MARK: Limits

    @Test func readingStopsAt128Kibibytes() async throws {
        let chunk = Data(repeating: UInt8(ascii: " "), count: 16_384)
        let endless = RecordingSites { _ in .init(chunks: Array(repeating: chunk, count: 1_000)) }
        #expect(try await logo(endless) == nil)
        #expect(endless.read == 9, "Read \(endless.read) chunks of 16 KiB")
        // Spaces after the root are still part of a sound file.
        let full = TestLogo.square + Data(repeating: UInt8(ascii: " "), count: 128 * 1024 - TestLogo.square.count)
        #expect(try await logo(RecordingSites { _ in .image(full) }) != nil)
        #expect(try await logo(RecordingSites { _ in .image(full + Data(" ".utf8)) }) == nil)
        let declared = RecordingSites { _ in .init(headers: ["Content-Length": "131073"], chunks: [TestLogo.square]) }
        #expect(try await logo(declared) == nil)
        #expect(declared.read == 0)
    }

    @Test func onlyA200Counts() async throws {
        for status in [201, 204, 206, 304, 400, 401, 404, 410] {
            #expect(try await logo(RecordingSites { _ in .init(status: status, chunks: [TestLogo.square]) }) == nil, "\(status)")
        }
        #expect(try await logo(RecordingSites { _ in throw RemoteImageFetcher.Failure.encoded }) == nil, "Compressed")
        #expect(try await logo(RecordingSites { _ in .image(TestIcon.png(120, 120)) }) == nil, "Not an SVG")
    }

    @Test(arguments: [
        ("https://www.example.com/a.svg", true), ("https://example.com/a.svg", true), ("/a.svg", true),
        ("https://a.files.example.com:443/a.svg", true),
        ("http://files.example.com/a.svg", false), ("https://example.org/a.svg", false), ("https://com/a.svg", false),
        ("https://files.example.com.example.org/a.svg", false), ("https://files.example.com:8443/a.svg", false),
        ("https://user@files.example.com/a.svg", false), ("https://click.example.com/a.svg", false),
        ("https://192.0.2.1/a.svg", false),
    ])
    func aRedirectStaysWithinTheFilesMainDomain(location: String, isFollowed: Bool) async throws {
        let sites = RecordingSites { url in
            url.path() == "/logo.svg" ? .redirect(location, status: 302) : .image(TestLogo.square)
        }
        #expect((try await logo(sites, trackers: ["click.example.com"]) != nil) == isFollowed)
        #expect(sites.requests.count == (isFollowed ? 2 : 1))
    }

    /// Neither has a main domain, so one can't stand for the other.
    @Test func aStorageServicesHostMayNotRedirectToAnother() async throws {
        let sites = RecordingSites { url in
            url.path() == "/logo.svg" ? .redirect("https://github.io/a.svg") : .image(TestLogo.square)
        }
        #expect(try await logo(sites, at: "https://s3.amazonaws.com/logo.svg") == nil)
        #expect(sites.requests.count == 1)
    }

    @Test func atMostThreeRedirectsAreFollowed() async throws {
        func sites(redirects: Int) -> RecordingSites {
            RecordingSites { url in
                let step = Int(url.lastPathComponent) ?? 0
                return step < redirects ? .redirect("/\(step + 1)") : .image(TestLogo.square)
            }
        }
        let three = sites(redirects: 3), four = sites(redirects: 4)
        #expect(try await logo(three) != nil)
        #expect(try await logo(four) == nil)
        #expect(three.requests.count == 4 && four.requests.count == 4)
    }

    /// Files that name outside URLs, in every form the reader refuses, and one it takes. Only the file itself is asked for.
    @Test func aFileMakesNoRequest() async throws {
        let outside = "https://example.org/a"
        let shape = "<rect width='100' height='100'/>"
        let bodies = [
            "<script href='\(outside)'/>", "<script>fetch('\(outside)')</script>", "<image href='\(outside)'/>",
            "<image xlink:href='\(outside)'/>", "<use href='\(outside)#a'/>", "<a href='\(outside)'/>",
            "<style>@import '\(outside)';</style>", "<foreignObject><img src='\(outside)'/></foreignObject>",
            "<g fill='url(\(outside)#a)'/>", "<g style='fill:url(\(outside)#a)'/>", "<g filter='url(\(outside)#a)'/>",
            "<g onload=\"fetch('\(outside)')\"/>", "<g xml:base='\(outside)'/>", "<animate href='\(outside)'/>",
            "<x:include xmlns:x='http://www.w3.org/2001/XInclude' href='\(outside)'/>",
        ]
        let prologs = [
            "<!DOCTYPE svg SYSTEM '\(outside)'>", "<!DOCTYPE svg PUBLIC 'a' '\(outside)'>",
            "<!DOCTYPE svg [<!ENTITY a SYSTEM '\(outside)'>]>", "<!DOCTYPE svg [<!ENTITY % a SYSTEM '\(outside)'> %a;]>",
            "<?xml-stylesheet href='\(outside)'?>",
        ]
        let files = bodies.map { (TestLogo.file($0 + shape, root: "xmlns:xlink='http://www.w3.org/1999/xlink'"), false) }
            + prologs.map { (Data($0.utf8) + TestLogo.file("<title>&a;</title>" + shape), false) }
            + [(TestLogo.file("<title>\(outside)</title><desc>\(outside)</desc><!-- \(outside) --><g id='\(outside)'/>" + shape), true)]
        for (file, isTaken) in files {
            let sites = RecordingSites { _ in .image(file) }
            #expect((try await logo(sites) != nil) == isTaken, "\(String(decoding: file, as: UTF8.self))")
            #expect(sites.urls == [Self.url])
        }
    }
}

/// When a company's published logo is looked up, before its website's icon, and what is kept (decision 0135).
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct CompanyLogosTests {
    private nonisolated static let main = "shop.example"
    private nonisolated static let file = "https://files.example.com/logo.svg"
    private nonisolated static let icon = "https://shop.example/apple-touch-icon.png"

    /// Answers from a closure, and records the domains asked for.
    private final class Records: CompanyLogoRecords {
        private let answer: Mutex<@Sendable (String) async throws -> URL?>
        private let recorded = Mutex<[String]>([])
        var asked: [String] { recorded.withLock { $0 } }

        init(_ answer: @escaping @Sendable (String) async throws -> URL?) { self.answer = Mutex(answer) }

        func change(_ answer: @escaping @Sendable (String) async throws -> URL?) { self.answer.withLock { $0 = answer } }

        func logoURL(for mainDomain: String) async throws -> URL? {
            recorded.withLock { $0.append(mainDomain) }
            return try await answer.withLock { $0 }(mainDomain)
        }
    }

    private struct CannotTell: Error {}

    @MainActor
    private final class Fixture {
        let store: MailStore
        let folder = FileManager.default.temporaryDirectory.appending(path: "CompanyLogos-\(UUID().uuidString)")
            .appending(path: "DomainIcons", directoryHint: .isDirectory)
        let clock = Mutex(Date(timeIntervalSince1970: 1_797_000_000))
        let online = Mutex(true)
        /// How often the network's state has been asked for, which each walk does first.
        let onlineChecks = Mutex(0)
        /// What each URL answers; any other is missing.
        let answers: Mutex<[String: @Sendable () async throws -> RecordingSites.Reply]>
        let records: Records
        private(set) var sites: RecordingSites!
        private(set) var icons: DomainIcons!

        /// `shop.example`'s record names `file`, which is a logo, and its site has an icon.
        init(records: Records = Records { _ in URL(string: file) }) throws {
            store = try .inMemory()
            self.records = records
            answers = Mutex([file: { .image(TestLogo.square) }, icon: { .image(TestIcon.png(64, 64)) }])
            sites = RecordingSites { [self] url in
                try await answers.withLock { $0[url.absoluteString] }?() ?? .missing
            }
            icons = make()
        }

        func make(records: Records?) -> DomainIcons {
            DomainIcons(
                store: store, fetcher: DomainIconFetcher(transport: sites, trackers: TrackerHosts([])), logoRecords: records,
                folder: folder, sharedMailboxes: SharedMailboxDomains(text: "relay.shop.example"),
                isOnline: { [self] in
                    onlineChecks.withLock { $0 += 1 }
                    return online.withLock { $0 }
                }, now: { [self] in clock.withLock { $0 } })
        }

        /// As another launch would make them.
        func make() -> DomainIcons { make(records: records) }

        /// Opens verified mail from `domain`, `hours` after the last time, and waits for the walk to end.
        func open(_ domain: String, hoursLater hours: Double = 0, with icons: DomainIcons? = nil) async throws {
            let icons = icons ?? self.icons!
            try start(domain, hoursLater: hours, with: icons)
            let deadline = ContinuousClock.now + .seconds(20)
            while Self.isWalking(icons), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            #expect(!Self.isWalking(icons), "The walk from \(domain) didn't end")
        }

        func start(_ domain: String, hoursLater hours: Double = 0, with icons: DomainIcons? = nil) throws {
            let date = clock.withLock { date in
                date += hours * 3_600
                return date
            }
            try store.apply(SyncBatch(messages: [Message(
                id: domain, threadID: "t", internalDate: date, labelIDs: [Label.inboxID], snippet: "",
                headers: MessageHeaders(subject: "Sale", from: EmailAddress(address: "news@\(domain)")), dmarcVerdict: .pass)]))
            (icons ?? self.icons).opened(try store.recordOpenedDomains(messageIDs: [domain], at: date) { _ in false })
        }

        private static func isWalking(_ icons: DomainIcons) -> Bool {
            (Mirror(reflecting: icons).descendant("walks") as? [String: Task<Void, Never>])?.isEmpty != true
        }

        /// The main domains asked for a logo: `true` with one, `false` with none, nil with no answer yet.
        var kept: [String: Bool?] {
            get throws {
                try store.reader.read { db in
                    Dictionary(uniqueKeysWithValues: try Row.fetchAll(db, sql: "SELECT domain, hasLogo FROM companyLogo")
                        .map { ($0["domain"] as String, $0["hasLogo"] as Bool?) })
                }
            }
        }

        var files: [URL] {
            (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        }

        func remove() { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }
    }

    // MARK: Order

    /// The logo settles the main domain for every sender below it: no site is asked, now, later or by another launch.
    @Test func aLogoSettlesTheMainDomain() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try await fixture.open("news.shop.example")
        #expect(fixture.records.asked == [Self.main])
        #expect(fixture.sites.urls == [Self.file])
        #expect(try fixture.kept == [Self.main: true])
        #expect(fixture.icons.version == 1, "Avatars weren't told")

        try await fixture.open("mail.shop.example")
        try await fixture.open("news.shop.example", hoursLater: 24 * 365)
        let relaunched = fixture.make()
        try await fixture.open("news.shop.example", hoursLater: 24 * 365, with: relaunched)
        #expect(fixture.records.asked == [Self.main] && fixture.sites.urls == [Self.file])

        // Read from disk, for a sender never opened too, and never for a shared mailbox below the company.
        for icons in [fixture.icons!, relaunched] {
            #expect(icons === fixture.icons || icons.logoInMemory(for: "never.shop.example") == nil)
            #expect(await icons.logo(for: "never.shop.example")?.width == 120)
            #expect(icons.logoInMemory(for: "never.shop.example") != nil)
            #expect(await icons.logo(for: "relay.shop.example") == nil && icons.logoInMemory(for: "relay.shop.example") == nil)
            #expect(await icons.logo(for: "a.relay.shop.example") == nil)
            #expect(await icons.logo(for: "other.example") == nil)
        }
    }

    /// No record, a record with no logo, a URL that may not be asked and a file that can't be used are each an answer: the
    /// icon is asked for, and the logo never again.
    @Test(arguments: [
        (nil, nil, []), ("https://192.0.2.1/logo.svg", nil, []), (file, Data("<svg/>".utf8), [file]), (file, nil, [file]),
    ] as [(String?, Data?, [String])])
    func withNoUsableLogoTheIconIsAskedFor(url: String?, body: Data?, asked: [String]) async throws {
        let fixture = try Fixture(records: Records { _ in url.flatMap(URL.init(string:)) })
        defer { fixture.remove() }
        fixture.answers.withLock { $0[Self.file] = { body.map { .image($0) } ?? .missing } }
        try await fixture.open("news.shop.example")
        #expect(fixture.sites.urls == asked + [Self.icon])
        #expect(try fixture.kept == [Self.main: false])
        #expect(await fixture.icons.logo(for: "news.shop.example") == nil)
        #expect(await fixture.icons.icon(for: "news.shop.example") != nil)

        try await fixture.open("mail.shop.example", hoursLater: 24 * 365)
        #expect(fixture.records.asked == [Self.main] && fixture.sites.urls == asked + [Self.icon])
    }

    /// A source that can't tell: the icon is asked for now, and the logo again a day later, which then shows in its place.
    @Test func aRecordThatCannotBeReadDoesNotHoldUpTheIcon() async throws {
        let fixture = try Fixture(records: Records { _ in throw CannotTell() })
        defer { fixture.remove() }
        try await fixture.open(Self.main)
        #expect(fixture.records.asked == [Self.main] && fixture.sites.urls == [Self.icon])
        #expect(try fixture.kept == [Self.main: nil])
        #expect(await fixture.icons.icon(for: Self.main) != nil)

        fixture.records.change { _ in URL(string: Self.file) }
        try await fixture.open(Self.main, hoursLater: 23.9)
        #expect(fixture.records.asked.count == 1, "Asked again within a day")
        try await fixture.open(Self.main, hoursLater: 0.1)
        #expect(fixture.records.asked.count == 2 && fixture.sites.urls == [Self.icon, Self.file])
        #expect(await fixture.icons.logo(for: Self.main) != nil)
    }

    /// "No such record" is kept only once a site answers in the same walk, since a failing DNS server says it too.
    /// `isHeld`: the main domain's icon is on the phone already, so the walk asks no site.
    @Test(arguments: [
        (nil, nil, false, false), (.cannotFindHost, nil, false, false), (.cannotFindHost, .cannotFindHost, false, nil),
        (.timedOut, nil, false, nil), (nil, nil, true, nil),
    ] as [(URLError.Code?, URLError.Code?, Bool, Bool?)])
    func noRecordIsKeptOnlyOnceASiteAnswers(main: URLError.Code?, below: URLError.Code?, isHeld: Bool, kept: Bool?) async throws {
        let fixture = try Fixture(records: Records { _ in throw DomainIconFetcher.NoAnswer.notFound })
        defer { fixture.remove() }
        if isHeld { try await fixture.open("mail.shop.example", with: fixture.make(records: nil)) }
        fixture.answers.withLock { answers in
            if let main { answers[Self.icon] = { throw URLError(main) } }
            if let below { answers["https://news.shop.example/apple-touch-icon.png"] = { throw URLError(below) } }
        }
        try await fixture.open("news.shop.example")
        #expect(try fixture.kept == [Self.main: kept])
        try await fixture.open("news.shop.example", hoursLater: 23.9)
        #expect(fixture.records.asked.count == 1, "Asked again within a day")
        fixture.records.change { _ in URL(string: Self.file) }
        try await fixture.open("news.shop.example", hoursLater: 0.1)
        #expect(try fixture.kept == [Self.main: kept ?? true])
    }

    /// The main domain's icon is held already, so no site is asked. "No such record" is kept once it has been the answer on
    /// three days, across relaunches and days with no answer, which don't count. A logo published before that shows.
    @Test(arguments: [false, true])
    func noRecordOnThreeDaysIsNoLogo(isPublishedLater: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try await fixture.open(Self.main, with: fixture.make(records: nil))
        for (day, isAnswered) in [true, false, true, false].enumerated() {
            fixture.records.change { _ in
                if isAnswered { throw DomainIconFetcher.NoAnswer.notFound }
                throw CannotTell()
            }
            try await fixture.open("news.shop.example", hoursLater: 24, with: fixture.make())
            #expect(try fixture.kept == [Self.main: nil], "Day \(day + 1)")
        }
        fixture.records.change { _ in
            guard isPublishedLater else { throw DomainIconFetcher.NoAnswer.notFound }
            return URL(string: Self.file)
        }
        for _ in 0..<3 {
            try await fixture.open("news.shop.example", hoursLater: 24, with: fixture.make())
            #expect(try fixture.kept == [Self.main: isPublishedLater])
        }
        #expect(fixture.records.asked == Array(repeating: Self.main, count: 5))
        #expect(fixture.sites.urls == [Self.icon] + (isPublishedLater ? [Self.file] : []))
    }

    // MARK: Once

    /// An icon the app found before it looked for logos.
    @Test func aMainDomainWithAnIconIsAskedForItsLogoOnce() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try await fixture.open("news.shop.example", with: fixture.make(records: nil))
        #expect(fixture.sites.urls == [Self.icon] && fixture.records.asked.isEmpty)
        #expect(await fixture.icons.icon(for: "news.shop.example") != nil)

        for _ in 0..<2 { try await fixture.open("news.shop.example", hoursLater: 1, with: fixture.make()) }
        #expect(fixture.records.asked == [Self.main] && fixture.sites.urls == [Self.icon, Self.file])
        #expect(await fixture.icons.logo(for: "news.shop.example") != nil)
    }

    /// The host of the file fails, which may be the network: nothing is kept, and it is tried again a day later.
    @Test(arguments: [URLError.timedOut, .cannotFindHost, .secureConnectionFailed, .serverCertificateUntrusted, nil])
    func aFailedFetchIsTriedAgainAtMostOnceADay(code: URLError.Code?) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        fixture.answers.withLock { answers in
            answers[Self.file] = {
                if let code { throw URLError(code) }
                return .init(status: 503)
            }
        }
        try await fixture.open(Self.main)
        #expect(try fixture.kept == [Self.main: nil])
        #expect(fixture.sites.urls == [Self.file, Self.icon])
        fixture.answers.withLock { $0[Self.file] = { .image(TestLogo.square) } }
        try await fixture.open(Self.main, hoursLater: 23.9, with: fixture.make())
        #expect(fixture.sites.urls == [Self.file, Self.icon], "Asked again within a day")
        try await fixture.open(Self.main, hoursLater: 0.1)
        #expect(fixture.sites.urls == [Self.file, Self.icon, Self.file])
        #expect(try fixture.kept == [Self.main: true])
    }

    @Test func offlineNothingIsAskedOrNoted() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        fixture.online.withLock { $0 = false }
        try await fixture.open(Self.main)
        #expect(fixture.records.asked.isEmpty && fixture.sites.urls.isEmpty)
        #expect(try fixture.kept.isEmpty)
        fixture.online.withLock { $0 = true }
        try await fixture.open(Self.main)
        #expect(fixture.sites.urls == [Self.file])
    }

    /// The connection goes while the file is fetched: the icon isn't asked for either.
    @Test func losingTheConnectionEndsTheWalk() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        fixture.answers.withLock { $0[Self.file] = { throw URLError(.notConnectedToInternet) } }
        try await fixture.open(Self.main)
        #expect(fixture.sites.urls == [Self.file])
        #expect(try fixture.kept == [Self.main: nil])
    }

    /// Two senders below one company, opened at once.
    @Test func twoWalksAtOnceLookUpTheLogoOnce() async throws {
        let (gate, release) = AsyncStream<Void>.makeStream()
        let fixture = try Fixture(records: Records { _ in
            for await _ in gate { break }
            return URL(string: Self.file)
        })
        defer { fixture.remove() }
        try fixture.start("news.shop.example")
        try fixture.start("mail.shop.example")
        try await wait("both walks to start") {
            fixture.onlineChecks.withLock { $0 } == 2 && !fixture.records.asked.isEmpty
        }
        // Then long enough for the second to ask too, which it shouldn't.
        try await Task.sleep(for: .milliseconds(200))
        release.finish()
        try await fixture.open("a.shop.example")
        #expect(fixture.records.asked == [Self.main] && fixture.sites.urls == [Self.file])
    }

    // MARK: What is kept

    /// One PNG of the drawing, protected and out of backups as an icon is, and nothing of the file it came from.
    @Test func onlyTheDrawingIsKept() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let logo = TestLogo.file("<title>Shop of Wonders</title><rect width='100' height='100' fill='#00cc33'/>")
        fixture.answers.withLock { $0[Self.file] = { .image(logo) } }
        try await fixture.open(Self.main)
        let file = try #require(fixture.files.first)
        #expect(fixture.files.count == 1)
        let bytes = try Data(contentsOf: file)
        #expect(bytes.range(of: Data([0x89, 0x50, 0x4E, 0x47])) != nil)
        for text in ["svg", "rect", "Wonders", Self.main] { #expect(bytes.range(of: Data(text.utf8)) == nil, "\(text)") }
        #expect(try fixture.folder.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
    }

    /// Sign-out while the record or the file is on its way: what comes later is kept nowhere, and nothing more is asked.
    @Test(arguments: [true, false])
    func anAnswerAfterSignOutKeepsNothing(atTheRecord: Bool) async throws {
        let (gate, release) = AsyncStream<Void>.makeStream()
        // Ignores its cancellation, as an answer already on its way would.
        let hold: @Sendable () async -> Void = { await Task { for await _ in gate { break } }.value }
        let fixture = try Fixture(records: Records { _ in
            if atTheRecord { await hold() }
            return URL(string: Self.file)
        })
        defer { fixture.remove() }
        fixture.answers.withLock { $0[Self.file] = {
            await hold()
            return .image(TestLogo.square)
        } }
        try fixture.start(Self.main)
        let deadline = ContinuousClock.now + .seconds(20)
        while (atTheRecord ? fixture.records.asked : fixture.sites.urls).isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let asked = atTheRecord ? [] : [Self.file]
        #expect(fixture.sites.urls == asked && fixture.records.asked.count == 1)
        let walks = try fixture.icons.lookupsUnderWay()
        try fixture.store.eraseAll()
        try await fixture.icons.removeAll()
        release.finish()
        try await waitForEnd(of: walks)
        try await Task.sleep(for: .milliseconds(300))
        #expect(fixture.sites.urls == asked)
        #expect(try fixture.kept.isEmpty && fixture.files.isEmpty)
    }
}
