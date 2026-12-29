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
@Suite(.timeLimit(.minutes(10)))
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
        /// How often the network's state has been asked for, and how many of those get an answer. The rest wait.
        let onlineChecks = Mutex((made: 0, answered: Int.max))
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
                isOnline: { [self] in
                    let number = onlineChecks.withLock { checks in
                        checks.made += 1
                        return checks.made
                    }
                    while onlineChecks.withLock({ $0.answered < number }) {
                        await RecordingSites.hold(for: .milliseconds(5))
                    }
                    return online.withLock { $0 }
                }, now: { [self] in clock.withLock { $0 } })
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
        let isHeld = Mutex(false)
        let logos: Set<String>
        let fails: Bool

        init(logos: Set<String> = [], fails: Bool = false) {
            self.logos = logos
            self.fails = fails
        }

        func logoURL(for mainDomain: String) async throws -> URL? {
            asked.withLock { $0.append(mainDomain) }
            while isHeld.withLock({ $0 }) { await RecordingSites.hold(for: .milliseconds(5)) }
            if fails { throw URLError(.timedOut) }
            return logos.contains(mainDomain) ? URL(string: "https://files.example.com/logo.svg") : nil
        }
    }

    /// Reads the inbox and waits until every lookup it led to has ended.
    private func lookUp(_ fixture: Fixture, with icons: DomainIcons? = nil) async throws {
        let icons: DomainIcons = icons ?? fixture.icons
        icons.inboxChanged()
        try await wait("the lookups to end", seen: { "Asked \(fixture.asked)" }) { Fixture.isIdle(icons) }
    }

    /// Until every lookup of `icons` has ended, then long enough for one that shouldn't happen to have started, and until that
    /// has ended too.
    private func settle(_ icons: DomainIcons) async throws {
        try await wait("the lookups to end") { Fixture.isIdle(icons) }
        try await pause()
        try await wait("the lookups to end") { Fixture.isIdle(icons) }
    }

    /// Long enough for a request that shouldn't happen to have happened, while others are held on purpose.
    private func pause() async throws { try await Task.sleep(for: .milliseconds(200)) }

    nonisolated private static func icon(_ host: String) -> String { "https://\(host)/apple-touch-icon.png" }
    nonisolated private static func favicon(_ host: String) -> String { "https://\(host)/favicon.ico" }
    /// Asked for once neither path gave an icon (decision 0161).
    nonisolated private static func page(_ host: String) -> String { "https://\(host)/" }

    // MARK: Who is asked

    /// Mail from a subdomain made for one recipient, never opened. Whatever the main domain answers, nothing below it is
    /// asked, and nothing is recorded as opened.
    @Test(arguments: [
        (Site.icon, [icon("shop.example")]),
        (.noIcon, [icon("shop.example"), favicon("shop.example"), page("shop.example")]),
        (.fails(.cannotFindHost), [icon("shop.example")]),
        (.fails(.timedOut), [icon("shop.example")]),
        (.redirects("https://www.shop.example/icon.png"), [icon("shop.example"), "https://www.shop.example/icon.png"]),
        (.redirects("https://elsewhere.example/icon.png"), [icon("shop.example"), favicon("shop.example"), page("shop.example")]),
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

    /// A service hands out names under a suffix in the Public Suffix List's private section, so a sender can have one for each
    /// recipient for nothing. None is asked before an open, and each is after it. A two-part suffix of a country is no such
    /// suffix: a company's domain under it is asked at once.
    @Test func aNameUnderAPrivateSuffixIsAskedOnlyAfterAnOpen() async throws {
        let fixture = try Fixture(["shop.co.uk": .noIcon])
        defer { fixture.remove() }
        let records = Records(), icons = fixture.make(records: records)
        icons.isActive = true
        let free = ["k7f3.github.io", "k7f3.dedyn.io", "k7f3.eu.org", "k7f3.duckdns.org"]
        for (number, name) in free.enumerated() { try fixture.add("free\(number)", from: "news@mail.\(name)") }
        try fixture.add("company", from: "news@mail.shop.co.uk")
        try await lookUp(fixture, with: icons)
        let before = [Self.icon("shop.co.uk"), Self.favicon("shop.co.uk"), Self.page("shop.co.uk")]
        #expect(fixture.asked == before)
        #expect(records.asked.withLock { $0 } == ["shop.co.uk"])

        let ids = free.indices.map { "free\($0)" } + ["company"]
        icons.opened(try fixture.store.recordOpenedDomains(messageIDs: ids, at: Fixture.start) { _ in false })
        try await wait("the walks to end", seen: { "Asked \(fixture.asked)" }) { Fixture.isIdle(icons) }
        #expect(Set(fixture.asked.dropFirst(3)) == Set(free.map(Self.icon) + [Self.icon("mail.shop.co.uk")]))
        #expect(records.asked.withLock { $0.sorted() } == (free + ["shop.co.uk"]).sorted())
    }

    // MARK: A list that is out of date

    /// What can happen to mail between the reading of the inbox and its company's turn.
    enum Change: CaseIterable, Sendable { case newerFailed, spam, trashed, archived, failed, own, noOwnAddresses }

    private func make(_ change: Change, to id: String, from address: String, in fixture: Fixture) throws {
        switch change {
        case .newerFailed: try fixture.add("newer", thread: id, from: address, minutes: 1, verdict: .notPass)
        case .spam: try fixture.add(id, from: address, labels: [Label.inboxID, Label.spamID])
        case .trashed: try fixture.add(id, from: address, labels: [Label.inboxID, Label.trashID])
        case .archived: try fixture.add(id, from: address, labels: [])
        case .failed: try fixture.add(id, from: address, verdict: .notPass)
        case .own:
            try fixture.store.replaceSendAs([
                Fixture.own, SendAsAddress(address: address, verificationStatus: SendAsAddress.acceptedStatus),
            ])
        case .noOwnAddresses: try fixture.store.replaceSendAs([])
        }
        if change == .spam || change == .trashed {
            // The thread stays in the inbox for its other message.
            try fixture.add("other", thread: id, from: "ada@example.com", minutes: -1, verdict: .unknown)
        }
    }

    /// Three companies are held and a fourth waits, whose mail stops counting. It isn't asked, whether the app stays in use
    /// and nothing says the inbox changed, or leaves use, syncs and comes back.
    @Test(arguments: Change.allCases, [false, true])
    func aCompanyWhoseMailNoLongerCountsAtItsTurnIsNotAsked(change: Change, leavesUse: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        for number in 0..<3 { try fixture.add("m\(number)", from: "news@company\(number).example", minutes: 10) }
        try fixture.add("m3", from: "news@waiting.example")
        fixture.held.withLock { $0 = nil }
        fixture.icons.inboxChanged()
        try await wait("three requests") { fixture.asked.count == 3 }

        if leavesUse { fixture.icons.isActive = false }
        try make(change, to: "m3", from: "news@waiting.example", in: fixture)
        if leavesUse {
            fixture.icons.inboxChanged()
            fixture.icons.isActive = true
        }
        fixture.held.withLock { $0 = [] }
        try await wait("the lookups to end") { fixture.isIdle }
        #expect(!fixture.asked.contains(Self.icon("waiting.example")))
        #expect(try fixture.count("inboxLookup") == 3, "It was noted as asked")
    }

    /// Its turn has come and it waits to hear whether the phone is online.
    @Test(arguments: Change.allCases)
    func aCompanyWhoseMailStopsCountingAsItsLookupStartsIsNotAsked(change: Change) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.add("m", from: "news@shop.example")
        try await startLookup(fixture)
        try make(change, to: "m", from: "news@shop.example", in: fixture)
        fixture.onlineChecks.withLock { $0.answered = .max }
        try await wait("the lookup to end") { fixture.isIdle }
        #expect(fixture.asked.isEmpty)
    }

    /// Starts the lookup of the one company in the inbox and leaves it waiting to hear whether the phone is online.
    private func startLookup(_ fixture: Fixture) async throws {
        // One check for the reading of the inbox, one for the lookup.
        fixture.onlineChecks.withLock { $0.answered = 1 }
        fixture.icons.inboxChanged()
        try await wait("the lookup to start") { fixture.onlineChecks.withLock { $0.made } == 2 }
    }

    /// Where a lookup makes a request some time after its first question.
    enum Step: CaseIterable, Sendable { case logoFile, icon, secondPath, redirect }

    /// The mail is archived while a lookup waits for an answer: no further request is made. If it was opened first, the
    /// lookup goes on, since the open allows more than that.
    @Test(arguments: Step.allCases, [false, true])
    func mailArchivedDuringALookupEndsItUnlessItWasOpened(step: Step, isOpened: Bool) async throws {
        let first = Self.icon("shop.example"), logo = "https://files.example.com/logo.svg"
        let site: Site = switch step {
        case .secondPath: .noIcon
        case .redirect: .redirects("https://www.shop.example/icon.png")
        case .logoFile, .icon: .icon
        }
        let fixture = try Fixture(["shop.example": site, "files.example.com": step == .icon ? .noIcon : .logo])
        defer { fixture.remove() }
        let hasLogo = step == .logoFile || step == .icon
        let records = Records(logos: hasLogo ? ["shop.example"] : []), icons = fixture.make(records: records)
        icons.isActive = true
        try fixture.add("m", from: "news@mail.shop.example")
        records.isHeld.withLock { $0 = step == .logoFile }
        fixture.held.withLock { $0 = nil }
        icons.inboxChanged()
        let (before, after): ([String], [String]) = switch step {
        case .logoFile: ([], [logo])
        case .icon: ([logo], [first])
        case .secondPath: ([first], [Self.favicon("shop.example"), Self.page("shop.example")])
        case .redirect: ([first], ["https://www.shop.example/icon.png"])
        }
        try await wait("the lookup's first question") {
            records.asked.withLock { $0.count } == 1 && fixture.asked == before
        }

        if isOpened { try fixture.store.recordOpenedDomains(messageIDs: ["m"], at: Fixture.start) { _ in false } }
        try fixture.add("m", from: "news@mail.shop.example", labels: [])
        records.isHeld.withLock { $0 = false }
        fixture.held.withLock { $0 = [] }
        try await wait("the lookup to end") { Fixture.isIdle(icons) }
        #expect(fixture.asked == before + (isOpened ? after : []))
    }

    /// A newer message of the same company takes the place of the one that led to a lookup, before that lookup's first
    /// request. The next reading names the newer one, and the company is asked.
    @Test func aNewerMessageOfTheCompanyTakesTheLookupOver() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.add("m1", thread: "t", from: "news@shop.example")
        try await startLookup(fixture)
        try fixture.add("m2", thread: "t", from: "news@shop.example", minutes: 1)
        fixture.icons.inboxChanged()
        fixture.onlineChecks.withLock { $0.answered = .max }
        try await wait("the lookups to end") { fixture.isIdle }
        #expect(fixture.asked == [Self.icon("shop.example")])
    }

    /// Mail that came while the app was away goes before the companies that were waiting.
    @Test func backInUseTheNewestMailGoesFirst() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        for number in 0..<6 { try fixture.add("m\(number)", from: "news@company\(number).example", minutes: -Double(number)) }
        fixture.held.withLock { $0 = nil }
        fixture.icons.inboxChanged()
        try await wait("three requests") { fixture.asked.count == 3 }
        fixture.icons.isActive = false
        fixture.held.withLock { $0 = [] }
        try await wait("the lookups to end") { fixture.isIdle }

        try fixture.add("new", from: "news@newest.example", minutes: 5)
        fixture.held.withLock { $0 = nil }
        fixture.icons.inboxChanged()
        fixture.icons.isActive = true
        try await wait("three more requests") { fixture.asked.count == 6 }
        #expect(Set(fixture.asked.suffix(3)) == Set(["newest.example", "company3.example", "company4.example"].map(Self.icon)))
        fixture.held.withLock { $0 = [] }
        try await wait("the lookups to end") { fixture.isIdle }
    }

    /// The app leaves use after a lookup's turn came and before its first request. The company is asked once the app is back,
    /// with no sync between.
    @Test func leavingTheAppBeforeTheFirstRequestPutsItOff() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.add("m", from: "news@shop.example")
        try await startLookup(fixture)
        fixture.icons.isActive = false
        fixture.onlineChecks.withLock { $0.answered = .max }
        try await wait("the lookup to end") { fixture.isIdle }
        #expect(fixture.asked.isEmpty)
        #expect(try fixture.count("inboxLookup") == 0)

        fixture.icons.isActive = true
        try await wait("the request") { fixture.asked == [Self.icon("shop.example")] && fixture.isIdle }
    }

    // MARK: Once

    /// An answer holds across a relaunch: an icon for good, and "no icon" for 30 days (`LookupAgainTests`).
    @Test(arguments: [(Site.icon, 365), (.noIcon, 29.9)])
    func aMainDomainThatAnsweredIsNotAskedAgain(site: Site, days: Double) async throws {
        let fixture = try Fixture(["shop.example": site])
        defer { fixture.remove() }
        try fixture.add("m1", from: "news@mail.shop.example")
        try await lookUp(fixture)
        let asked = fixture.asked
        #expect(!asked.isEmpty)

        try fixture.add("m2", from: "news@other.shop.example", minutes: 5)
        try await lookUp(fixture)
        fixture.pass(hours: 24 * days)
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
        try await settle(relaunched)
        #expect(fixture.asked.count == 1, "Asked again with no sync")
        fixture.hosts.withLock { $0 = [:] }
        try await lookUp(fixture, with: relaunched)
        #expect(fixture.asked == [Self.icon("shop.example"), Self.icon("shop.example")])
        #expect(await relaunched.icon(for: "mail.shop.example") != nil)
    }

    /// A host that never answers is asked on three days, whatever is relaunched or synced after that. Each open then asks as
    /// it always has, once a day, and gives the inbox no more tries.
    @Test(arguments: [URLError.Code.timedOut, .secureConnectionFailed, .cannotFindHost])
    func aMainDomainThatNeverAnswersIsAskedThreeTimesThenWaitsForAnOpen(code: URLError.Code) async throws {
        let fixture = try Fixture(["shop.example": .fails(code)])
        defer { fixture.remove() }
        try fixture.add("m1", from: "news@shop.example")
        for day in 1...6 {
            let launch = fixture.make()
            launch.isActive = true
            try await lookUp(fixture, with: launch)
            try await lookUp(fixture, with: launch)
            #expect(fixture.asked.count == min(day, 3), "Day \(day)")
            fixture.pass(hours: 24)
        }
        try fixture.add("m2", from: "news@other.shop.example", minutes: 5)
        try await lookUp(fixture)
        #expect(fixture.asked.count == 3, "Newer mail asked again")

        for opens in 1...4 {
            fixture.icons.opened(
                try fixture.store.recordOpenedDomains(messageIDs: ["m1"], at: Fixture.start) { _ in false })
            try await wait("the walk to end") { fixture.isIdle }
            #expect(fixture.asked.count == 3 + opens)
            try await lookUp(fixture)
            fixture.pass(hours: 24)
        }
        try await lookUp(fixture)
        #expect(fixture.asked == Array(repeating: Self.icon("shop.example"), count: 7))
    }

    /// A logo that can't be reached, at a company that gives its icon that day. With a picture, it isn't asked again (decision
    /// 0174), but by an open.
    @Test func aLogoThatDoesNotAnswerIsNotLookedUpAgainBesideAnIcon() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.add("m1", from: "news@shop.example")
        let records = Records(fails: true), icons = fixture.make(records: records)
        icons.isActive = true
        for _ in 1...6 {
            try await lookUp(fixture, with: icons)
            fixture.pass(hours: 24)
        }
        #expect(records.asked.withLock { $0.count } == 1)
        #expect(fixture.asked == [Self.icon("shop.example")])
        icons.opened(try fixture.store.recordOpenedDomains(messageIDs: ["m1"], at: Fixture.start) { _ in false })
        try await wait("the walk to end") { Fixture.isIdle(icons) }
        #expect(records.asked.withLock { $0.count } == 2)
    }

    @Test func offlineNothingIsAskedOrNoted() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.add("m1", from: "news@shop.example")
        fixture.online.withLock { $0 = false }
        try await lookUp(fixture)
        #expect(fixture.asked.isEmpty)
        #expect(try fixture.count("iconHost") == 0 && fixture.count("inboxLookup") == 0)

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
        try await pause()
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
        try await pause()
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
        try await settle(icons)
        #expect(fixture.asked.isEmpty)

        // What the sync owed starts with the app in use, and what waits stops with it.
        fixture.held.withLock { $0 = nil }
        icons.isActive = true
        try await wait("three requests") { fixture.asked.count == 3 }
        icons.isActive = false
        fixture.held.withLock { $0 = [] }
        try await settle(icons)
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

        let lookups = try fixture.icons.lookupsUnderWay()
        // In `MailModel.eraseAll`'s order.
        fixture.icons.cancelRequests()
        try fixture.store.eraseAll()
        try await fixture.icons.removeAll()
        fixture.held.withLock { $0 = [] }
        try await waitForEnd(of: lookups)
        fixture.icons.inboxChanged()
        try await settle(fixture.icons)
        #expect(fixture.asked.count == 3)
        #expect(fixture.files.isEmpty)
        #expect(try fixture.count("iconHost") == 0 && fixture.count("companyLogo") == 0)
        #expect(try fixture.count("inboxLookup") == 0)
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
        let lookups = try fixture.icons.lookupsUnderWay()
        fixture.icons.cancelRequests()
        fixture.held.withLock { $0 = [] }
        try await waitForEnd(of: lookups)
        try await settle(fixture.icons)
        #expect(fixture.asked.count == 3)
    }

    /// Sign-out has cancelled the lookups and waits, with the mail still stored. Whatever says the inbox changed, comes back
    /// into use or is opened in that time asks nobody, however long it takes. The next account's mail is looked up.
    @Test func nothingStartsUntilTheSignOutEnds() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        for number in 0..<5 { try fixture.add("m\(number)", from: "news@company\(number).example") }
        fixture.icons.cancelRequests()
        for _ in 0..<3 {
            fixture.icons.inboxChanged()
            fixture.icons.isActive = false
            fixture.icons.isActive = true
            fixture.icons.opened(
                try fixture.store.recordOpenedDomains(messageIDs: ["m0"], at: Fixture.start) { _ in false })
            try await settle(fixture.icons)
        }
        #expect(fixture.asked.isEmpty)

        try fixture.store.eraseAll()
        try await fixture.icons.removeAll()
        try await wait("what was owed to end") { fixture.isIdle }
        #expect(fixture.asked.isEmpty)
        #expect(try fixture.count("inboxLookup") == 0)
        try fixture.store.replaceSendAs([Fixture.own])
        try fixture.add("next", from: "news@shop.example")
        try await lookUp(fixture)
        #expect(fixture.asked == [Self.icon("shop.example")])
    }

    /// A lookup had started and made no request yet. Sign-out ends it too.
    @Test func signOutEndsALookupThatHasAskedNothingYet() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.add("m", from: "news@shop.example")
        try await startLookup(fixture)
        let lookups = try fixture.icons.lookupsUnderWay()
        fixture.icons.cancelRequests()
        fixture.onlineChecks.withLock { $0.answered = .max }
        try await waitForEnd(of: lookups)
        try await settle(fixture.icons)
        #expect(fixture.asked.isEmpty)
        #expect(try fixture.count("inboxLookup") == 0)
    }

    // MARK: After an open

    /// The main domain gave no icon before the open. The open asks only below it, from the sender's domain upward.
    @Test func anOpenAsksBelowAMainDomainWithNoIcon() async throws {
        let fixture = try Fixture(["shop.example": .noIcon, "k7f3.mail.shop.example": .noIcon])
        defer { fixture.remove() }
        try fixture.add("m1", from: "news@k7f3.mail.shop.example")
        try await lookUp(fixture)
        let before = [Self.icon("shop.example"), Self.favicon("shop.example"), Self.page("shop.example")]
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
