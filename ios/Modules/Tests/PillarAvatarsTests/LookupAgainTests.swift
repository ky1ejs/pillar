import Foundation
import GRDB
@testable import PillarStore
import PillarSync
import Synchronization
import Testing
@testable import PillarAvatars

/// Decision 0174: a company that gave no picture is looked up again 30 days later while its verified mail is in the inbox, and
/// once with the update. The sites and DNS are made up, and every request is written down with its day.
@MainActor
@Suite(.timeLimit(.minutes(10)))
struct LookupAgainTests {
    private typealias Reply = RecordingSites.Reply

    private nonisolated static let start = Date(timeIntervalSince1970: 1_797_000_000)
    /// What a whole lookup of `shop.example` asks for, in order. DNS is asked for the record of its logo first.
    private nonisolated static let record = "record", logo = "https://files.example.com/logo.svg"
    private nonisolated static let touchIcon = "https://shop.example/apple-touch-icon.png"
    private nonisolated static let favicon = "https://shop.example/favicon.ico"
    private nonisolated static let page = "https://shop.example/", icon = "https://shop.example/i.png"
    private nonisolated static let all = [record, logo, touchIcon, favicon, page, icon]

    private nonisolated static func paths(_ host: String) -> [String] {
        ["https://\(host)/apple-touch-icon.png", "https://\(host)/favicon.ico"]
    }

    /// An account with mail from `news.shop.example`, never opened, and the app in use. The company names a logo and an icon,
    /// and every file it names is missing, so it answers all it is asked and gives no picture.
    @MainActor
    private final class Fixture {
        let store: MailStore
        private let folder = FileManager.default.temporaryDirectory.appending(path: "LookupAgainTests-\(UUID().uuidString)")
        /// Whether the phone has a connection.
        let isOnline = Mutex(true)
        /// The clock that times how long the app is away.
        private let awayClock = Mutex(ContinuousClock.now)
        private let clock = Mutex(start), log = Mutex<[(day: Int, asked: String)]>([])
        private let answers: Mutex<[String: @Sendable () async throws -> Reply]>
        private(set) var icons: DomainIcons!

        private struct Records: CompanyLogoRecords {
            let answer: @Sendable (String) async throws -> URL?
            func logoURL(for mainDomain: String) async throws -> URL? { try await answer(mainDomain) }
        }

        init(store: MailStore? = nil, sender: String = "news.shop.example") throws {
            self.store = try store ?? .inMemory()
            answers = Mutex([page: { .page("<link rel=icon href=/i.png>") }])
            try self.store.replaceSendAs([SendAsAddress(address: "sam@own.example", isPrimary: true, isDefault: true)])
            try add(sender)
            relaunch()
        }

        func relaunch() {
            let sites = RecordingSites { [self] url in try await reply(url.absoluteString) }
            icons = DomainIcons(
                store: store, fetcher: DomainIconFetcher(transport: sites, trackers: TrackerHosts([])),
                logoRecords: Records { [self] domain in
                    // Each company's record names the same file, unless the lookup of the record fails.
                    _ = try await reply(domain == "shop.example" ? record : "record of \(domain)")
                    return URL(string: logo)
                },
                folder: folder.appending(path: "DomainIcons", directoryHint: .isDirectory),
                instant: { [self] in awayClock.withLock { $0 } },
                isOnline: { [self] in isOnline.withLock { $0 } },
                now: { [self] in clock.withLock { $0 } })
            icons.isActive = true
        }

        private nonisolated func reply(_ asked: String) async throws -> Reply {
            let seconds = clock.withLock { $0.timeIntervalSince(start) }
            log.withLock { $0.append((Int(seconds / 86_400), asked)) }
            return try await answers.withLock { $0[asked] }?() ?? .missing
        }

        func answer(_ asked: String, _ answer: @escaping @Sendable () async throws -> Reply) {
            answers.withLock { $0[asked] = answer }
        }

        func fail(_ asked: [String], _ code: URLError.Code = .timedOut) {
            for asked in asked { answer(asked) { throw URLError(code) } }
        }

        func add(_ domain: String, labels: Set<String> = [Label.inboxID]) throws {
            try store.apply(SyncBatch(messages: [Message(
                id: domain, threadID: domain, internalDate: start, labelIDs: labels, snippet: "",
                headers: MessageHeaders(subject: "Sale", from: EmailAddress(address: "news@\(domain)")), dmarcVerdict: .pass)]))
        }

        /// Everything asked for since `forget()`, in order.
        var asked: [String] { log.withLock { $0.map(\.asked) } }
        /// The days on which `asked` was, from 0.
        func days(_ asked: String) -> [Int] { log.withLock { $0.filter { $0.asked == asked }.map(\.day) } }
        func forget() { log.withLock { $0 = [] } }

        func passInUse(_ duration: Duration) { awayClock.withLock { $0 += duration } }
        func pass(days: Double) { clock.withLock { $0 += days * 86_400 } }

        /// Syncs twice a day for `days` days from now, each time with the app launched again. With `interval`, mail is opened
        /// before the first sync of each day that many days after the last, not on the first day.
        func sync(days: Int, openingEvery interval: Int? = nil) async throws {
            for half in 0..<2 * days {
                relaunch()
                if let interval, half > 0, half.isMultiple(of: 2 * interval) { try await open() }
                try await sync()
                pass(days: 0.5)
            }
        }

        /// A sync, and the lookups it leads to.
        func sync() async throws {
            icons.inboxChanged()
            try await end()
        }

        func startWalk(from domain: String) throws {
            icons.opened(try store.recordOpenedDomains(messageIDs: [domain], at: clock.withLock { $0 }) { _ in false })
        }

        func open(_ domain: String = "news.shop.example") async throws {
            try startWalk(from: domain)
            try await end()
        }

        func end() async throws {
            try await wait("the lookups to end", seen: { "Asked \(asked)" }) {
                (try? icons.lookupsUnderWay().isEmpty) == true
            }
        }

        /// What each table keeps, but for the times.
        var kept: [String] {
            get throws {
                try store.reader.read { db in
                    try String.fetchAll(db, sql: """
                        SELECT 'logo ' || domain || ' ' || ifnull(hasLogo, '-') FROM companyLogo
                        UNION ALL SELECT 'icon ' || host || ' ' || ifnull(result, '-') FROM iconHost
                        UNION ALL SELECT 'page ' || domain || ' ' || ifnull(result, '-') FROM homePage ORDER BY 1
                        """)
                }
            }
        }

        /// Puts `icon` where an earlier version kept that of `host`.
        func keep(_ icon: Data, of host: String = "shop.example") async throws {
            let file = try #require(URL(string: "https://\(host)"))
            try await icons.cache.store(icon, mimeType: "image/png", at: file, generation: icons.cache.generation)
        }

        func remove() { try? FileManager.default.removeItem(at: folder) }
    }

    private nonisolated static let none = ["icon shop.example noIcon", "logo shop.example 0", "page shop.example noIcon"]

    // MARK: Again after 30 days

