import Foundation
import GRDB
import PillarStore
import PillarSync
import Synchronization
import Testing
import UIKit
@testable import Pillar

/// The walk up from a sender's subdomain to the company's main domain until a host has an icon (decision 0109), on
/// made-up sites.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct DomainIconWalkTests {
    /// What a made-up host does when asked for either path.
    enum Site: Sendable {
        case icon, noIcon, fails(URLError.Code), breaks(Int), asksForAProxyLogin
    }

    /// Opens of verified mail from any domain, on one store and folder, a clock and sites a test can change.
    @MainActor
    private final class Fixture {
        let store: MailStore
        let folder = FileManager.default.temporaryDirectory
            .appending(path: "DomainIconWalkTests-\(UUID().uuidString)")
            .appending(path: "DomainIcons", directoryHint: .isDirectory)
        /// A host that isn't named has no DNS entry.
        let hosts: Mutex<[String: Site]>
        let clock = Mutex(Date(timeIntervalSince1970: 1_797_000_000))
        /// While true, every request waits.
        let held = Mutex(false)
        /// Requests to these hosts wait too.
        let heldHosts = Mutex<Set<String>>([])
        private(set) var sites: RecordingSites!
        private(set) var icons: DomainIcons!

        init(_ hosts: [String: Site],
             suffixes: @escaping @Sendable () -> PublicSuffixList? = { .bundled }) throws {
            store = try .inMemory()
            self.hosts = Mutex(hosts)
            sites = RecordingSites { [self] url in
                while held.withLock({ $0 }) || heldHosts.withLock({ $0.contains(url.host() ?? "") }) {
                    try? await Task.sleep(for: .milliseconds(5))
                }
                switch self.hosts.withLock({ $0[url.host() ?? ""] }) {
                case .icon: return .image(TestIcon.png(64, 64))
                case .noIcon: return .missing
                case .fails(let code): throw URLError(code)
                case .breaks(let status): return .init(status: status)
                case .asksForAProxyLogin: throw RemoteImageFetcher.Failure.proxyAuthentication
                case nil: throw URLError(.cannotFindHost)
                }
            }
            icons = make(suffixes: suffixes)
            Self.current = self
        }

        /// The running test's, for `wait` and `settle`.
        static var current: Fixture?
        /// The domains whose walk hasn't ended. An open of one asks nothing.
        var walking: [String]? {
            (Mirror(reflecting: icons!).descendant("walks") as? [String: Task<Void, Never>])?.keys.sorted()
        }

        /// The icons as another launch would make them, on the same store, folder and sites.
        func make(suffixes: @escaping @Sendable () -> PublicSuffixList? = { .bundled }) -> DomainIcons {
            DomainIcons(
                store: store,
                fetcher: DomainIconFetcher(transport: sites, trackers: TrackerHosts([]), suffixes: suffixes),
                folder: folder, isOnline: { true }, now: { [self] in clock.withLock { $0 } })
        }

        /// Opens verified mail from each of `domains`, in one thread, `hours` after the last time.
        func open(_ domains: String..., hoursLater hours: Double = 0) throws {
            let date = clock.withLock { date in
                date += hours * 3_600
                return date
            }
            try store.apply(SyncBatch(messages: domains.map { domain in
                Message(id: domain, threadID: "t", internalDate: date, labelIDs: [Label.inboxID], snippet: "",
                        headers: MessageHeaders(subject: "Sale", from: EmailAddress(address: "news@\(domain)")),
                        dmarcVerdict: .pass)
            }))
            icons.opened(try store.recordOpenedDomains(messageIDs: domains, at: date) { _ in false })
        }

        /// The hosts asked, in order, each once however many of its paths were.
        var asked: [String] {
            sites.requests.compactMap { $0.url?.host() }.reduce(into: []) { if $0.last != $1 { $0.append($1) } }
        }

        /// What the walk from `domain` found: `icon` with its host, `noIcon`, or nil while it isn't settled.
        func found(_ domain: String) throws -> String? {
            try store.reader.read { db in
                try String.fetchOne(
                    db, sql: "SELECT iconResult || coalesce(' ' || iconHost, '') FROM openedDomain WHERE domain = ?",
                    arguments: [domain])
            }
        }

        /// Each host's result, or `-` for one that gave no answer.
        var results: [String: String] {
            get throws {
                try store.reader.read { db in
                    Dictionary(uniqueKeysWithValues: try Row.fetchAll(db, sql: "SELECT host, result FROM iconHost")
                        .map { ($0["host"] as String, $0["result"] as String? ?? "-") })
                }
            }
        }

        func remove() { Self.current = nil; try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }
    }

    /// Up to 20 seconds, within the suite's minute: only a failure takes that long. It says what happened in an issue of
    /// its own, whose text CI's log prints with the test's name, as an attachment (`scripts/test-ios`).
    private func wait(_ what: @autoclosure () -> String, until condition: () throws -> Bool) async throws {
        for _ in 0..<2_000 where try !condition() { try await Task.sleep(for: .milliseconds(10)) }
        if try condition() { return }
        let state = try Fixture.current.map {
            "hosts \($0.hosts.withLock { $0 }), asked \($0.sites.urls), results \(try $0.results), walking \($0.walking ?? [])"
        }
        Issue.record("\(what()): \(state ?? "")")
    }

    /// Until every walk has ended, then long enough for a request that shouldn't happen to have happened.
    private func settle() async throws {
        if let fixture = Fixture.current { try await wait("A walk didn't end") { fixture.walking == [] } }
        try await Task.sleep(for: .milliseconds(300))
    }

    private static func hosts(for domain: String, trackers: [String] = []) -> [String] {
        DomainIconFetcher(transport: RecordingSites { _ in .missing }, trackers: TrackerHosts(trackers)).hosts(for: domain)
    }

    // MARK: Which hosts

    @Test func theHostsGoUpToTheMainDomainAndNoFurther() {
        #expect(Self.hosts(for: "k7f3.mail.shop.example") == ["k7f3.mail.shop.example", "mail.shop.example", "shop.example"])
        #expect(Self.hosts(for: "shop.example") == ["shop.example"])
        #expect(Self.hosts(for: "news.shop.example.co.uk") == ["news.shop.example.co.uk", "shop.example.co.uk", "example.co.uk"])
        #expect(Self.hosts(for: "mail.someone.github.io") == ["mail.someone.github.io", "someone.github.io"])
        for suffix in ["github.io", "co.uk", "c.kobe.jp", "com", "example"] {
            #expect(Self.hosts(for: suffix).isEmpty, "\(suffix)")
        }
    }

    @Test func aDeepDomainStartsAtTheFifthLevel() {
        let five = ["d.c.b.a.example.co.uk", "c.b.a.example.co.uk", "b.a.example.co.uk", "a.example.co.uk", "example.co.uk"]
        #expect(Self.hosts(for: "d.c.b.a.example.co.uk") == five)
        #expect(Self.hosts(for: "e.d.c.b.a.example.co.uk") == five)
        #expect(Self.hosts(for: "x.y.z.e.d.c.b.a.example.co.uk") == five)
    }

    /// A domain that isn't a public host name isn't walked up from either, though its parents may look like hosts.
    @Test func nothingIsAskedForAnythingButAHostName() {
        for domain in ["192.0.2.1", "127.0.0.0x1", "localhost", "user@shop.example", "shop.example:8443", "shop.example/x",
                       "sh\u{F6}p.example.com", "News.Shop.Example", "a..shop.example", "news.shop.example.", ""] {
            #expect(Self.hosts(for: domain).isEmpty, "\(domain)")
        }
    }

    @Test func aTrackersHostIsLeftOutAtEveryLevel() {
        let domain = "a.click.shop.example"
        #expect(Self.hosts(for: domain, trackers: ["click.shop.example"]) == ["shop.example"])
        #expect(Self.hosts(for: domain, trackers: ["a.click.shop.example"]) == ["click.shop.example", "shop.example"])
        #expect(Self.hosts(for: domain, trackers: ["shop.example"]).isEmpty)
    }

    @Test func withNoSuffixListNothingIsAsked() async throws {
        let fixture = try Fixture(["news.shop.example": .icon, "shop.example": .icon], suffixes: { nil })
        defer { fixture.remove() }
        try fixture.open("news.shop.example", "shop.example")
        try await settle()
        #expect(fixture.sites.requests.isEmpty)
    }

    /// The list takes a moment to read, so it is read by the first walk, and off the main thread.
    @Test func theSuffixListIsReadByAWalkOffTheMainThread() async throws {
        let reads = Mutex<[Bool]>([])
        let fixture = try Fixture(["shop.example": .icon], suffixes: {
            reads.withLock { $0.append(Thread.isMainThread) }
            return .bundled
        })
        defer { fixture.remove() }
        #expect(await fixture.icons.icon(for: "shop.example") == nil)
        #expect(reads.withLock { $0 }.isEmpty)
        try fixture.open("shop.example")
        try await wait("No icon") { try fixture.found("shop.example") != nil }
        #expect(!reads.withLock { $0 }.isEmpty && !reads.withLock { $0 }.contains(true))
    }

    // MARK: The walk

    @Test func theWalkStopsAtTheFirstIcon() async throws {
        let fixture = try Fixture(["a.b.shop.example": .noIcon, "b.shop.example": .icon, "shop.example": .icon])
        defer { fixture.remove() }
        try fixture.open("a.b.shop.example")
        try await wait("No icon") { try fixture.found("a.b.shop.example") == "icon b.shop.example" }
        #expect(fixture.sites.urls == [
            "https://a.b.shop.example/apple-touch-icon.png", "https://a.b.shop.example/favicon.ico",
            "https://b.shop.example/apple-touch-icon.png",
        ])
        try await wait("Avatars weren't told") { fixture.icons.version == 1 }
        #expect(await fixture.icons.icon(for: "a.b.shop.example") != nil)
        #expect(fixture.icons.iconInMemory(for: "a.b.shop.example") != nil)
        // Neither the host's own mail nor its parent's was opened.
        #expect(await fixture.icons.icon(for: "b.shop.example") == nil)
        #expect(await fixture.icons.icon(for: "shop.example") == nil)
    }

    @Test func theWalkStopsAtTheMainDomain() async throws {
        let fixture = try Fixture(["news.shop.example.co.uk": .noIcon, "shop.example.co.uk": .noIcon, "example.co.uk": .noIcon,
                                   "co.uk": .icon, "uk": .icon])
        defer { fixture.remove() }
        try fixture.open("news.shop.example.co.uk")
        try await wait("Not settled") { try fixture.found("news.shop.example.co.uk") == "noIcon" }
        #expect(fixture.asked == ["news.shop.example.co.uk", "shop.example.co.uk", "example.co.uk"])
        #expect(fixture.sites.requests.count == 6)
        try fixture.open("news.shop.example.co.uk", hoursLater: 24 * 365)
        try await settle()
        #expect(fixture.sites.requests.count == 6, "Asked again once settled")
    }

    /// The most one walk can ask: five hosts, two paths each, and three redirects for each path.
    @Test func aWalkMakesAtMostFortyRequests() async throws {
        let sites = RecordingSites { .redirect($0.path() + "x") }
        let store = try MailStore.inMemory()
        let folder = FileManager.default.temporaryDirectory.appending(path: "DomainIconWalkTests-\(UUID().uuidString)")
        let icons = DomainIcons(store: store, fetcher: DomainIconFetcher(transport: sites, trackers: TrackerHosts([])),
                                folder: folder, isOnline: { true })
        try store.apply(SyncBatch(messages: [Message(
            id: "m", threadID: "t", internalDate: .now, labelIDs: [Label.inboxID], snippet: "",
            headers: MessageHeaders(subject: "Sale", from: EmailAddress(address: "news@f.e.d.c.b.a.shop.example")),
            dmarcVerdict: .pass)]))
        icons.opened(try store.recordOpenedDomains(messageIDs: ["m"], at: .now) { _ in false })
        try await wait("The walk didn't end") { sites.requests.count >= 40 }
        try await settle()
        #expect(sites.requests.count == 40)
    }

    // MARK: A level that fails

    /// A subdomain with no DNS entry: the host above answers, so the network works and the subdomain has no icon.
    @Test func aSubdomainThatDoesNotExistIsPassed() async throws {
        let fixture = try Fixture(["shop.example": .icon])
        defer { fixture.remove() }
        try fixture.open("k7f3.mail.shop.example")
        try await wait("No icon") { try fixture.found("k7f3.mail.shop.example") == "icon shop.example" }
        #expect(fixture.sites.urls == [
            "https://k7f3.mail.shop.example/apple-touch-icon.png", "https://mail.shop.example/apple-touch-icon.png",
            "https://shop.example/apple-touch-icon.png",
        ])
        #expect(try fixture.results == [
            "k7f3.mail.shop.example": "noIcon", "mail.shop.example": "noIcon", "shop.example": "icon",
        ])

        // The next recipient's subdomain asks only itself.
        try fixture.open("m2x9.mail.shop.example")
        try await wait("No icon") { try fixture.found("m2x9.mail.shop.example") == "icon shop.example" }
        #expect(fixture.asked.suffix(1) == ["m2x9.mail.shop.example"] && fixture.sites.requests.count == 4)
    }

    /// The same with no icon above: settled, so the missing subdomain isn't looked up every day.
    @Test func aMissingSubdomainOfACompanyWithNoIconIsSettled() async throws {
        let fixture = try Fixture(["shop.example": .noIcon])
        defer { fixture.remove() }
        try fixture.open("mail.shop.example")
        try await wait("Not settled") { try fixture.found("mail.shop.example") == "noIcon" }
        #expect(fixture.sites.requests.count == 3)
    }

    /// A level that fails doesn't end the walk, and once a level above gives an icon it isn't asked again.
    @Test(arguments: [Site.fails(.timedOut), .fails(.secureConnectionFailed), .fails(.cannotConnectToHost), .breaks(503),
                      .asksForAProxyLogin])
    func anIconAboveALevelThatFailsSettlesTheWalk(failure: Site) async throws {
        let fixture = try Fixture(["a.b.shop.example": .noIcon, "b.shop.example": failure, "shop.example": .icon])
        defer { fixture.remove() }
        try fixture.open("a.b.shop.example")
        try await wait("No icon") { try fixture.found("a.b.shop.example") == "icon shop.example" }
        #expect(fixture.asked == ["a.b.shop.example", "b.shop.example", "shop.example"])
        #expect(try fixture.results["b.shop.example"] == "-", "A failure was kept as an answer")
        let count = fixture.sites.requests.count
        try fixture.open("a.b.shop.example", hoursLater: 48)
        try await settle()
        #expect(fixture.sites.requests.count == count)
    }

    /// With no icon above, a level that failed may still have one: only it is asked again, once a day. A hotel's
    /// sign-in page or a proxy's login part way up is no different.
    @Test(arguments: [Site.fails(.timedOut), .fails(.serverCertificateUntrusted), .breaks(503), .asksForAProxyLogin])
    func aLevelThatFailsIsNotSettledAsNoIcon(failure: Site) async throws {
        let fixture = try Fixture(["a.b.shop.example": .noIcon, "b.shop.example": failure, "shop.example": .noIcon])
        defer { fixture.remove() }
        try fixture.open("a.b.shop.example")
        try await wait("The walk didn't go on") { try fixture.results["shop.example"] == "noIcon" }
        try await settle()
        #expect(try fixture.found("a.b.shop.example") == nil)
        #expect(fixture.sites.requests.count == 5)

        try fixture.open("a.b.shop.example", hoursLater: 23.9)
        try await settle()
        #expect(fixture.sites.requests.count == 5, "Asked again within a day")
        try fixture.open("a.b.shop.example", hoursLater: 0.1)
        try await wait("Not asked again after a day") { fixture.sites.requests.count >= 6 }
        try await settle()
        #expect(fixture.sites.requests.count == 6 && fixture.asked.last == "b.shop.example")

        fixture.hosts.withLock { $0["b.shop.example"] = .icon }
        try fixture.open("a.b.shop.example", hoursLater: 24)
        try await wait("No icon") { try fixture.found("a.b.shop.example") == "icon b.shop.example" }
        #expect(fixture.sites.requests.count == 7)
    }

    /// No level answers: a network whose DNS doesn't work, or a sign-in page in front of every site.
    @Test(arguments: [URLError.cannotFindHost, .secureConnectionFailed, .timedOut])
    func whenNoLevelAnswersNothingIsKept(code: URLError.Code) async throws {
        let fixture = try Fixture(["mail.shop.example": .fails(code), "shop.example": .fails(code)])
        defer { fixture.remove() }
        try fixture.open("mail.shop.example")
        try await wait("The walk didn't go on") { fixture.sites.requests.count == 2 }
        try await settle()
        #expect(try fixture.found("mail.shop.example") == nil)
        #expect(try fixture.results == ["mail.shop.example": "-", "shop.example": "-"])
        try fixture.open("mail.shop.example", hoursLater: 23.9)
        try await settle()
        #expect(fixture.sites.requests.count == 2)

        fixture.hosts.withLock { $0 = ["mail.shop.example": .icon, "shop.example": .icon] }
        try fixture.open("mail.shop.example", hoursLater: 0.1)
        try await wait("No icon") { try fixture.found("mail.shop.example") == "icon mail.shop.example" }
    }

    /// The connection goes part way up. Nothing more is asked, and what stands above isn't taken for the answer.
    @Test func losingTheConnectionEndsTheWalk() async throws {
        let fixture = try Fixture(["shop.example": .icon])
        defer { fixture.remove() }
        try fixture.open("shop.example")
        try await wait("No icon") { try fixture.found("shop.example") != nil }

        fixture.hosts.withLock { $0["a.b.shop.example"] = .noIcon; $0["b.shop.example"] = .fails(.notConnectedToInternet) }
        try fixture.open("a.b.shop.example")
        try await wait("Not asked") { fixture.asked.last == "b.shop.example" }
        try await settle()
        #expect(try fixture.found("a.b.shop.example") == nil)

        fixture.hosts.withLock { $0["b.shop.example"] = .icon }
        try fixture.open("a.b.shop.example", hoursLater: 24)
        try await wait("No icon") { try fixture.found("a.b.shop.example") == "icon b.shop.example" }
    }

    /// Only a level above shows that a host doesn't exist. An answer kept from before says nothing of the network now.
    @Test func aKeptAnswerDoesNotShowThatAHostIsMissing() async throws {
        let fixture = try Fixture(["shop.example": .noIcon])
        defer { fixture.remove() }
        try fixture.open("shop.example")
        try await wait("Not settled") { try fixture.found("shop.example") == "noIcon" }
        try fixture.open("mail.shop.example")
        try await wait("Not asked") { fixture.asked.last == "mail.shop.example" }
        try await settle()
        #expect(try fixture.found("mail.shop.example") == nil)
        #expect(try fixture.results["mail.shop.example"] == "-")
    }

    /// The first path answers and DNS then fails for the second, so the host exists.
    @Test func aHostThatAnsweredOnceIsNotMissing() async throws {
        let sites = RecordingSites { url in
            if url.path() == "/favicon.ico" { throw URLError(.cannotFindHost) }
            return .missing
        }
        let fetcher = DomainIconFetcher(transport: sites, trackers: TrackerHosts([]))
        await #expect(throws: DomainIconFetcher.NoAnswer.failed) { try await fetcher.icon(for: "shop.example") }
    }

    /// The first path leads to another host of the company that DNS doesn't find. The host asked has just answered, so
    /// only that path has no image: the second is tried, and the host is settled.
    @Test(arguments: [Site.icon, .noIcon])
    func aRedirectToAMissingHostIsNoImageAtThatPath(favicon: Site) async throws {
        let store = try MailStore.inMemory()
        let folder = FileManager.default.temporaryDirectory.appending(path: "DomainIconWalkTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let sites = RecordingSites { url in
            switch (url.host(), url.path()) {
            case ("shop.example", "/apple-touch-icon.png"): return .redirect("https://assets.shop.example/a.png")
            case ("shop.example", _): if case .icon = favicon { return .image(TestIcon.png(64, 64)) } else { return .missing }
            default: throw URLError(.cannotFindHost)
            }
        }
        let icons = DomainIcons(store: store, fetcher: DomainIconFetcher(transport: sites, trackers: TrackerHosts([])),
                                folder: folder, isOnline: { true })
        try store.apply(SyncBatch(messages: [Message(
            id: "m", threadID: "t", internalDate: .now, labelIDs: [Label.inboxID], snippet: "",
            headers: MessageHeaders(subject: "Sale", from: EmailAddress(address: "news@shop.example")), dmarcVerdict: .pass)]))
        icons.opened(try store.recordOpenedDomains(messageIDs: ["m"], at: .now) { _ in false })
        let expected = if case .icon = favicon { "icon" } else { "noIcon" }
        try await wait("Not settled, favicon \(favicon), asked \(sites.urls)") {
            try store.reader.read { try String.fetchOne($0, sql: "SELECT iconResult FROM openedDomain") } == expected
        }
        #expect(sites.urls == [
            "https://shop.example/apple-touch-icon.png", "https://assets.shop.example/a.png",
            "https://shop.example/favicon.ico",
        ])
    }

    /// DNS fails for a host that has already answered, before or after a redirect, so the network failed.
    @Test(arguments: ["https://shop.example/a.png", "https://assets.shop.example/a.png"])
    func aRedirectBackToAHostThatAnsweredIsNotMissing(location: String) async throws {
        let sites = RecordingSites { url in
            switch url.path() {
            case "/apple-touch-icon.png": return .redirect(location)
            case "/a.png" where url.host() == "assets.shop.example": return .redirect("https://assets.shop.example/b.png")
            default: throw URLError(.cannotFindHost)
            }
        }
        let fetcher = DomainIconFetcher(transport: sites, trackers: TrackerHosts([]))
        await #expect(throws: DomainIconFetcher.NoAnswer.failed) { try await fetcher.icon(for: "shop.example") }
        #expect(!sites.urls.contains("https://shop.example/favicon.ico"))
    }

    // MARK: Shared results

    @Test func aSecondSubdomainAsksOnlyTheHostsNotAskedBefore() async throws {
        let fixture = try Fixture(["news.shop.example": .noIcon, "mail.shop.example": .noIcon, "shop.example": .icon])
        defer { fixture.remove() }
        try fixture.open("news.shop.example")
        try await wait("No icon") { try fixture.found("news.shop.example") == "icon shop.example" }
        try fixture.open("mail.shop.example")
        try await wait("No icon") { try fixture.found("mail.shop.example") == "icon shop.example" }
        try fixture.open("shop.example")
        try await wait("No icon") { try fixture.found("shop.example") == "icon shop.example" }
        #expect(fixture.asked == ["news.shop.example", "shop.example", "mail.shop.example"])
        for domain in ["news.shop.example", "mail.shop.example", "shop.example"] {
            #expect(await fixture.icons.icon(for: domain) != nil, "\(domain)")
        }
        let files = try FileManager.default.contentsOfDirectory(atPath: fixture.folder.path(percentEncoded: false))
        #expect(files.count == 1)
    }

    /// Both walks are at the parent while it is being asked.
    @Test(arguments: [Site.icon, .noIcon])
    func twoWalksAtOnceAskTheirParentOnce(parent: Site) async throws {
        let fixture = try Fixture(["shop.example": parent])
        defer { fixture.remove() }
        fixture.held.withLock { $0 = true }
        try fixture.open("news.shop.example", "mail.shop.example")
        try await wait("Not both asked") { fixture.sites.requests.count == 2 }
        fixture.held.withLock { $0 = false }
        try await wait("Not settled") {
            try fixture.found("news.shop.example") != nil && fixture.found("mail.shop.example") != nil
        }
        try await settle()
        #expect(try fixture.found("news.shop.example") == fixture.found("mail.shop.example"))
        #expect(fixture.sites.urls.filter { $0 == "https://shop.example/apple-touch-icon.png" }.count == 1)
    }

    /// Many new subdomains of a company whose main domain never answers: it is asked once a day in all.
    @Test func aParentThatNeverAnswersIsAskedOnceADayInAll() async throws {
        let fixture = try Fixture(["shop.example": .fails(.timedOut)])
        defer { fixture.remove() }
        for number in 0..<5 {
            try fixture.open("s\(number).shop.example", hoursLater: 1)
            try await wait("Not asked") { fixture.sites.urls.contains { $0.contains("s\(number).") } }
            try await settle()
        }
        #expect(fixture.sites.urls.filter { $0.hasPrefix("https://shop.example/") }.count == 1)
        #expect(fixture.sites.requests.count == 6)
    }

    // MARK: Shared mailboxes

    /// The list of shared mailboxes grew after mail from two domains was opened (decision 0124): one whose company's icon
    /// is on the phone, and one that hadn't answered.
    @Test func aDomainListedAfterItWasRecordedShowsNoIconAndAsksNothing() async throws {
        let fixture = try Fixture(["shop.example": .icon, "late.example": .fails(.timedOut)])
        defer { fixture.remove() }
        try fixture.open("mail.shop.example", "late.example")
        try await wait("Not both asked") {
            try fixture.found("mail.shop.example") == "icon shop.example" && fixture.results["late.example"] == "-"
        }
        try await settle()
        let count = fixture.sites.requests.count
        fixture.hosts.withLock { $0["late.example"] = .icon }
        fixture.clock.withLock { $0 += 48 * 3_600 }

        // The app's next launch, with `list`.
        func launch(_ list: SharedMailboxDomains) -> (MailModel, DomainIcons) {
            let icons = fixture.make()
            return (MailModel(
                store: fixture.store, syncer: ScriptedSyncer(), attachments: FakeAttachmentCache(), sender: FakeMailSender(),
                drafts: .temporary(), domainIcons: icons, sharedMailboxes: list), icons)
        }
        func open(_ list: SharedMailboxDomains, _ icons: DomainIcons) async {
            let thread = ThreadModel(threadID: "t", store: fixture.store, attachments: FakeAttachmentCache(),
                                     sharedMailboxes: list, domainIcons: icons)
            #expect(thread.verifiedMessageIDs.count == 2)
            await thread.recordOpenedDomains(of: thread.verifiedMessageIDs)
        }
        let others = SharedMailboxDomains(text: "mailbox.example")
        let (_, kept) = launch(others)
        #expect(await kept.icon(for: "mail.shop.example") != nil, "Forgotten though it isn't listed")

        let listed = SharedMailboxDomains(text: "shop.example\nlate.example")
        let (_, icons) = launch(listed)
        #expect(await icons.icon(for: "mail.shop.example") == nil)
        #expect(icons.iconInMemory(for: "mail.shop.example") == nil)
        await open(listed, icons)
        try await settle()
        #expect(fixture.sites.requests.count == count)
        #expect(await icons.icon(for: "mail.shop.example") == nil)

        // Off the list, the same open asks, so it was the list that held it back.
        await open(others, icons)
        try await wait("Not asked") { fixture.sites.requests.count == count + 1 }
    }

    // MARK: Sign-out

    @Test func signOutClearsEveryLevel() async throws {
        let fixture = try Fixture(["news.shop.example": .noIcon, "shop.example": .icon])
        defer { fixture.remove() }
        try fixture.open("news.shop.example")
        try await wait("No icon") { try fixture.found("news.shop.example") != nil }
        #expect(await fixture.icons.icon(for: "news.shop.example") != nil)
        try fixture.store.eraseAll()
        try await fixture.icons.removeAll()
        #expect(try fixture.results.isEmpty)
        #expect(await fixture.icons.icon(for: "news.shop.example") == nil)
        #expect(!FileManager.default.fileExists(atPath: fixture.folder.path(percentEncoded: false)))

        try fixture.open("news.shop.example")
        try await wait("The next account's open didn't ask") { try fixture.found("news.shop.example") != nil }
        #expect(fixture.asked == ["news.shop.example", "shop.example", "news.shop.example", "shop.example"])
    }

    /// Sign-out while two walks wait on one parent: the answer that comes later goes nowhere, and no walk goes on.
    @Test func signOutPartWayUpKeepsNothing() async throws {
        let fixture = try Fixture(["a.shop.example": .noIcon, "b.shop.example": .noIcon, "shop.example": .icon])
        defer { fixture.remove() }
        fixture.heldHosts.withLock { $0 = ["shop.example"] }
        try fixture.open("a.shop.example", "b.shop.example")
        try await wait("Not both at the parent") {
            try fixture.sites.requests.count == 5
                && fixture.results == ["a.shop.example": "noIcon", "b.shop.example": "noIcon", "shop.example": "-"]
        }
        try await Task.sleep(for: .milliseconds(300))
        let asked = [
            "https://a.shop.example/apple-touch-icon.png", "https://a.shop.example/favicon.ico",
            "https://b.shop.example/apple-touch-icon.png", "https://b.shop.example/favicon.ico",
            "https://shop.example/apple-touch-icon.png",
        ]
        #expect(fixture.sites.urls.sorted() == asked)
        #expect(try fixture.found("a.shop.example") == nil && fixture.found("b.shop.example") == nil)
        try fixture.store.eraseAll()
        try await fixture.icons.removeAll()
        fixture.heldHosts.withLock { $0 = [] }
        try await settle()
        #expect(fixture.sites.urls.sorted() == asked)
        #expect(try fixture.results.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: fixture.folder.path(percentEncoded: false)))
    }
}
