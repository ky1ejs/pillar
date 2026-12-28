import Foundation
import GRDB
@testable import PillarStore
import PillarSync
import Synchronization
import Testing
import UIKit
@testable import Pillar

/// Which hosts are asked for the icon of a sender's domain: the company's main domain, and only if that has none, the
/// hosts from the sender's domain upward until one has (decisions 0109 and 0131). The sites are made up.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct DomainIconWalkTests {
    /// What a made-up host does when asked for either path.
    enum Site: Sendable {
        case icon, noIcon, redirects(String), fails(URLError.Code), breaks(Int), asksForAProxyLogin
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
        let online = Mutex(true)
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
                    await RecordingSites.hold(for: .milliseconds(5))
                }
                switch self.hosts.withLock({ $0[url.host() ?? ""] }) {
                case .icon: return .image(TestIcon.png(64, 64))
                case .noIcon: return .missing
                case .redirects(let location): return .redirect(location)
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
        func make(suffixes: @escaping @Sendable () -> PublicSuffixList? = { .bundled },
                  shared: SharedMailboxDomains? = .bundled) -> DomainIcons {
            DomainIcons(
                store: store,
                fetcher: DomainIconFetcher(transport: sites, trackers: TrackerHosts([]), suffixes: suffixes),
                folder: folder, sharedMailboxes: shared, isOnline: { [self] in online.withLock { $0 } },
                now: { [self] in clock.withLock { $0 } })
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
                        .map { ($0["host"] as String, ($0["result"] as String?).flatMap { $0 == "notFound" ? nil : $0 } ?? "-") })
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

    @Test func theMainDomainComesFirstAndNothingAboveIt() {
        #expect(Self.hosts(for: "k7f3.mail.shop.example") == ["shop.example", "k7f3.mail.shop.example", "mail.shop.example"])
        #expect(Self.hosts(for: "shop.example") == ["shop.example"])
        #expect(Self.hosts(for: "news.shop.example.co.uk") == ["example.co.uk", "news.shop.example.co.uk", "shop.example.co.uk"])
        #expect(Self.hosts(for: "mail.someone.github.io") == ["someone.github.io", "mail.someone.github.io"])
        for suffix in ["github.io", "co.uk", "c.kobe.jp", "com", "example"] {
            #expect(Self.hosts(for: suffix).isEmpty, "\(suffix)")
        }
    }

    @Test func aDeepDomainStartsAtTheFifthLevel() {
        let five = ["example.co.uk", "d.c.b.a.example.co.uk", "c.b.a.example.co.uk", "b.a.example.co.uk", "a.example.co.uk"]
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
        #expect(Self.hosts(for: domain, trackers: ["a.click.shop.example"]) == ["shop.example", "click.shop.example"])
        #expect(Self.hosts(for: domain, trackers: ["shop.example"]).isEmpty)
    }

    @Test func withNoSuffixListNothingIsAsked() async throws {
        let fixture = try Fixture(["news.shop.example": .icon, "shop.example": .icon], suffixes: { nil })
        defer { fixture.remove() }
        try fixture.open("news.shop.example", "shop.example")
        try await settle()
        #expect(fixture.sites.requests.isEmpty)
    }

    /// The list takes a moment to read. The first avatar to be looked up reads it, or the first walk, each off the main
    /// thread, and a view's first frame doesn't.
    @Test func theSuffixListIsReadOffTheMainThread() async throws {
        let reads = Mutex<[Bool]>([])
        let suffixes: @Sendable () -> PublicSuffixList? = {
            reads.withLock { $0.append(Thread.isMainThread) }
            return .bundled
        }
        let fixture = try Fixture(["shop.example": .icon], suffixes: suffixes)
        defer { fixture.remove() }
        #expect(fixture.icons.iconInMemory(for: "mail.shop.example") == nil)
        #expect(reads.withLock { $0 }.isEmpty, "Read for a first frame")
        #expect(await fixture.icons.icon(for: "mail.shop.example") == nil)
        #expect(reads.withLock { $0 } == [false], "Showing")

        reads.withLock { $0 = [] }
        try fixture.open("shop.example")
        try await wait("No icon") { try fixture.found("shop.example") != nil }
        #expect(!reads.withLock { $0 }.isEmpty && !reads.withLock { $0 }.contains(true), "Asking")
        let relaunched = fixture.make(suffixes: suffixes)
        #expect(await relaunched.icon(for: "mail.shop.example") != nil)
        #expect(!reads.withLock { $0 }.contains(true), "Showing an icon")
    }

    // MARK: The main domain first

    /// The main domain has an icon, so no host below it hears of the mail, for this subdomain or the next.
    @Test func aCompanysIconIsAskedForAtItsMainDomainOnly() async throws {
        let fixture = try Fixture(["k7f3.mail.shop.example": .icon, "mail.shop.example": .icon, "shop.example": .icon])
        defer { fixture.remove() }
        try fixture.open("k7f3.mail.shop.example")
        try await wait("No icon") { try fixture.found("k7f3.mail.shop.example") == "icon shop.example" }
        try await settle()
        #expect(fixture.sites.urls == ["https://shop.example/apple-touch-icon.png"])
        #expect(fixture.icons.version == 1, "Avatars weren't told")
        #expect(await fixture.icons.icon(for: "k7f3.mail.shop.example") != nil)

        try fixture.open("m2x9.mail.shop.example")
        try await wait("No icon") { try fixture.found("m2x9.mail.shop.example") == "icon shop.example" }
        try await settle()
        #expect(fixture.sites.requests.count == 1)
    }

    /// The main domain may redirect to another host of the company, which is the only other one asked.
    @Test func theMainDomainsRedirectIsFollowedAndNothingElseAsked() async throws {
        let fixture = try Fixture(["shop.example": .redirects("https://www.shop.example/icon.png"), "www.shop.example": .icon,
                                   "k7f3.mail.shop.example": .icon, "mail.shop.example": .icon])
        defer { fixture.remove() }
        try fixture.open("k7f3.mail.shop.example")
        try await wait("No icon") { try fixture.found("k7f3.mail.shop.example") == "icon shop.example" }
        try await settle()
        #expect(fixture.sites.urls == ["https://shop.example/apple-touch-icon.png", "https://www.shop.example/icon.png"])
    }

    /// The main domain may have an icon, so while it can't be reached nothing below it is asked. The next attempt is a
    /// day later.
    @Test(arguments: [Site.fails(.timedOut), .fails(.secureConnectionFailed), .fails(.serverCertificateUntrusted),
                      .fails(.cannotConnectToHost), .breaks(503), .asksForAProxyLogin])
    func whileTheMainDomainCannotBeReachedNothingBelowIsAsked(failure: Site) async throws {
        let fixture = try Fixture(["shop.example": failure, "a.b.shop.example": .icon, "b.shop.example": .icon])
        defer { fixture.remove() }
        let main = "https://shop.example/apple-touch-icon.png"
        try fixture.open("a.b.shop.example")
        try await wait("Not asked") { fixture.sites.requests.count == 1 }
        try await settle()
        #expect(fixture.sites.urls == [main])
        #expect(try fixture.found("a.b.shop.example") == nil)
        #expect(try fixture.results == ["shop.example": "-"], "A failure was kept as an answer")

        try fixture.open("a.b.shop.example", hoursLater: 23.9)
        try await settle()
        #expect(fixture.sites.urls == [main], "Asked again within a day")
        try fixture.open("a.b.shop.example", hoursLater: 0.1)
        try await wait("Not asked again after a day") { fixture.sites.requests.count == 2 }
        try await settle()
        #expect(fixture.sites.urls == [main, main])

        fixture.hosts.withLock { $0["shop.example"] = .icon }
        try fixture.open("a.b.shop.example", hoursLater: 24)
        try await wait("No icon") { try fixture.found("a.b.shop.example") == "icon shop.example" }
        #expect(fixture.sites.urls == [main, main, main])
    }

    /// Offline, nothing is asked or noted, so the next open with a connection asks at once. A connection lost at the main
    /// domain ends the walk.
    @Test func offlineNothingIsAskedOrNoted() async throws {
        let fixture = try Fixture(["shop.example": .fails(.notConnectedToInternet), "mail.shop.example": .icon])
        defer { fixture.remove() }
        fixture.online.withLock { $0 = false }
        try fixture.open("mail.shop.example")
        try await settle()
        #expect(fixture.sites.requests.isEmpty)
        #expect(try fixture.results.isEmpty)
        let noted = try await fixture.store.reader.read {
            try Int.fetchOne($0, sql: "SELECT count(*) FROM openedDomain WHERE iconAskedAt IS NOT NULL")
        }
        #expect(noted == 0)

        fixture.online.withLock { $0 = true }
        try fixture.open("mail.shop.example")
        try await wait("Not asked") { fixture.sites.requests.count == 1 }
        try await settle()
        #expect(fixture.asked == ["shop.example"])
        #expect(try fixture.found("mail.shop.example") == nil)
    }

    // MARK: Below a main domain with no icon

    @Test func theWalkStopsAtTheFirstIcon() async throws {
        let fixture = try Fixture(["shop.example": .noIcon, "a.b.c.shop.example": .noIcon, "b.c.shop.example": .icon,
                                   "c.shop.example": .icon])
        defer { fixture.remove() }
        try fixture.open("a.b.c.shop.example")
        try await wait("No icon") { try fixture.found("a.b.c.shop.example") == "icon b.c.shop.example" }
        #expect(fixture.sites.urls == [
            "https://shop.example/apple-touch-icon.png", "https://shop.example/favicon.ico",
            "https://a.b.c.shop.example/apple-touch-icon.png", "https://a.b.c.shop.example/favicon.ico",
            "https://b.c.shop.example/apple-touch-icon.png",
        ])
        try await wait("Avatars weren't told") { fixture.icons.version == 1 }
        #expect(await fixture.icons.icon(for: "a.b.c.shop.example") != nil)
        #expect(fixture.icons.iconInMemory(for: "a.b.c.shop.example") != nil)
        // Neither the host's own mail nor its parent's was opened, and the main domain has none to show.
        #expect(await fixture.icons.icon(for: "b.c.shop.example") == nil)
        #expect(await fixture.icons.icon(for: "shop.example") == nil)
    }

    @Test func theWalkEndsBelowTheMainDomain() async throws {
        let fixture = try Fixture(["news.shop.example.co.uk": .noIcon, "shop.example.co.uk": .noIcon, "example.co.uk": .noIcon,
                                   "co.uk": .icon, "uk": .icon])
        defer { fixture.remove() }
        try fixture.open("news.shop.example.co.uk")
        try await wait("Not settled") { try fixture.found("news.shop.example.co.uk") == "noIcon" }
        #expect(fixture.asked == ["example.co.uk", "news.shop.example.co.uk", "shop.example.co.uk"])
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

    /// The main domain has no DNS entry. A host below it answers, before or after another that has none either, so the
    /// network works, and the ones that weren't found have no icon.
    @Test(arguments: ["a.b.shop.example", "b.shop.example"], [Site.icon, .noIcon])
    func aMissingMainDomainIsSettledOnceAHostBelowAnswers(answers: String, site: Site) async throws {
        let fixture = try Fixture([answers: site])
        defer { fixture.remove() }
        try fixture.open("a.b.shop.example")
        try await wait("Not settled") { try fixture.found("a.b.shop.example") != nil }
        let hasIcon = if case .icon = site { true } else { false }
        #expect(try fixture.found("a.b.shop.example") == (hasIcon ? "icon \(answers)" : "noIcon"))
        var expected = ["shop.example": "noIcon", "a.b.shop.example": "noIcon", "b.shop.example": "noIcon"]
        if hasIcon { expected[answers] = "icon" }
        // The walk stops at the first icon.
        if hasIcon, answers == "a.b.shop.example" { expected["b.shop.example"] = nil }
        #expect(try fixture.results == expected)
        #expect(fixture.asked == ["shop.example", "a.b.shop.example", "b.shop.example"].filter { expected[$0] != nil })
    }

    /// No host is found, which is also how a network without DNS looks: each is asked, and none is taken to have no icon.
    @Test func whenDNSFindsNoHostNothingIsKept() async throws {
        let fixture = try Fixture([:])
        defer { fixture.remove() }
        try fixture.open("mail.shop.example")
        try await wait("The host below wasn't asked") { fixture.sites.requests.count == 2 }
        try await settle()
        #expect(fixture.asked == ["shop.example", "mail.shop.example"])
        #expect(try fixture.found("mail.shop.example") == nil)
        #expect(try fixture.results == ["mail.shop.example": "-", "shop.example": "-"])
        try fixture.open("mail.shop.example", hoursLater: 23.9)
        try await settle()
        #expect(fixture.sites.requests.count == 2)

        fixture.hosts.withLock { $0 = ["mail.shop.example": .icon, "shop.example": .icon] }
        try fixture.open("mail.shop.example", hoursLater: 0.1)
        try await wait("No icon") { try fixture.found("mail.shop.example") == "icon shop.example" }
        #expect(fixture.sites.requests.count == 3)
    }

    /// DNS finds neither the main domain nor the first subdomain opened. Others opened that day are asked.
    @Test func otherSubdomainsAreAskedWhileTheMainDomainIsMissing() async throws {
        let fixture = try Fixture(["b.shop.example": .icon, "c.shop.example": .noIcon])
        defer { fixture.remove() }
        try fixture.open("a.shop.example")
        try await settle()
        try fixture.open("b.shop.example", "c.shop.example", hoursLater: 1)
        try await settle()
        #expect(Set(fixture.asked) == ["shop.example", "a.shop.example", "b.shop.example", "c.shop.example"])
        #expect(try fixture.sites.requests.count == 5 && fixture.results["shop.example"] == "-")
        #expect(try fixture.found("b.shop.example") == "icon b.shop.example" && fixture.found("c.shop.example") == nil)
    }

    /// A host that answered on an earlier day says nothing of the network now, so the missing main domain stays open.
    @Test func anAnswerKeptBelowDoesNotShowThatTheMainDomainIsMissing() async throws {
        let fixture = try Fixture([:])
        defer { fixture.remove() }
        // The version before asked the sender's domain first, and could end there.
        fixture.online.withLock { $0 = false }
        try fixture.open("b.shop.example")
        let before = fixture.clock.withLock { $0 }, host = "b.shop.example"
        #expect(try fixture.store.claimIconRequest(domain: host, at: before))
        #expect(try fixture.store.claimIconHost(host, forWalkFrom: host, claimedAt: before) == .claimed)
        try fixture.store.recordIconAnswer(.noIcon, host: host, claimedAt: before)
        try await settle()
        fixture.online.withLock { $0 = true }
        try fixture.open("b.shop.example", hoursLater: 24)
        try await wait("Not asked") { fixture.asked == ["shop.example"] }
        try await settle()
        #expect(fixture.sites.requests.count == 1)
        #expect(try fixture.found("b.shop.example") == nil)
        #expect(try fixture.results == ["b.shop.example": "noIcon", "shop.example": "-"])
    }

    /// The main domain has just answered, so the network works, and the missing subdomain isn't looked up every day.
    @Test func aMissingSubdomainOfACompanyWithNoIconIsSettled() async throws {
        let fixture = try Fixture(["shop.example": .noIcon])
        defer { fixture.remove() }
        try fixture.open("mail.shop.example")
        try await wait("Not settled") { try fixture.found("mail.shop.example") == "noIcon" }
        #expect(fixture.sites.requests.count == 3)
    }

    /// A level below the main domain that fails doesn't end the walk, and once one above it gives an icon it isn't asked
    /// again.
    @Test(arguments: [Site.fails(.timedOut), .fails(.secureConnectionFailed), .fails(.cannotConnectToHost), .breaks(503),
                      .asksForAProxyLogin])
    func anIconAboveALevelThatFailsSettlesTheWalk(failure: Site) async throws {
        let fixture = try Fixture(["shop.example": .noIcon, "a.b.shop.example": failure, "b.shop.example": .icon])
        defer { fixture.remove() }
        try fixture.open("a.b.shop.example")
        try await wait("No icon") { try fixture.found("a.b.shop.example") == "icon b.shop.example" }
        #expect(fixture.asked == ["shop.example", "a.b.shop.example", "b.shop.example"])
        #expect(try fixture.results["a.b.shop.example"] == "-", "A failure was kept as an answer")
        let count = fixture.sites.requests.count
        try fixture.open("a.b.shop.example", hoursLater: 48)
        try await settle()
        #expect(fixture.sites.requests.count == count)
    }

    /// With no icon elsewhere, a level that failed may still have one: only it is asked again, once a day. A hotel's
    /// sign-in page or a proxy's login part way up is no different.
    @Test(arguments: [Site.fails(.timedOut), .fails(.serverCertificateUntrusted), .breaks(503), .asksForAProxyLogin])
    func aLevelThatFailsIsNotSettledAsNoIcon(failure: Site) async throws {
        let fixture = try Fixture(["a.b.shop.example": .noIcon, "b.shop.example": failure, "shop.example": .noIcon])
        defer { fixture.remove() }
        try fixture.open("a.b.shop.example")
        try await wait("The walk didn't go on") { try fixture.results["b.shop.example"] == "-" }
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

    /// The connection goes part way up. Nothing more is asked, and what has answered isn't taken for the whole.
    @Test func losingTheConnectionEndsTheWalk() async throws {
        let fixture = try Fixture(["shop.example": .noIcon, "a.b.c.shop.example": .noIcon,
                                   "b.c.shop.example": .fails(.notConnectedToInternet), "c.shop.example": .icon])
        defer { fixture.remove() }
        try fixture.open("a.b.c.shop.example")
        try await wait("Not asked") { fixture.asked.last == "b.c.shop.example" }
        try await settle()
        #expect(fixture.asked.last == "b.c.shop.example")
        #expect(try fixture.found("a.b.c.shop.example") == nil)

        fixture.hosts.withLock { $0["b.c.shop.example"] = .icon }
        try fixture.open("a.b.c.shop.example", hoursLater: 24)
        try await wait("No icon") { try fixture.found("a.b.c.shop.example") == "icon b.c.shop.example" }
    }

    /// Only an answer in the same walk shows that a host doesn't exist. One kept from before says nothing of the network
    /// now.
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
        let fixture = try Fixture(["shop.example": .noIcon, "x.mail.shop.example": .noIcon, "y.mail.shop.example": .noIcon,
                                   "mail.shop.example": .icon])
        defer { fixture.remove() }
        for domain in ["x.mail.shop.example", "y.mail.shop.example", "mail.shop.example"] {
            try fixture.open(domain)
            try await wait("No icon") { try fixture.found(domain) == "icon mail.shop.example" }
            #expect(await fixture.icons.icon(for: domain) != nil, "\(domain)")
        }
        #expect(fixture.asked == ["shop.example", "x.mail.shop.example", "mail.shop.example", "y.mail.shop.example"])
        let files = try FileManager.default.contentsOfDirectory(atPath: fixture.folder.path(percentEncoded: false))
        #expect(files.count == 1)
    }

    /// Both walks are at the main domain while it is being asked.
    @Test(arguments: [Site.icon, .noIcon])
    func twoWalksAtOnceAskTheirMainDomainOnce(main: Site) async throws {
        let fixture = try Fixture(["shop.example": main])
        defer { fixture.remove() }
        fixture.held.withLock { $0 = true }
        try fixture.open("news.shop.example", "mail.shop.example")
        try await wait("Not asked") { fixture.sites.requests.count == 1 }
        try await Task.sleep(for: .milliseconds(300))
        #expect(fixture.walking == ["mail.shop.example", "news.shop.example"])
        fixture.held.withLock { $0 = false }
        try await wait("Not settled") {
            try fixture.found("news.shop.example") != nil && fixture.found("mail.shop.example") != nil
        }
        try await settle()
        #expect(try fixture.found("news.shop.example") == fixture.found("mail.shop.example"))
        #expect(fixture.sites.urls.filter { $0 == "https://shop.example/apple-touch-icon.png" }.count == 1)
    }

    /// Many new subdomains of a company whose main domain never answers: it is asked once a day in all, and none of them
    /// is.
    @Test func aMainDomainThatNeverAnswersIsAskedOnceADayInAll() async throws {
        let fixture = try Fixture(["shop.example": .fails(.timedOut)])
        defer { fixture.remove() }
        for number in 0..<5 {
            try fixture.open("s\(number).shop.example", hoursLater: 1)
            try await settle()
        }
        #expect(fixture.sites.urls == ["https://shop.example/apple-touch-icon.png"])
    }

    // MARK: Showing

    /// A sender's domain nobody opened mail from shows its main domain's icon, with no request, in a later launch too.
    @Test func anUnopenedSubdomainShowsItsMainDomainsIcon() async throws {
        let fixture = try Fixture(["shop.example": .icon, "other.example": .noIcon, "mail.other.example": .icon])
        defer { fixture.remove() }
        #expect(await fixture.icons.icon(for: "news.shop.example") == nil)
        try fixture.open("shop.example", "mail.other.example")
        try await wait("No icons") { fixture.icons.version == 2 }
        let count = fixture.sites.requests.count
        for icons in [fixture.icons!, fixture.make()] {
            #expect(await icons.icon(for: "news.shop.example") != nil)
            #expect(icons.iconInMemory(for: "news.shop.example") != nil)
            // An icon below a main domain that has none stands only for the domains whose walk ended there.
            #expect(await icons.icon(for: "mail.other.example") != nil)
            #expect(await icons.icon(for: "news.other.example") == nil)
            #expect(await icons.icon(for: "other.example") == nil)
        }
        try await settle()
        #expect(fixture.sites.requests.count == count)
    }

    /// A store as the version before the main domain came first leaves it, at the newest migration it had. Every icon it
    /// showed still shows, also where a walk ended at a subdomain, and no host that answered is asked again.
    @Test func iconsFromBeforeTheMainDomainCameFirstStillShow() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "DomainIconWalkTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "Before.sqlite"), icons = folder.appending(path: "DomainIcons")
        let asked = Date(timeIntervalSince1970: 1_797_000_000)
        let settled = ["news.shop.example": "news.shop.example", "a.mail.shop.example": "mail.shop.example",
                       "shop.example": "shop.example", "news.late.example": "news.late.example"]
        do {
            let queue = try DatabaseQueue(path: url.path(percentEncoded: false))
            try Schema.migrator.migrate(queue, upTo: Schema.iconHosts)
            try await queue.write { db in
                let time = Int64(1_797_000_000_000)
                func add(_ domain: String, _ result: String?, _ host: String?) throws {
                    try db.execute(sql: """
                        INSERT INTO openedDomain (domain, openedAt, iconAskedAt, iconResult, iconHost) VALUES (?, 5, ?, ?, ?)
                        """, arguments: [domain, time, result, host])
                }
                for (domain, host) in settled { try add(domain, "icon", host) }
                try add("news.none.example", "noIcon", nil)
                try add("b.open.example", nil, nil)
                let answers: [(String, String?)] = [
                    ("news.shop.example", "icon"), ("a.mail.shop.example", "noIcon"), ("mail.shop.example", "icon"),
                    ("shop.example", "icon"), ("news.late.example", "icon"), ("news.none.example", "noIcon"),
                    ("none.example", "noIcon"), ("b.open.example", nil), ("open.example", "noIcon"),
                ]
                for (host, result) in answers {
                    try db.execute(sql: "INSERT INTO iconHost (host, askedAt, result) VALUES (?, ?, ?)",
                                   arguments: [host, time, result])
                }
            }
            try queue.close()
        }
        // Each host's icon has a width of its own, so the test can tell whose shows.
        let widths = ["news.shop.example": 40, "mail.shop.example": 41, "shop.example": 42, "news.late.example": 43]
        let cache = RemoteImageCache(folder: icons, limit: .max)
        for (host, width) in widths {
            try await cache.store(TestIcon.png(width, 40), mimeType: "image/png",
                                  at: #require(URL(string: "https://\(host)")), generation: cache.generation)
        }

        let store = try MailStore(url: url)
        let sites = RecordingSites { _ in .image(TestIcon.png(64, 64)) }
        // A year on.
        let shown = DomainIcons(store: store, fetcher: DomainIconFetcher(transport: sites, trackers: TrackerHosts([])),
                                folder: icons, isOnline: { true }, now: { asked + 365 * 24 * 60 * 60 })
        for (domain, host) in settled {
            #expect(await shown.icon(for: domain)?.cgImage?.width == widths[host], "\(domain)")
        }
        #expect(await shown.icon(for: "new.shop.example")?.cgImage?.width == 42, "Not the main domain's")
        #expect(sites.requests.isEmpty)

        // Opening mail from every one of them asks only the host that never answered.
        shown.opened(Set(settled.keys).union(["news.none.example", "b.open.example"]))
        for _ in 0..<2_000 where shown.version == 0 { try await Task.sleep(for: .milliseconds(10)) }
        try await Task.sleep(for: .milliseconds(300))
        #expect(sites.urls == ["https://b.open.example/apple-touch-icon.png"])
        #expect(await shown.icon(for: "b.open.example")?.cgImage?.width == 64)
    }

    // MARK: Shared mailboxes

    /// A shared mailbox's domain below a company's: the company's icon is on the phone, and mail from the mailbox or
    /// below it never shows it. With no list, nobody's icon shows.
    @Test func aSharedMailboxBelowACompanyShowsNoIcon() async throws {
        let fixture = try Fixture(["shop.example": .icon])
        defer { fixture.remove() }
        try fixture.open("shop.example")
        try await wait("No icon") { try fixture.found("shop.example") == "icon shop.example" }

        let icons = fixture.make(shared: SharedMailboxDomains(text: "relay.shop.example"))
        for domain in ["relay.shop.example", "a.relay.shop.example"] {
            #expect(await icons.icon(for: domain) == nil, "\(domain)")
            #expect(icons.iconInMemory(for: domain) == nil, "\(domain)")
        }
        // Only the listed domain and what is below it.
        #expect(await icons.icon(for: "news.shop.example") != nil)
        #expect(await icons.icon(for: "shop.example") != nil)
        #expect(await fixture.make(shared: nil).icon(for: "news.shop.example") == nil)
        #expect(fixture.sites.requests.count == 1)
    }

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
            let icons = fixture.make(shared: list)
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
        let fixture = try Fixture(["shop.example": .noIcon, "news.shop.example": .icon])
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
        #expect(fixture.asked == ["shop.example", "news.shop.example", "shop.example", "news.shop.example"])
    }

    /// Sign-out while two walks wait on one parent: the answer that comes later goes nowhere, and no walk goes on.
    @Test func signOutPartWayUpKeepsNothing() async throws {
        let fixture = try Fixture(["shop.example": .noIcon, "a.mail.shop.example": .noIcon, "b.mail.shop.example": .noIcon,
                                   "mail.shop.example": .icon])
        defer { fixture.remove() }
        fixture.heldHosts.withLock { $0 = ["mail.shop.example"] }
        try fixture.open("a.mail.shop.example", "b.mail.shop.example")
        try await wait("Not both at the parent") {
            try fixture.sites.requests.count == 7
                && fixture.results == ["shop.example": "noIcon", "a.mail.shop.example": "noIcon",
                                        "b.mail.shop.example": "noIcon", "mail.shop.example": "-"]
        }
        try await Task.sleep(for: .milliseconds(300))
        let asked = [
            "https://a.mail.shop.example/apple-touch-icon.png", "https://a.mail.shop.example/favicon.ico",
            "https://b.mail.shop.example/apple-touch-icon.png", "https://b.mail.shop.example/favicon.ico",
            "https://mail.shop.example/apple-touch-icon.png",
            "https://shop.example/apple-touch-icon.png", "https://shop.example/favicon.ico",
        ]
        #expect(fixture.sites.urls.sorted() == asked)
        #expect(try fixture.found("a.mail.shop.example") == nil && fixture.found("b.mail.shop.example") == nil)
        try fixture.store.eraseAll()
        try await fixture.icons.removeAll()
        fixture.heldHosts.withLock { $0 = [] }
        try await settle()
        #expect(fixture.sites.urls.sorted() == asked)
        #expect(try fixture.results.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: fixture.folder.path(percentEncoded: false)))
    }
}