    /// A company that answers everything and has nothing gets the same requests again after 30 days, and none between.
    @Test func aCompanyWithNoPictureIsAskedForAllOfItAgainEvery30Days() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        for round in 1...3 {
            try await fixture.sync()
            #expect(fixture.asked == Self.all, "Round \(round)")
            fixture.pass(days: 29.99)
            try await fixture.sync()
            #expect(fixture.asked == Self.all, "Asked within 30 days, in round \(round)")
            fixture.pass(days: 0.01)
            fixture.forget()
            #expect(try fixture.kept == Self.none)
        }
        try await fixture.sync(days: 91)
        for asked in Self.all { #expect(fixture.days(asked) == [90, 120, 150, 180], "\(asked)") }
    }

    /// Whichever of its pictures a company gave, it isn't asked again, also for a logo that couldn't be looked up. Then the page
    /// waited for that, and so its icon came on the third day.
    @Test(arguments: [logo, touchIcon, favicon, icon], [false, true])
    func aCompanyThatGaveAPictureIsNotAskedAgain(source: String, logoFails: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let logoFails = logoFails && source != Self.logo
        if logoFails { fixture.fail([Self.record]) }
        fixture.answer(source) { .image(source == Self.logo ? TestLogo.square : TestIcon.png(64, 64)) }
        try await fixture.sync(days: 10)
        #expect(fixture.asked.last == source)
        #expect(fixture.days(source) == [logoFails && source == Self.icon ? 2 : 0])
        fixture.forget()
        try await fixture.sync(days: 90)
        #expect(fixture.asked.isEmpty)
    }

