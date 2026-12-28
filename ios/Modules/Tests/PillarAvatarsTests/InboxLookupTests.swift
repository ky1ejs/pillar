import Foundation
import GRDB
import PillarStore
import PillarSync
import Synchronization
import Testing
@testable import PillarAvatars

/// Decision 0157: verified mail in the inbox has its company's main domain looked up with nothing opened. Who is asked,
/// who never is, and when. The sites are made up.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct InboxLookupTests {
    /// What a made-up host does when asked for either path.
    enum Site: Sendable {
        case icon, logo, noIcon, redirects(String), fails(URLError.Code)
    }

    /// An account whose inbox a test fills, with the app in use.
    @MainActor
    private final class Fixture {
        static let start = Date(timeIntervalSince1970: 1_797_000_000)
        static let own = SendAsAddress(address: "sam@own.example", isPrimary: true, isDefault: true)
        let store: MailStore
        let folder = FileManager.default.temporaryDirectory
            .appending(path: "InboxLookupTests-\(UUID().uuidString)")
            .appending(path: "DomainIcons", directoryHint: .isDirectory)
        /// A host that isn't named gives an icon.
        let hosts: Mutex<[String: Site]>
        let clock = Mutex(Fixture.start)
        let online = Mutex(true)
        /// Requests to these hosts wait. Nil holds every host.
        let held = Mutex<Set<String>?>([])
        let running = Mutex((now: 0, most: 0))
        private(set) var sites: RecordingSites!
        private(set) var icons: DomainIcons!

        init(_ hosts: [String: Site] = [:]) throws {
            store = try .inMemory()
            try store.replaceSendAs([Self.own])
            self.hosts = Mutex(hosts)
            sites = RecordingSites { [self] url in
                let host = url.host() ?? ""
                running.withLock {
                    $0.now += 1
                    $0.most = max($0.most, $0.now)
                }
                defer { running.withLock { $0.now -= 1 } }
                while held.withLock({ $0?.contains(host) ?? true }) { await RecordingSites.hold(for: .milliseconds(5)) }
                switch self.hosts.withLock({ $0[host] }) ?? .icon {
                case .icon: return .image(TestIcon.png(64, 64))
                case .logo: return .image(TestLogo.square)
                case .noIcon: return .missing
                case .redirects(let location): return .redirect(location)
                case .fails(let code): throw URLError(code)
                }
            }
            icons = make()
            icons.isActive = true
        }

        /// The icons as another launch would make them, on the same store and folder.
        func make(
            records: (any CompanyLogoRecords)? = nil, shared: SharedMailboxDomains? = .bundled,
            suffixes: @escaping @Sendable () -> PublicSuffixList? = { .bundled }
        ) -> DomainIcons {
            DomainIcons(
                store: store,
                fetcher: DomainIconFetcher(transport: sites, trackers: TrackerHosts([]), suffixes: suffixes),
                logoRecords: records, folder: folder, sharedMailboxes: shared,
                isOnline: { [self] in online.withLock { $0 } }, now: { [self] in clock.withLock { $0 } })
        }

        /// Stores a message `minutes` after the start, in a thread of its own unless `thread` names one.
        func add(
            _ id: String, thread: String? = nil, from address: String, minutes: Double = 0, verdict: DMARCVerdict = .pass,
            labels: Set<String> = [Label.inboxID]
        ) throws {
            try store.apply(SyncBatch(messages: [Message(
                id: id, threadID: thread ?? id, internalDate: Self.start + minutes * 60, labelIDs: labels, snippet: "",
                headers: MessageHeaders(subject: "Sale", from: EmailAddress(address: address)), dmarcVerdict: verdict)]))
        }

        func pass(hours: Double) { clock.withLock { $0 += hours * 3_600 } }

        var asked: [String] { sites.urls }

        /// Whether nothing is being read or looked up, nor waits to be.
        var isIdle: Bool { Self.isIdle(icons) }
        static func isIdle(_ icons: DomainIcons) -> Bool {
            let mirror = Mirror(reflecting: icons)
            return (mirror.descendant("inboxLookups") as? [String: Task<Void, Never>])?.isEmpty == true
                && (mirror.descendant("walks") as? [String: Task<Void, Never>])?.isEmpty == true
                && mirror.descendant("inboxRead").map { Mirror(reflecting: $0).children.isEmpty } == true
        }

        func count(_ table: String) throws -> Int {
            try store.reader.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM \(table)") ?? 0 }
        }

        var files: [String] {
            (try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) ?? []
        }

        func remove() { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }
    }

    private final class Records: CompanyLogoRecords {
        let asked = Mutex<[String]>([])
        let logos: Set<String>

        init(logos: Set<String>) { self.logos = logos }

        func logoURL(for mainDomain: String) async throws -> URL? {
            asked.withLock { $0.append(mainDomain) }
            return logos.contains(mainDomain) ? URL(string: "https://files.example.com/logo.svg") : nil
        }
    }

    /// Reads the inbox and waits until every lookup it led to has ended.
    private func lookUp(_ fixture: Fixture, with icons: DomainIcons? = nil) async throws {
        let icons: DomainIcons = icons ?? fixture.icons
        icons.inboxChanged()
        try await wait("the lookups to end", seen: { "Asked \(fixture.asked)" }) { Fixture.isIdle(icons) }
    }

    /// Long enough for a request that shouldn't happen to have happened.
    private func settle() async throws { try await Task.sleep(for: .milliseconds(200)) }

    nonisolated private static func icon(_ host: String) -> String { "https://\(host)/apple-touch-icon.png" }
    nonisolated private static func favicon(_ host: String) -> String { "https://\(host)/favicon.ico" }

    // MARK: Who is asked

    /// Mail from a subdomain made for one recipient, never opened. Whatever the main domain answers, nothing below it is
    /// asked, and nothing is recorded as opened.
    @Test(arguments: [
        (Site.icon, [icon("shop.example")]),
        (.noIcon, [icon("shop.example"), favicon("shop.example")]),
        (.fails(.cannotFindHost), [icon("shop.example")]),
        (.fails(.timedOut), [icon("shop.example")]),
        (.redirects("https://www.shop.example/icon.png"), [icon("shop.example"), "https://www.shop.example/icon.png"]),
        (.redirects("https://elsewhere.example/icon.png"), [icon("shop.example"), favicon("shop.example")]),
    ])
    func onlyTheMainDomainIsAskedBeforeAnOpen(site: Site, urls: [String]) async throws {
        let fixture = try Fixture(["shop.example": site])
        defer { fixture.remove() }
        try fixture.add("m1", from: "news@k7f3.mail.shop.example")
        try await lookUp(fixture)
        #expect(fixture.asked == urls)
        #expect(try fixture.count("openedDomain") == 0)
    }

    /// Several senders of one company, in several threads, make one lookup of it. The icon it gives stands for each.
    @Test func aCompanyIsAskedOnceForAllItsSenders() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.add("m1", from: "a@k7f3.mail.shop.example")
        try fixture.add("m2", from: "b@news.shop.example", minutes: 1)
        try fixture.add("m3", from: "c@shop.example", minutes: 2)
        let version = fixture.icons.version
        try await lookUp(fixture)
        #expect(fixture.asked == [Self.icon("shop.example")])
        #expect(fixture.icons.version == version + 1, "The rows on screen aren't told")
        #expect(await fixture.icons.icon(for: "k7f3.mail.shop.example") != nil)
        #expect(await fixture.icons.icon(for: "news.shop.example") != nil)
    }

    /// The published logo comes first here too, by the main domain's name alone, and settles it.
    @Test func theLogoIsLookedUpAtTheMainDomainOnly() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let records = Records(logos: ["shop.example"]), icons = fixture.make(records: records)
        icons.isActive = true
        try fixture.add("m1", from: "news@k7f3.mail.shop.example")
        try fixture.add("m2", from: "news@post.plain.example", minutes: -1)
        fixture.hosts.withLock { $0["files.example.com"] = .logo }
        try await lookUp(fixture, with: icons)
        #expect(records.asked.withLock { $0.sorted() } == ["plain.example", "shop.example"])
        #expect(fixture.asked.sorted() == [
            "https://files.example.com/logo.svg", Self.icon("plain.example"),
        ])
        #expect(await icons.logo(for: "k7f3.mail.shop.example") != nil)
        try await lookUp(fixture, with: icons)
        #expect(records.asked.withLock { $0.count } == 2 && fixture.asked.count == 2)
    }

    // MARK: Who never is

    /// Each beside a company that is asked, so the inbox was read.
    @Test(arguments: [
        "failed", "no result", "shared mailbox", "below a shared mailbox", "public suffix", "private suffix", "no host name",
        "own address", "sent from elsewhere", "archived", "a newer message failed", "trashed", "spam",
    ])
    func mailThatIsNoVerifiedCompanysAsksNobody(kind: String) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.add("control", from: "news@control.example")
        let company = "news@mail.shop.example"
        switch kind {
        case "failed": try fixture.add("m", from: company, verdict: .notPass)
        case "no result": try fixture.add("m", from: company, verdict: .unknown)
        case "shared mailbox": try fixture.add("m", from: "ada@gmail.com")
        case "below a shared mailbox": try fixture.add("m", from: "hidden@privaterelay.appleid.com")
        case "public suffix": try fixture.add("m", from: "news@co.uk")
        case "private suffix": try fixture.add("m", from: "news@github.io")
        case "no host name": try fixture.add("m", from: "news@192.0.2.1")
        case "own address": try fixture.add("m", from: "Sam@Own.example")
        case "sent from elsewhere": try fixture.add("m", from: "sam@old.example", labels: [Label.inboxID, "SENT"])
        case "archived": try fixture.add("m", from: company, labels: [])
        case "a newer message failed":
            try fixture.add("m1", thread: "t", from: company)
            try fixture.add("m2", thread: "t", from: company, minutes: 1, verdict: .notPass)
        case "trashed":
            try fixture.add("m1", thread: "t", from: company, minutes: 1, labels: [Label.inboxID, Label.trashID])
            try fixture.add("m2", thread: "t", from: "ada@example.com", verdict: .unknown)
        default:
            try fixture.add("m1", thread: "t", from: company, minutes: 1, labels: [Label.inboxID, Label.spamID])
            try fixture.add("m2", thread: "t", from: "ada@example.com", verdict: .unknown)
        }
        try await lookUp(fixture)
        #expect(fixture.asked == [Self.icon("control.example")])
    }

    /// The account's reply is the newest message of a company's thread. The avatar is still the company's, which is asked,
    /// and the account's own domain isn't.
    @Test func aThreadTheAccountAnsweredAsksItsCompany() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.add("m1", thread: "t", from: "news@shop.example")
        try fixture.add("m2", thread: "t", from: "sam@own.example", minutes: 1, labels: ["SENT"])
        try await lookUp(fixture)
        #expect(fixture.asked == [Self.icon("shop.example")])
    }

    @Test(arguments: ["no suffix list", "no shared mailbox list", "own addresses not known yet"])
    func withoutWhatTellsACompanyNothingIsAsked(missing: String) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.add("m1", from: "news@shop.example")
        let icons = switch missing {
        case "no suffix list": fixture.make(suffixes: { nil })
        case "no shared mailbox list": fixture.make(shared: nil)
        default: fixture.make()
        }
        icons.isActive = true
        if missing == "own addresses not known yet" { try fixture.store.replaceSendAs([]) }
        try await lookUp(fixture, with: icons)
        #expect(fixture.asked.isEmpty)
        #expect(try fixture.count("iconHost") == 0)
    }

    // MARK: Once

    /// An answer holds across a relaunch and a year.
    @Test(arguments: [Site.icon, .noIcon])
    func aMainDomainThatAnsweredIsNeverAskedAgain(site: Site) async throws {
        let fixture = try Fixture(["shop.example": site])
        defer { fixture.remove() }
        try fixture.add("m1", from: "news@mail.shop.example")
        try await lookUp(fixture)
        let asked = fixture.asked
        #expect(!asked.isEmpty)

        try fixture.add("m2", from: "news@other.shop.example", minutes: 5)
        try await lookUp(fixture)
        fixture.pass(hours: 24 * 365)
        try await lookUp(fixture)
        let relaunched = fixture.make()
        relaunched.isActive = true
        try await lookUp(fixture, with: relaunched)
        #expect(fixture.asked == asked)
    }

    /// Across a relaunch too: not within a day, and a day later only once the inbox has changed again.
    @Test(arguments: [URLError.Code.timedOut, .cannotFindHost])
    func aMainDomainThatGaveNoAnswerIsAskedOnceADay(code: URLError.Code) async throws {
        let fixture = try Fixture(["shop.example": .fails(code)])
        defer { fixture.remove() }
        try fixture.add("m1", from: "news@mail.shop.example")
        try await lookUp(fixture)
        #expect(fixture.asked.count == 1)
        try await lookUp(fixture)
        fixture.pass(hours: 23.9)
        let relaunched = fixture.make()
        relaunched.isActive = true
        try await lookUp(fixture, with: relaunched)
        #expect(fixture.asked.count == 1, "Asked again within a day")

        fixture.pass(hours: 0.2)
        try await settle()
        #expect(fixture.asked.count == 1, "Asked again with no sync")
        fixture.hosts.withLock { $0 = [:] }
        try await lookUp(fixture, with: relaunched)
        #expect(fixture.asked == [Self.icon("shop.example"), Self.icon("shop.example")])
        #expect(await relaunched.icon(for: "mail.shop.example") != nil)
    }

    @Test func offlineNothingIsAskedOrNoted() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.add("m1", from: "news@shop.example")
        fixture.online.withLock { $0 = false }
        try await lookUp(fixture)
        #expect(fixture.asked.isEmpty)
        #expect(try fixture.count("iconHost") == 0)

        fixture.online.withLock { $0 = true }
        try await lookUp(fixture)
        #expect(fixture.asked == [Self.icon("shop.example")])
    }

    /// The connection goes while companies wait: they are neither asked nor noted, and the next sync asks them.
    @Test func losingTheConnectionLeavesTheRestForTheNextSync() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        for number in 0..<6 { try fixture.add("m\(number)", from: "news@company\(number).example", minutes: -Double(number)) }
        fixture.held.withLock { $0 = nil }
        fixture.icons.inboxChanged()
        try await wait("three requests") { fixture.asked.count == 3 }
        fixture.online.withLock { $0 = false }
        fixture.held.withLock { $0 = [] }
        try await wait("the lookups to end") { fixture.isIdle }
        #expect(fixture.asked.count == 3)
        #expect(try fixture.count("iconHost") == 3)

        fixture.online.withLock { $0 = true }
        try await lookUp(fixture)
        #expect(Set(fixture.asked) == Set((0..<6).map { Self.icon("company\($0).example") }) && fixture.asked.count == 6)
    }

    // MARK: How many

    /// Newest thread first, three at once: with one of the three let go at a time, the next asked is always the next
    /// newest.
    @Test func fiftyCompaniesAreAskedNewestFirstThreeAtOnce() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        // Stored in another order than their dates'.
        let companies = (0..<50).map { "company\($0).example" }
        for number in (0..<50).sorted(by: { $0 * 7 % 50 < $1 * 7 % 50 }) {
            try fixture.add("m\(number)", from: "news@mail.\(companies[number])", minutes: -Double(number))
        }
        fixture.held.withLock { $0 = Set(companies) }
        fixture.icons.inboxChanged()
        try await wait("three requests") { fixture.asked.count == 3 }
        try await settle()
        #expect(Set(fixture.asked) == Set(companies.prefix(3).map(Self.icon)))
        for next in 3..<50 {
            _ = fixture.held.withLock { $0?.remove(companies[next - 3]) }
            try await wait("request \(next + 1)", seen: { "\(fixture.asked)" }) { fixture.asked.count == next + 1 }
            #expect(fixture.asked.last == Self.icon(companies[next]))
        }
        fixture.held.withLock { $0 = [] }
        try await wait("the lookups to end") { fixture.isIdle }
        #expect(fixture.asked.count == 50)
        #expect(fixture.running.withLock { $0.most } == 3)
        #expect(fixture.files.count == 50)
    }

    /// Three companies of the inbox hold every place. A mail opened meanwhile has its company asked at once, and the
    /// inbox's fourth waits until fewer than three are out.
    @Test func anOpenedMailWaitsForNoLookupOfTheInbox() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        for number in 0..<4 { try fixture.add("m\(number)", from: "news@company\(number).example", minutes: -Double(number)) }
        try fixture.add("opened", from: "news@shop.example", labels: [])
        fixture.held.withLock { $0 = nil }
        fixture.icons.inboxChanged()
        try await wait("three requests") { fixture.asked.count == 3 }

        fixture.icons.opened(
            try fixture.store.recordOpenedDomains(messageIDs: ["opened"], at: Fixture.start) { _ in false })
        try await wait("the opened mail's request") { fixture.asked.count == 4 }
        #expect(fixture.asked.last == Self.icon("shop.example"))
        fixture.held.withLock { $0 = ["shop.example", "company1.example", "company2.example"] }
        try await wait("the first company's answer") { fixture.files.count == 1 }
        try await settle()
        #expect(fixture.asked.count == 4, "The inbox made a fourth lookup")

        fixture.held.withLock { $0 = [] }
        try await wait("the lookups to end") { fixture.isIdle }
        #expect(fixture.asked.last == Self.icon("company3.example") && fixture.asked.count == 5)
    }

    // MARK: Only in use

    @Test func nothingStartsWhileTheAppIsNotInUse() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        for number in 0..<5 { try fixture.add("m\(number)", from: "news@company\(number).example", minutes: -Double(number)) }
        // As at a launch by a push, before any view: nothing has said the app is in use.
        let icons = fixture.make()
        icons.inboxChanged()
        try await settle()
        #expect(fixture.asked.isEmpty)

        // What the sync owed starts with the app in use, and what waits stops with it.
        fixture.held.withLock { $0 = nil }
        icons.isActive = true
        try await wait("three requests") { fixture.asked.count == 3 }
        icons.isActive = false
        fixture.held.withLock { $0 = [] }
        try await wait("the lookups to end") { Fixture.isIdle(icons) }
        try await settle()
        #expect(fixture.asked.count == 3, "A lookup started with the app not in use")

        icons.isActive = true
        try await wait("the rest") { fixture.asked.count == 5 && Fixture.isIdle(icons) }
    }

    // MARK: Sign-out

    /// Sign-out with three requests out and seven companies waiting. The answers come after it.
    @Test func signOutStopsTheLookupsAndKeepsNothing() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        for number in 0..<10 { try fixture.add("m\(number)", from: "news@company\(number).example", minutes: -Double(number)) }
        fixture.held.withLock { $0 = nil }
        fixture.icons.inboxChanged()
        try await wait("three requests") { fixture.asked.count == 3 }

        // In `MailModel.eraseAll`'s order.
        fixture.icons.cancelRequests()
        try fixture.store.eraseAll()
        try await fixture.icons.removeAll()
        fixture.held.withLock { $0 = [] }
        try await wait("the held answers") { fixture.running.withLock { $0.now } == 0 }
        fixture.icons.inboxChanged()
        try await settle()
        #expect(fixture.asked.count == 3)
        #expect(fixture.files.isEmpty)
        #expect(try fixture.count("iconHost") == 0 && fixture.count("companyLogo") == 0)
        #expect(await fixture.icons.icon(for: "company0.example") == nil)
    }

    /// Cancelling alone, with the mail still stored, as sign-out does first: the companies that wait aren't asked.
    @Test func cancellingDropsTheCompaniesThatWait() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        for number in 0..<10 { try fixture.add("m\(number)", from: "news@company\(number).example") }
        fixture.held.withLock { $0 = nil }
        fixture.icons.inboxChanged()
        try await wait("three requests") { fixture.asked.count == 3 }
        fixture.icons.cancelRequests()
        fixture.held.withLock { $0 = [] }
        try await settle()
        #expect(fixture.asked.count == 3)
    }

    // MARK: After an open

    /// The main domain gave no icon before the open. The open asks only below it, from the sender's domain upward.
    @Test func anOpenAsksBelowAMainDomainWithNoIcon() async throws {
        let fixture = try Fixture(["shop.example": .noIcon, "k7f3.mail.shop.example": .noIcon])
        defer { fixture.remove() }
        try fixture.add("m1", from: "news@k7f3.mail.shop.example")
        try await lookUp(fixture)
        let before = [Self.icon("shop.example"), Self.favicon("shop.example")]
        #expect(fixture.asked == before)

        fixture.icons.opened(try fixture.store.recordOpenedDomains(messageIDs: ["m1"], at: Fixture.start) { _ in false })
        try await wait("the walk to end") { fixture.isIdle }
        #expect(fixture.asked == before + [
            Self.icon("k7f3.mail.shop.example"), Self.favicon("k7f3.mail.shop.example"), Self.icon("mail.shop.example"),
        ])
    }

    /// The main domain gave its icon before the open, which then asks nobody.
    @Test func anOpenAsksNothingOnceTheMainDomainHasAnIcon() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.add("m1", from: "news@mail.shop.example")
        try await lookUp(fixture)
        fixture.icons.opened(try fixture.store.recordOpenedDomains(messageIDs: ["m1"], at: Fixture.start) { _ in false })
        try await wait("the walk to end") { fixture.isIdle }
        #expect(fixture.asked == [Self.icon("shop.example")])
    }
}