    /// A picture that is there on day 30 shows from then on, and is the last thing asked for.
    @Test(arguments: [logo, touchIcon, favicon, icon])
    func aPictureThatIsThereNowShows(source: String) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try await fixture.sync(days: 30)
        fixture.forget()
        fixture.answer(source) { .image(source == Self.logo ? TestLogo.square : TestIcon.png(64, 64)) }
        let version = fixture.icons.version
        try await fixture.sync()
        #expect(fixture.asked == Array(Self.all.prefix { $0 != source }) + [source])
        #expect(fixture.icons.version == version + 1, "The rows on screen aren't told")
        let hasLogo = await fixture.icons.logo(for: "news.shop.example") != nil
        let hasIcon = await fixture.icons.icon(for: "news.shop.example") != nil
        #expect(source == Self.logo ? hasLogo : hasIcon)
        fixture.forget()
        try await fixture.sync(days: 90)
        #expect(fixture.asked.isEmpty)
    }

    /// No mail in the inbox, no request.
    @Test func aCompanyWithNoMailInTheInboxIsNotAskedAgain() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try await fixture.sync(days: 1)
        fixture.forget()
        try fixture.add("news.shop.example", labels: [])
        try await fixture.sync(days: 60)
        #expect(fixture.asked.isEmpty)
        try fixture.add("news.shop.example")
        try await fixture.sync()
        #expect(fixture.asked == Self.all)
    }

    /// Only opens have asked so far. The 30 days count from what they asked. An open itself asks for nothing again.
    @Test func whatAnOpenAskedCountsToo() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try await fixture.open()
        let first = Self.all + Self.paths("news.shop.example")
        #expect(fixture.asked == first)
        fixture.pass(days: 29.9)
        try await fixture.sync()
        #expect(fixture.asked == first)
        fixture.pass(days: 0.1)
        try await fixture.open()
        #expect(fixture.asked == first, "An open asked again")
        fixture.forget()
        try await fixture.sync()
        #expect(fixture.asked == Self.all)
    }

    /// Eleven companies are due on the same day. Three at once is still the most: with those held and let go one at a time, the
    /// next starts only in the place of one that ended.
    @Test func manyThatAreDueAtOnceAreAskedThreeAtATime() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        // How many requests have started, and how many of them may end.
        let started = Mutex(0), letGo = Mutex(0)
        for number in 0..<10 { try fixture.add("firm\(number).example") }
        try await fixture.sync(days: 30)
        fixture.forget()
        let hosts = ["shop.example"] + (0..<10).map { "firm\($0).example" }
        for host in hosts {
            fixture.answer(Self.paths(host)[0]) {
                let turn = started.withLock { $0 += 1; return $0 }
                while letGo.withLock({ $0 < turn }) { await RecordingSites.hold(for: .milliseconds(5)) }
                return .missing
            }
        }
        fixture.icons.inboxChanged()
        for ended in 0...hosts.count - 3 {
            try await wait("three requests with \(ended) ended") { started.withLock { $0 } >= ended + 3 }
            #expect(try fixture.icons.lookupsUnderWay().count == 3)
            letGo.withLock { $0 += 1 }
        }
        letGo.withLock { $0 = hosts.count }
        try await fixture.end()
        for host in hosts { #expect(fixture.days(Self.paths(host)[0]) == [30]) }
    }

    // MARK: How often

    /// What always fails, the days of the first round on which each thing is then asked for, and what an open asks for again.
    struct Year: Sendable {
        var fails: [String] = []
        let first: [String: [Int]], opens: Set<String>
    }

    private nonisolated static let three = [0, 1, 2]
    private nonisolated static let years = [
        Year(first: [record: [0], logo: [0], touchIcon: [0], favicon: [0], page: [0], icon: [0]], opens: []),
        // The page waits for the logo until the third day (decision 0161).
        Year(fails: [record], first: [record: three, touchIcon: [0], favicon: [0], page: [2], icon: [2]], opens: [record]),
        Year(fails: [logo], first: [record: three, logo: three, touchIcon: [0], favicon: [0], page: [2], icon: [2]],
             opens: [record, logo]),
        Year(fails: [touchIcon], first: [record: [0], logo: [0], touchIcon: three], opens: [touchIcon]),
        Year(fails: [favicon], first: [record: [0], logo: [0], touchIcon: three, favicon: three], opens: [touchIcon, favicon]),
        Year(fails: [page], first: [record: [0], logo: [0], touchIcon: [0], favicon: [0], page: three], opens: [page]),
        // The third such day settles the page as naming no icon (decision 0161).
        Year(fails: [icon], first: [record: [0], logo: [0], touchIcon: [0], favicon: [0], page: three, icon: three], opens: []),
        Year(fails: [record, touchIcon], first: [record: three, touchIcon: three], opens: [record, touchIcon]),
    ]

    /// The first round has at most three days, and each later one is a single day, 30 after the last lookup, which asks for all
    /// that can be asked. Whatever fails, and however often mail is opened, no round is put off or added.
    @Test(arguments: years, [nil, 7, 20])
    func eachLaterRoundIsOneDay(year: Year, openedEvery interval: Int?) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        fixture.fail(year.fails)
        try await fixture.sync(days: 365, openingEvery: interval)
        let later = Array(stride(from: year.fails.isEmpty ? 30 : 32, to: 365, by: 30))
        #expect(later.count == 12)
        let opens = interval.map { Array(stride(from: $0, to: 365, by: $0)) } ?? []
        for asked in Self.all {
            let rounds = year.first[asked].map { $0 + later } ?? []
            #expect(fixture.days(asked) == Set(rounds + (year.opens.contains(asked) ? opens : [])).sorted(), "\(asked)")
        }
    }

    /// One question never gets an answer, and mail is opened every 20 days. A picture that is there from day 40 is found by the
    /// round after that, and is the last thing asked for.
    @Test(arguments: [(record, touchIcon), (record, icon), (touchIcon, logo), (favicon, logo), (page, logo), (page, favicon)], [nil, 20])
    func aQuestionWithoutAnAnswerDoesNotHideAPicture(steps: (fails: String, source: String), openedEvery: Int?) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        fixture.fail([steps.fails])
        try await fixture.sync(days: 40, openingEvery: openedEvery)
        fixture.answer(steps.source) { .image(steps.source == Self.logo ? TestLogo.square : TestIcon.png(64, 64)) }
        try await fixture.sync(days: 23, openingEvery: openedEvery)
        #expect(fixture.days(steps.source).last == 62)
        let hasLogo = await fixture.icons.logo(for: "news.shop.example") != nil
        let hasIcon = await fixture.icons.icon(for: "news.shop.example") != nil
        #expect(steps.source == Self.logo ? hasLogo : hasIcon)
        fixture.forget()
        try await fixture.sync(days: 90)
        #expect(fixture.asked.isEmpty)
    }

    /// Its site can't be reached, nor DNS for its logo.
    @Test(arguments: [URLError.Code.timedOut, .cannotFindHost])
    func aCompanyThatNeverAnswersIsAskedOnThreeDaysAndThenOnOneInEachRound(code: URLError.Code) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        fixture.fail([Self.record, Self.touchIcon], code)
        try await fixture.sync(days: 90)
        let days = [0, 1, 2, 32, 62]
        #expect(fixture.days(Self.record) == days && fixture.days(Self.touchIcon) == days)
        #expect(fixture.asked.count == 2 * days.count)
    }

    /// The icon comes in a round in which the logo's lookup fails. With a picture, the company isn't asked again, whether the
    /// round is a later one or the update's.
    @Test(arguments: [record, logo], [false, true])
    func anIconEndsTheRoundThoughTheLogoFails(step: String, isTheUpdates: Bool) async throws {
        let fixture = try Fixture(store: isTheUpdates ? try await storeFromMain(State.usedUp.rows) : nil)
        defer { fixture.remove() }
        if !isTheUpdates { try await fixture.sync(days: 30) }
        fixture.forget()
        fixture.fail([step])
        fixture.answer(Self.touchIcon) { .image(TestIcon.png(64, 64)) }
        try await fixture.sync(days: 90)
        #expect(fixture.asked == Self.all.prefix { $0 != step } + [step, Self.touchIcon])
        #expect(await fixture.icons.icon(for: "news.shop.example") != nil)
    }

    /// The same, with mail opened on each day after. An open asks for the logo, though "none" was kept before, once a day until
    /// there is an answer. The logo is there after `days` days, and then nothing is asked in 60 more daily opens.
    @Test(arguments: [(record, 1), (logo, 1), (record, 31), (logo, 31)], [false, true])
    func anOpenAsksForALogoThatFailedBesideAnIcon(failure: (step: String, days: Int), isTheUpdates: Bool) async throws {
        let fixture = try Fixture(store: isTheUpdates ? try await storeFromMain(State.usedUp.rows) : nil)
        defer { fixture.remove() }
        if !isTheUpdates { try await fixture.sync(days: 30) }
        fixture.forget()
        fixture.fail([failure.step])
        fixture.answer(Self.touchIcon) { .image(TestIcon.png(64, 64)) }
        try await fixture.sync(days: failure.days, openingEvery: 1)
        let once = Self.all.prefix { $0 != failure.step } + [failure.step]
        #expect(fixture.asked == once + [Self.touchIcon] + Array(repeating: once, count: failure.days - 1).flatMap(\.self))
        fixture.forget()
        fixture.answer(Self.record) { .missing }
        fixture.answer(Self.logo) { .image(TestLogo.square) }
        try await fixture.sync(days: 61, openingEvery: 1)
        #expect(fixture.asked == [Self.record, Self.logo])
        #expect(await fixture.icons.logo(for: "news.shop.example") != nil)
    }

    /// DNS has no record any more, and the site can't be reached. On the third day that is the answer (decision 0155), so an open
    /// doesn't ask each day for good.
    @Test func anOpenAsksForAMissingRecordOnThreeDaysAtMost() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try await fixture.sync(days: 30, openingEvery: 1)
        fixture.answer(Self.record) { throw DomainIconFetcher.NoAnswer.notFound }
        fixture.fail([Self.touchIcon])
        try await fixture.sync()
        try await fixture.sync(days: 20, openingEvery: 1)
        #expect(fixture.days(Self.record) == [0, 30, 31, 32])
    }

    /// A round that is due while the phone has no connection waits for one, with its lookup unused.
    @Test func offlineIsNoLookup() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try await fixture.sync(days: 30)
        fixture.forget()
        fixture.isOnline.withLock { $0 = false }
        try await fixture.sync(days: 3)
        #expect(fixture.asked.isEmpty)
        fixture.isOnline.withLock { $0 = true }
        try await fixture.sync(days: 31)
        for asked in Self.all { #expect(fixture.days(asked) == [33, 63], "\(asked)") }
    }

    /// The phone's clock is set back 400 days and put right 5 days later: the round comes when it would have.
    @Test func aClockSetBackAddsNoRound() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try await fixture.sync(days: 10)
        fixture.forget()
        fixture.pass(days: -400)
        try await fixture.sync(days: 5)
        #expect(fixture.asked.isEmpty)
        fixture.pass(days: 400)
        try await fixture.sync(days: 50)
        #expect(fixture.days(Self.touchIcon) == [30, 60])
    }

    // MARK: While it is asked again

    /// A step that fails in a round, what is asked for that day, and what the update's round asks for the day after, when the
    /// step answers again.
    struct Failure: Sendable {
        let step: String, code: URLError.Code, first: [String], next: [String]
    }

    /// What was kept stays, and nothing on screen is told to change. The update's round asks the next day only for what wasn't
    /// answered. A later round is over.
    @Test(arguments: [
        Failure(step: record, code: .timedOut, first: [record, touchIcon, favicon, page, icon], next: [record, logo]),
        Failure(step: logo, code: .timedOut, first: all, next: [record, logo]),
        Failure(step: touchIcon, code: .timedOut, first: [record, logo, touchIcon], next: [touchIcon, favicon, page, icon]),
        Failure(step: touchIcon, code: .cannotFindHost, first: [record, logo, touchIcon], next: [touchIcon, favicon, page, icon]),
        Failure(step: favicon, code: .timedOut, first: [record, logo, touchIcon, favicon], next: [touchIcon, favicon, page, icon]),
        Failure(step: page, code: .timedOut, first: [record, logo, touchIcon, favicon, page], next: [page, icon]),
        Failure(step: icon, code: .timedOut, first: all, next: [page, icon]),
    ], [false, true])
    func aFailureKeepsTheEarlierAnswer(failure: Failure, isTheUpdates: Bool) async throws {
        let fixture = try Fixture(store: isTheUpdates ? try await storeFromMain(State.usedUp.rows) : nil)
        defer { fixture.remove() }
        if !isTheUpdates { try await fixture.sync(days: 30) }
        let version = fixture.icons.version
        fixture.forget()
        fixture.fail([failure.step], failure.code)
        try await fixture.sync()
        #expect(fixture.asked == failure.first)
        #expect(try fixture.kept == Self.none)
        #expect(fixture.icons.version == version)

        fixture.forget()
        fixture.answer(failure.step) { failure.step == Self.page ? .page("<link rel=icon href=/i.png>") : .missing }
        fixture.pass(days: 0.9)
        try await fixture.sync()
        #expect(fixture.asked.isEmpty, "Asked twice in a day")
        fixture.pass(days: 0.1)
        try await fixture.sync()
        #expect(fixture.asked == (isTheUpdates ? failure.next : []))
        #expect(try fixture.kept == Self.none)
        fixture.forget()
        // The update's round had its last lookup today, and a later one's was yesterday.
        try await fixture.sync(days: isTheUpdates ? 30 : 29)
        #expect(fixture.asked.isEmpty)
        try await fixture.sync(days: 1)
        #expect(fixture.asked == Self.all)
    }

    /// An icon from a host below shows for its sender, found after an open. It stays through a round that fails and one that is
    /// answered.
    @Test func whatShowsStaysUntilThereIsAPicture() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        fixture.answer(Self.paths("news.shop.example")[0]) { .image(TestIcon.png(48, 48)) }
        try await fixture.open()
        /// As a new launch reads it from disk.
        func width() async -> Int? {
            fixture.relaunch()
            return await fixture.icons.icon(for: "news.shop.example")?.width
        }
        #expect(await width() == 48)
        fixture.fail([Self.record, Self.touchIcon])
        try await fixture.sync(days: 40)
        // The first round for the inbox, since the open had asked for all of it.
        #expect(fixture.days(Self.touchIcon) == [0, 30, 31, 32])
        #expect(await width() == 48)
        for asked in [Self.record, Self.touchIcon] { fixture.answer(asked) { .missing } }
        try await fixture.sync(days: 30)
        #expect(fixture.days(Self.icon) == [0, 62])
        #expect(await width() == 48)
        #expect(await fixture.icons.logo(for: "news.shop.example") == nil)
        fixture.answer(Self.logo) { .image(TestLogo.square) }
        try await fixture.sync(days: 30)
        #expect(await fixture.icons.logo(for: "news.shop.example") != nil)
    }

    // MARK: Below the main domain

    /// The hosts below were asked after an open. A new round asks none of them, and their rows stay as they were.
    @Test func aNewRoundAsksNothingBelowTheMainDomain() async throws {
        let sender = "news.mail.shop.example", fixture = try Fixture(sender: sender)
        defer { fixture.remove() }
        try await fixture.open(sender)
        #expect(fixture.asked == Self.all + Self.paths(sender) + Self.paths("mail.shop.example"))
        func below() throws -> [Row] {
            try fixture.store.reader.read {
                try Row.fetchAll($0, sql: "SELECT * FROM iconHost WHERE host <> 'shop.example' ORDER BY host")
            }
        }
        let kept = try below()
        #expect(kept.count == 2)
        fixture.forget()
        try await fixture.sync(days: 91)
        #expect(Set(fixture.asked) == Set(Self.all))
        #expect(fixture.days(Self.touchIcon) == [30, 60, 90])
        // The sender's walk is settled, whatever is old above it.
        try await fixture.open(sender)
        #expect(Set(fixture.asked) == Set(Self.all))
        #expect(try below() == kept)
    }

    /// The main domain is being asked again as mail from another sender below it is opened. That walk waits for the request,
    /// and when it fails goes on below with the earlier answer, that same day.
    @Test(arguments: [record, touchIcon, page])
    func aWalkIsNotHeldUpByAMainDomainThatDoesNotAnswerAgain(step: String) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try await fixture.sync(days: 30)
        try fixture.add("mail.shop.example")
        fixture.forget()
        let (gate, release) = AsyncStream<Void>.makeStream()
        fixture.answer(step) {
            for await _ in gate { break }
            throw URLError(.timedOut)
        }
        fixture.icons.inboxChanged()
        try await wait("the request") { fixture.asked.last == step }
        let joins = fixture.icons.countJoins(), below = Self.paths("mail.shop.example")
        try fixture.startWalk(from: "mail.shop.example")
        try await wait("the walk to join it") { joins.count == 1 }
        #expect(!fixture.asked.contains(below[0]))
        release.finish()
        try await fixture.end()
        #expect(fixture.asked.filter { $0.contains("mail.shop.example") } == below)
        #expect(fixture.asked.count == Set(fixture.asked).count, "Asked twice: \(fixture.asked)")
    }

    /// The same where the main domain has an icon now: the walk takes it, and asks nothing below.
    @Test func aWalkTakesTheIconThatANewRoundFinds() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try await fixture.sync(days: 30)
        try fixture.add("mail.shop.example")
        let (gate, release) = AsyncStream<Void>.makeStream()
        fixture.forget()
        fixture.answer(Self.touchIcon) {
            for await _ in gate { break }
            return .image(TestIcon.png(64, 64))
        }
        fixture.icons.inboxChanged()
        try await wait("the request") { fixture.asked.last == Self.touchIcon }
        let joins = fixture.icons.countJoins()
        try fixture.startWalk(from: "mail.shop.example")
        try await wait("the walk to join it") { joins.count == 1 }
        release.finish()
        try await fixture.end()
        #expect(fixture.asked == [Self.record, Self.logo, Self.touchIcon])
        #expect(await fixture.icons.icon(for: "mail.shop.example") != nil)
    }

    // MARK: Once with the update

    /// A store as an earlier version leaves it, `newest` its newest migration, with everything asked an hour ago (`AGO`).
    private func storeFromMain(_ rows: String, newest: String = Schema.homePages) async throws -> MailStore {
        let folder = FileManager.default.temporaryDirectory.appending(path: "LookupAgainTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "Before.sqlite")
        let queue = try DatabaseQueue(path: url.path(percentEncoded: false))
        try Schema.migrator.migrate(queue, upTo: newest)
        try await queue.write { db in
            try db.execute(sql: rows.replacing("AGO", with: "\(Self.start.millisecondsSince1970 - 3_600_000)"))
        }
        try queue.close()
        // A copy in memory, as in `HomePageIconTests.storeFromBefore`.
        let store = try MailStore.inMemory()
        try MailStore(url: url).reader.backup(to: #require(store.reader as? DatabaseQueue))
        return store
    }

    /// What main can have kept of a company without a picture.
    enum State: String, CaseIterable, Sendable {
        case answeredWithinTheDay, usedUp, usedUpWithoutAnAnswer, noAnswerWithinTheDay, notFoundWithinTheDay, askedByAnOpen

        var rows: String {
            let none = """
                INSERT INTO companyLogo (domain, askedAt, hasLogo) VALUES ('shop.example', AGO, 0);
                INSERT INTO iconHost (host, askedAt, result) VALUES ('shop.example', AGO, 'noIcon');
                INSERT INTO homePage (domain, askedAt, result) VALUES ('shop.example', AGO, 'noIcon');
                """
            func unanswered(_ result: String) -> String {
                """
                INSERT INTO companyLogo (domain, askedAt, daysWithoutAnswer) VALUES ('shop.example', AGO, 1);
                INSERT INTO iconHost (host, askedAt, result) VALUES ('shop.example', AGO, \(result));
                """
            }
            func lookedUp(_ tries: Int) -> String {
                "INSERT INTO inboxLookup (domain, askedAt, tries) VALUES ('shop.example', AGO, \(tries));"
            }
            return switch self {
            case .answeredWithinTheDay: none + lookedUp(1)
            case .usedUp: none + lookedUp(3)
            case .usedUpWithoutAnAnswer: unanswered("NULL") + lookedUp(3)
            case .noAnswerWithinTheDay: unanswered("NULL") + lookedUp(1)
            case .notFoundWithinTheDay: unanswered("'notFound'") + lookedUp(1)
            case .askedByAnOpen: none
            }
        }
    }

    /// The first sync after the update looks each up in full, with no open and no sign-out, and none does then for 30 days.
    @Test(arguments: State.allCases)
    func aStoreFromMainHasEachCompanyWithoutAPictureLookedUpOnce(state: State) async throws {
        let fixture = try Fixture(store: try await storeFromMain(state.rows))
        defer { fixture.remove() }
        try await fixture.sync()
        #expect(fixture.asked == Self.all)
        try await fixture.sync(days: 31)
        for asked in Self.all { #expect(fixture.days(asked) == [0, 30], "\(asked)") }
        #expect(try fixture.kept == Self.none)
    }

    /// If it can't be reached, it has three lookups, as any other round has.
    @Test(arguments: State.allCases)
    func aStoreFromMainGivesACompanyThreeTries(state: State) async throws {
        let fixture = try Fixture(store: try await storeFromMain(state.rows))
        defer { fixture.remove() }
        fixture.fail([Self.record, Self.touchIcon])
        try await fixture.sync(days: 30)
        #expect(fixture.days(Self.touchIcon) == [0, 1, 2])
    }

    /// Mail is opened before the first sync, whose walk asks for the logo, not known yet, and gets no answer. The sync still
    /// asks again for what was kept.
    @Test func anOpenBeforeTheFirstSyncTakesNothingFromTheUpdatesLookup() async throws {
        let rows = State.usedUp.rows.replacing("AGO, 0)", with: "AGO, NULL)")
        let fixture = try Fixture(store: try await storeFromMain(rows))
        defer { fixture.remove() }
        fixture.fail([Self.record])
        try await fixture.open()
        #expect(fixture.asked == [Self.record] + Self.paths("news.shop.example"))
        fixture.forget()
        try await fixture.sync()
        #expect(fixture.asked == [Self.touchIcon, Self.favicon, Self.page, Self.icon])
    }

    /// Pictures already kept stay, though their lookups were used up, and aren't asked for again. No row changes, a host's
    /// below a main domain among them.
    @Test(arguments: ["logo", "icon", "icon, logo unknown"])
    func aStoreFromMainKeepsItsPictures(kind: String) async throws {
        let logo = ["logo": "1", "icon": "0"][kind] ?? "NULL"
        // DNS had no record, so there is no logo that a later reader could take (decision 0180).
        let store = try await storeFromMain("""
            INSERT INTO companyLogo (domain, askedAt, hasLogo, daysWithoutRecord) VALUES ('shop.example', AGO, \(logo), 1);
            INSERT INTO iconHost (host, askedAt, result) VALUES
              ('shop.example', AGO, '\(kind == "logo" ? "noIcon" : "icon")'), ('news.shop.example', AGO, NULL),
              ('gone.shop.example', AGO, 'noIcon');
            INSERT INTO homePage (domain, askedAt, result) VALUES ('gone.shop.example', AGO, 'noIcon');
            INSERT INTO inboxLookup (domain, askedAt, tries) VALUES ('shop.example', AGO, 3);
            """)
        let fixture = try Fixture(store: store)
        defer { fixture.remove() }
        let times = try await store.reader.read { db in
            try Int64.fetchAll(db, sql: """
                SELECT askedAt FROM companyLogo UNION SELECT askedAt FROM iconHost UNION SELECT askedAt FROM homePage
                UNION SELECT askedAt FROM inboxLookup
                """)
        }
        #expect(times == [Self.start.millisecondsSince1970 - 3_600_000])
        #expect(try store.hasLogo(mainDomain: "shop.example") == (kind == "logo"))
        #expect(try store.hasIcon(host: "shop.example") == (kind != "logo"))
        try await fixture.sync(days: 60)
        #expect(fixture.asked.isEmpty)
    }

    // MARK: Once more, for the logos an earlier reader refused (decisions 0180 and 0185)

    /// Those two readers each came with an update. These are the newest migrations of the versions before them, the last with
    /// decision 0179's.
    private nonisolated static let versions = [Schema.lookupsAgain, Schema.logosReadAgain, Schema.largerIcons]

    /// The first sync after the update looks each company without a picture up in full, and none does then for 30 days. Also one
    /// whose logo an open asked for again, with no answer.
    @Test(arguments: State.allCases, versions)
    func aCompanyWithoutAPictureStartsARoundWithTheWiderReader(state: State, version: String) async throws {
        for wasAskedAgain in [false, true] {
            let again = wasAskedAgain ? "UPDATE companyLogo SET askedAgainAt = AGO WHERE hasLogo = 0;" : ""
            let fixture = try Fixture(store: try await storeFromMain(state.rows + again, newest: version))
            defer { fixture.remove() }
            try await fixture.sync()
            #expect(fixture.asked == Self.all)
            try await fixture.sync(days: 31)
            for asked in Self.all { #expect(fixture.days(asked) == [0, 30], "\(asked)") }
        }
    }

    /// What is kept of a company with an icon, whose logo was refused or never published.
    private static func withIcon(logo: String, daysWithoutRecord: Int = 0, lookups: Int?) -> String {
        """
        INSERT INTO companyLogo (domain, askedAt, hasLogo, daysWithoutRecord) VALUES ('shop.example', AGO, \(logo), \(daysWithoutRecord));
        INSERT INTO iconHost (host, askedAt, result) VALUES ('shop.example', AGO, 'icon'), ('news.shop.example', AGO, 'noIcon');
        INSERT INTO homePage (domain, askedAt, result) VALUES ('shop.example', AGO, 'icon');
        """ + (lookups.map { "INSERT INTO inboxLookup (domain, askedAt, tries) VALUES ('shop.example', AGO, \($0));" } ?? "")
    }

    /// Its record and its logo's file are asked for once, and nothing else, whatever comes of it. `lookups` is nil where only
    /// opens had asked.
    @Test(arguments: versions.flatMap { version in [nil, 1, 3].map { (version, $0) } }, ["read now", "refused again", "no answer"])
    func aRefusedLogoBesideAnIconIsAskedForOnce(from: (version: String, lookups: Int?), outcome: String) async throws {
        let store = try await storeFromMain(Self.withIcon(logo: "0", lookups: from.lookups), newest: from.version)
        let fixture = try Fixture(store: store)
        defer { fixture.remove() }
        switch outcome {
        case "read now": fixture.answer(Self.logo) { .image(TestLogo.square) }
        case "no answer": fixture.fail([Self.logo])
        default: break
        }
        try await fixture.sync()
        #expect(fixture.asked == [Self.record, Self.logo])
        try await fixture.sync(days: 60)
        #expect(fixture.asked == [Self.record, Self.logo])
        #expect(try store.hasLogo(mainDomain: "shop.example") == (outcome == "read now"))
        #expect(try store.hasIcon(host: "shop.example"))
        #expect((await fixture.icons.logo(for: "news.shop.example") != nil) == (outcome == "read now"))
    }

    /// With no answer, each day's open asks again, until there is one.
    @Test func anOpenAsksAgainForARefusedLogoThatGotNoAnswer() async throws {
        let store = try await storeFromMain(Self.withIcon(logo: "0", lookups: 1), newest: Schema.lookupsAgain)
        let fixture = try Fixture(store: store)
        defer { fixture.remove() }
        fixture.fail([Self.logo])
        try await fixture.sync(days: 3, openingEvery: 1)
        fixture.answer(Self.logo) { .missing }
        try await fixture.sync(days: 10, openingEvery: 1)
        for asked in [Self.record, Self.logo] { #expect(fixture.days(asked) == [0, 1, 2, 4], "\(asked)") }
    }

    /// One that DNS had no record for, one whose logo is there, and one whose logo wasn't known.
    @Test(arguments: [("0", 1), ("0", 3), ("1", 0), ("NULL", 0)], versions)
    func anIconWithNoRefusedLogoAsksForNothing(kept: (logo: String, daysWithoutRecord: Int), version: String) async throws {
        let rows = Self.withIcon(logo: kept.logo, daysWithoutRecord: kept.daysWithoutRecord, lookups: 1)
        let fixture = try Fixture(store: try await storeFromMain(rows, newest: version))
        defer { fixture.remove() }
        try await fixture.sync(days: 60)
        #expect(fixture.asked.isEmpty)
    }

    // MARK: A larger icon, once with the update (decision 0179)

    private nonisolated static let small = "https://shop.example/i.png?height=32&width=32"
    private nonisolated static let large = "https://shop.example/i.png?height=180&width=180"

    /// The store of a company whose icon came from its home page, with that icon kept at `side` pixels. DNS has said that it has
    /// no logo, unless `isLogoRefused`. `owing` sets what decision 0179's version keeps for the larger icon.
    private func fixtureWithIconFromAPage(
        side: Int, isLogoRefused: Bool = false, newest: String = Schema.logosReadAgain, owing: String? = nil
    ) async throws -> Fixture {
        let store = try await storeFromMain("""
            INSERT INTO companyLogo (domain, askedAt, hasLogo, daysWithoutRecord) VALUES ('shop.example', AGO, 0, \(isLogoRefused ? 0 : 1));
            INSERT INTO iconHost (host, askedAt, result) VALUES ('shop.example', AGO, 'icon');
            INSERT INTO homePage (domain, askedAt, result) VALUES ('shop.example', AGO, 'icon');
            INSERT INTO inboxLookup (domain, askedAt, tries) VALUES ('shop.example', AGO, 1);
            """ + (owing.map { "UPDATE homePage SET \($0);" } ?? ""), newest: newest)
        let fixture = try Fixture(store: store)
        try await fixture.keep(TestIcon.png(side, side))
        fixture.answer(Self.page) { .page("<link rel=icon href='/i.png?height=32&amp;width=32'>") }
        return fixture
    }

    private func side(_ fixture: Fixture, _ domain: String = "news.shop.example") async -> Int? {
        await fixture.icons.icon(for: domain)?.width
    }

    /// The next lookup, whether a sync or an open leads to it, asks for the page and the larger icon and for nothing else. The
    /// small one shows until then, and every domain of the company shows the new one after. Nothing is asked again.
    @Test(arguments: [true, false])
    func aStoreFromMainHasASmallIconFromAPageLookedForOnce(isOpened: Bool) async throws {
        let fixture = try await fixtureWithIconFromAPage(side: 32)
        defer { fixture.remove() }
        let kept = try fixture.kept
        fixture.answer(Self.large) { .image(TestIcon.png(270, 270)) }
        for domain in ["news.shop.example", "shop.example"] { #expect(await side(fixture, domain) == 32) }
        let version = fixture.icons.version
        if isOpened { try await fixture.open() } else { try await fixture.sync() }
        #expect(fixture.asked == [Self.page, Self.large])
        #expect(fixture.icons.version > version, "The avatars on screen aren't told")
        for domain in ["news.shop.example", "shop.example"] { #expect(await side(fixture, domain) == 120) }
        #expect(try fixture.kept == kept)
        fixture.forget()
        try await fixture.sync(days: 60, openingEvery: 7)
        #expect(fixture.asked.isEmpty)
        #expect(await side(fixture) == 120, "It isn't kept")
    }

    /// From a store without 0180 either, one lookup asks for the logo and then the larger icon, unless there is a logo now.
    @Test(arguments: [true, false])
    func aRefusedLogoComesBeforeALargerIcon(hasLogo: Bool) async throws {
        let fixture = try await fixtureWithIconFromAPage(side: 32, isLogoRefused: true, newest: Schema.lookupsAgain)
        defer { fixture.remove() }
        if hasLogo { fixture.answer(Self.logo) { .image(TestLogo.square) } }
        fixture.answer(Self.large) { .image(TestIcon.png(180, 180)) }
        try await fixture.sync()
        try await fixture.sync(days: 60)
        #expect(fixture.asked == [Self.record, Self.logo] + (hasLogo ? [] : [Self.page, Self.large]))
    }

    /// Whatever else comes of the lookup, the icon stays. An answer ends it. With none, it is made on three days at most.
    @Test(arguments: ["as large", "smaller", "wide", "none", "the icon fails", "the page fails", "no page", "the host is gone"])
    func aSmallIconStaysUnlessALargerOneComes(outcome: String) async throws {
        let fixture = try await fixtureWithIconFromAPage(side: 64)
        defer { fixture.remove() }
        let kept = try fixture.kept
        var asked = [Self.page, Self.large]
        switch outcome {
        case "as large": fixture.answer(Self.large) { .image(TestIcon.png(64, 64)) }
        case "smaller": fixture.answer(Self.large) { .image(TestIcon.png(48, 48)) }
        // Its longer side is longer, and it has fewer pixels.
        case "wide": fixture.answer(Self.large) { .image(TestIcon.png(120, 32)) }
        case "none": asked.append(Self.small)
        case "the icon fails":
            fixture.fail([Self.large, Self.small])
            asked.append(Self.small)
        default:
            asked = [Self.page]
            if outcome == "no page" { fixture.answer(Self.page) { .missing } } else {
                fixture.fail([Self.page], outcome == "the page fails" ? .timedOut : .cannotFindHost)
            }
        }
        try await fixture.sync(days: 60, openingEvery: 7)
        let isAnswered = !["the icon fails", "the page fails", "the host is gone"].contains(outcome)
        #expect(fixture.asked == (isAnswered ? asked : asked + asked + asked))
        #expect(fixture.days(Self.page) == (isAnswered ? [0] : [0, 1, 2]))
        #expect(await side(fixture) == 64)
        #expect(try fixture.kept == kept)
    }

    /// A lookup that ends as the phone loses its connection isn't the one it has, but there are three at most.
    @Test func aLookupForALargerIconThatIsCutShortIsMadeAgain() async throws {
        let fixture = try await fixtureWithIconFromAPage(side: 32)
        defer { fixture.remove() }
        fixture.isOnline.withLock { $0 = false }
        try await fixture.sync(days: 2)
        #expect(fixture.asked.isEmpty)
        fixture.isOnline.withLock { $0 = true }
        fixture.fail([Self.large], .notConnectedToInternet)
        try await fixture.sync(days: 10)
        #expect(fixture.asked == [Self.page, Self.large, Self.page, Self.large, Self.page, Self.large])
        #expect(fixture.days(Self.large) == [2, 3, 4])
        #expect(await side(fixture) == 32)
    }

    /// The larger icon gets no answer, or the app is left while it is asked for, and the small one comes. That shows, and the
    /// larger one is asked for once more, on another day, whether the small one was kept before or came just now.
    @Test(arguments: ["timed out", "503", "left", "left, then a no"], [true, false])
    func aSmallIconThatCameForWantOfAnAnswerIsLookedForAgain(why: String, isFirst: Bool) async throws {
        let fixture = isFirst ? try Fixture() : try await fixtureWithIconFromAPage(side: 32)
        defer { fixture.remove() }
        fixture.answer(Self.page) { .page("<link rel=icon href='/i.png?height=32&amp;width=32'>") }
        fixture.answer(Self.small) { .image(TestIcon.png(32, 32)) }
        let (gate, release) = AsyncStream<Void>.makeStream()
        fixture.answer(Self.large) {
            for await _ in gate { break }
            if why == "503" { return Reply(status: 503) }
            if why == "left, then a no" { return .missing }
            throw URLError(why == "left" ? .networkConnectionLost : .timedOut)
        }
        fixture.icons.inboxChanged()
        try await wait("the larger icon's request") { fixture.asked.last == Self.large }
        if why.hasPrefix("left") {
            fixture.icons.isActive = false
            fixture.passInUse(.seconds(6))
        }
        release.finish()
        try await fixture.end()
        #expect(fixture.asked.suffix(3) == [Self.page, Self.large, Self.small])
        #expect(await side(fixture) == 32)

        fixture.icons.isActive = true
        fixture.forget()
        fixture.answer(Self.large) { .image(TestIcon.png(180, 180)) }
        fixture.pass(days: 0.9)
        try await fixture.sync()
        #expect(fixture.asked.isEmpty, "Asked twice in a day")
        fixture.pass(days: 0.1)
        try await fixture.sync()
        #expect(fixture.asked == [Self.page, Self.large])
        #expect(await side(fixture) == 120)
        fixture.forget()
        try await fixture.sync(days: 60, openingEvery: 7)
        #expect(fixture.asked.isEmpty)
    }

    /// A site's "no" to the larger size settles it. With no answer to it ever, there are three lookups, the one that kept the
    /// small icon included.
    @Test(arguments: [true, false], [true, false])
    func aLargerIconIsAskedForOnThreeDaysAtMost(isRefused: Bool, isFirst: Bool) async throws {
        let fixture = isFirst ? try Fixture() : try await fixtureWithIconFromAPage(side: 32)
        defer { fixture.remove() }
        fixture.answer(Self.page) { .page("<link rel=icon href='/i.png?height=32&amp;width=32'>") }
        fixture.answer(Self.small) { .image(TestIcon.png(32, 32)) }
        if !isRefused { fixture.fail([Self.large]) }
        try await fixture.sync(days: 60, openingEvery: 7)
        for asked in [Self.page, Self.large, Self.small] {
            #expect(fixture.days(asked) == (isRefused ? [0] : [0, 1, 2]), "\(asked)")
        }
        #expect(await side(fixture) == 32)
    }

    /// The larger size never gets an answer, and the small icon comes from the day `day` on, for a company
    /// new to the app. The first round has three days for both. The rest of the larger size's three come one in each later round.
    @Test(arguments: [(0, [0, 1, 2]), (1, [0, 1, 2, 32]), (2, [0, 1, 2, 32, 62]), (3, [0, 1, 2, 32, 62, 92])], [nil, 7])
    func theFirstRoundHasThreeDaysForBothSizes(company: (day: Int, asked: [Int]), openedEvery: Int?) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        fixture.answer(Self.page) { .page("<link rel=icon href='/i.png?height=32&amp;width=32'>") }
        fixture.fail([Self.small, Self.large])
        try await fixture.sync(days: company.day)
        fixture.answer(Self.small) { .image(TestIcon.png(32, 32)) }
        try await fixture.sync(days: 365 - company.day, openingEvery: openedEvery)
        for asked in [Self.page, Self.large, Self.small] { #expect(fixture.days(asked) == company.asked, "\(asked)") }
        #expect(await side(fixture) == 32)
    }

    /// Nor is one that ends as its mail is archived, or as the app is away long enough for the system to suspend it (decision
    /// 0170).
    @Test(arguments: ["archived", "left"])
    func aLookupForALargerIconThatLosesItsReasonIsMadeAgain(why: String) async throws {
        let fixture = try await fixtureWithIconFromAPage(side: 32)
        defer { fixture.remove() }
        fixture.answer(Self.large) { throw URLError(.networkConnectionLost) }
        let (gate, release) = AsyncStream<Void>.makeStream()
        fixture.answer(Self.page) {
            for await _ in gate { break }
            if why == "left" { throw URLError(.networkConnectionLost) }
            return .page("<link rel=icon href='/i.png?height=32&amp;width=32'>")
        }
        fixture.icons.inboxChanged()
        try await wait("the page's request") { fixture.asked == [Self.page] }
        if why == "archived" { try fixture.add("news.shop.example", labels: []) } else {
            fixture.icons.isActive = false
            fixture.passInUse(.seconds(6))
        }
        release.finish()
        try await fixture.end()
        #expect(fixture.asked == [Self.page])

        fixture.pass(days: 1)
        if why == "archived" { try fixture.add("news.shop.example") } else { fixture.icons.isActive = true }
        fixture.answer(Self.page) { .page("<link rel=icon href='/i.png?height=32&amp;width=32'>") }
        fixture.answer(Self.large) { .image(TestIcon.png(180, 180)) }
        try await fixture.sync()
        #expect(fixture.asked == [Self.page, Self.page, Self.large])
        #expect(await side(fixture) == 120)
    }

    /// No other company with a picture is asked: one whose icon came from a usual path or is as large as the avatar needs, one
    /// that shows a logo, one whose file is gone, and a host below the main domain. The last has a main domain without a
    /// picture, so the update of decision 0185 looks that up in full, once.
    @Test(arguments: ["from a path", "large", "with a logo", "no file", "below"])
    func noOtherPictureIsLookedForAgain(kind: String) async throws {
        let host = kind == "below" ? "news.shop.example" : "shop.example"
        var rows = """
            INSERT INTO companyLogo (domain, askedAt, hasLogo, daysWithoutRecord)
              VALUES ('shop.example', AGO, \(kind == "with a logo" ? "1, 0" : "0, 1"));
            INSERT INTO iconHost (host, askedAt, result) VALUES ('\(host)', AGO, 'icon');
            INSERT INTO inboxLookup (domain, askedAt, tries) VALUES ('shop.example', AGO, 1);
            """
        if kind == "below" {
            rows += """
                INSERT INTO iconHost (host, askedAt, result) VALUES ('shop.example', AGO, 'noIcon');
                INSERT INTO homePage (domain, askedAt, result) VALUES ('shop.example', AGO, 'noIcon');
                """
        } else if kind != "from a path" {
            rows += "INSERT INTO homePage (domain, askedAt, result) VALUES ('shop.example', AGO, 'icon');"
        }
        let fixture = try Fixture(store: try await storeFromMain(rows, newest: Schema.logosReadAgain))
        defer { fixture.remove() }
        if kind != "no file" { try await fixture.keep(TestIcon.png(kind == "large" ? 120 : 32, kind == "large" ? 120 : 32), of: host) }
        try await fixture.sync(days: 20, openingEvery: 7)
        #expect(fixture.asked == (kind == "below" ? Self.all : []))
    }

    /// An icon that this version keeps is as large as the site gives, so there is nothing to look for again.
    @Test func aSmallIconThatThisVersionKeepsIsNotLookedForAgain() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        fixture.answer(Self.icon) { .image(TestIcon.png(32, 32)) }
        try await fixture.sync(days: 60, openingEvery: 7)
        #expect(fixture.asked == Self.all)
    }

    /// Mail opened while a sync's lookup is under way makes no second one.
    @Test func anOpenMeanwhileMakesNoSecondLookupForALargerIcon() async throws {
        let fixture = try await fixtureWithIconFromAPage(side: 32)
        defer { fixture.remove() }
        let (gate, release) = AsyncStream<Void>.makeStream()
        fixture.answer(Self.large) {
            for await _ in gate { break }
            return .image(TestIcon.png(180, 180))
        }
        fixture.icons.inboxChanged()
        try await wait("the request") { fixture.asked == [Self.page, Self.large] }
        try fixture.startWalk(from: "news.shop.example")
        try await wait("the walk to end") { (try? fixture.icons.lookupsUnderWay().count) == 1 }
        release.finish()
        try await fixture.end()
        #expect(fixture.asked == [Self.page, Self.large])
        #expect(await side(fixture) == 120)
    }

    /// What decision 0179's version has kept for the larger icon, and the days on which that is then looked for.
    struct Owed: Sendable {
        let kept: String, days: [Int]
    }

    private nonisolated static let owed = [
        Owed(kept: "largerIconTries = 3", days: [0]),
        // Two are left of the first round's three days, the last an hour ago.
        Owed(kept: "largerIconTries = 2, largerIconAskedAt = AGO", days: [1]),
        // Both wait for a round of their own.
        Owed(kept: "largerIconTries = 2, largerIconTriesLater = 2, largerIconAskedAt = AGO", days: [30]),
        Owed(kept: "largerIconTries = 0, largerIconAskedAt = AGO", days: []),
    ]

    /// From a store as 0179's version leaves it, the update of decision 0185 asks for the refused logo once and first. The larger
    /// icon that the store still owes comes in the same lookup if it is due, on its own day if not, and never beside a logo.
    @Test(arguments: owed, ["read now", "refused again", "no answer"])
    func aRefusedLogoComesBeforeTheLargerIconStillOwed(owed: Owed, outcome: String) async throws {
        for isOpened in [false, true] {
            let fixture = try await fixtureWithIconFromAPage(
                side: 32, isLogoRefused: true, newest: Schema.largerIcons, owing: owed.kept)
            defer { fixture.remove() }
            switch outcome {
            case "read now": fixture.answer(Self.logo) { .image(TestLogo.square) }
            case "no answer": fixture.fail([Self.logo])
            default: break
            }
            fixture.answer(Self.large) { .image(TestIcon.png(180, 180)) }
            if isOpened { try await fixture.open() } else { try await fixture.sync() }
            let days = outcome == "read now" ? [] : owed.days
            #expect(fixture.asked == [Self.record, Self.logo] + (days == [0] ? [Self.page, Self.large] : []), "\(isOpened)")
            try await fixture.sync(days: 60)
            #expect(fixture.asked == [Self.record, Self.logo] + (days.isEmpty ? [] : [Self.page, Self.large]), "\(isOpened)")
            #expect(fixture.days(Self.large) == days, "\(isOpened)")
            #expect(await side(fixture) == (days.isEmpty ? 32 : 120))
            #expect((await fixture.icons.logo(for: "news.shop.example") != nil) == (outcome == "read now"))
        }
    }

    // MARK: A body cut short

    /// An answer that declares more bytes than come keeps nothing, whichever file it is, and is asked for again a day later. A
    /// whole one then counts.
    @Test(arguments: [logo, touchIcon, favicon, page, icon])
    func aBodyCutShortIsNoAnswer(url: String) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let body = switch url {
        case Self.logo: TestLogo.square
        case Self.page: Data("<link rel=icon href=/i.png>".utf8)
        default: TestIcon.png(64, 64)
        }
        func declare(_ length: Int) -> Reply {
            Reply(headers: ["Content-Type": "text/html", "Content-Length": "\(length)"], chunks: [body])
        }
        // All of the file is there, but it isn't all that was declared.
        let cut = declare(body.count + 1), whole = declare(body.count)
        if url == Self.page { fixture.answer(Self.icon) { .image(TestIcon.png(64, 64)) } }
        fixture.answer(url) { cut }
        try await fixture.sync()
        let kept = try fixture.kept
        switch url {
        case Self.logo: #expect(kept.contains("logo shop.example -"), "Kept \(kept)")
        case Self.page, Self.icon: #expect(kept.contains("page shop.example -"), "Kept \(kept)")
        default: #expect(kept.contains("icon shop.example -"), "Kept \(kept)")
        }

        fixture.answer(url) { whole }
        fixture.pass(days: 1)
        try await fixture.sync()
        let hasLogo = await fixture.icons.logo(for: "news.shop.example") != nil
        let hasIcon = await fixture.icons.icon(for: "news.shop.example") != nil
        #expect(url == Self.logo ? hasLogo : hasIcon)
    }
}
