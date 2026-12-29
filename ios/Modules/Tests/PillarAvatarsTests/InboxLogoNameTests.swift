import Foundation
import GRDB
import PillarStore
import PillarSync
import Synchronization
import Testing
@testable import PillarAvatars

/// Which names DNS is asked for a logo, and which hosts for a picture, for mail in the inbox that was never opened
/// (decisions 0155 and 0157). The answers are made up: nothing here asks real DNS.
@MainActor
@Suite(.timeLimit(.minutes(10)))
struct InboxLogoNameTests {
    private enum Answer: Sendable { case noRecord, fails }

    /// An account whose inbox a test fills, with the app in use.
    @MainActor
    private final class Fixture {
        static let start = Date(timeIntervalSince1970: 1_797_000_000)
        static let own = SendAsAddress(address: "sam@own.example", isPrimary: true, isDefault: true)
        /// `example` is a top-level domain here, and a service hands out names under `free.example`.
        nonisolated static let suffixes = PublicSuffixList(text: """
            com
            example
            co.example
            // ===BEGIN PRIVATE DOMAINS===
            free.example
            // ===END PRIVATE DOMAINS===
            """)
        let store: MailStore
        let folder = FileManager.default.temporaryDirectory.appending(path: "InboxLogoNames-\(UUID().uuidString)")
        let clock = Mutex(Fixture.start)
        private let recorded = Mutex<[String]>([])
        /// What DNS says to every name. Nil holds the answer.
        let answer = Mutex<Answer?>(.noRecord)
        /// Whether sites answer. Each then has an icon.
        let sitesAnswer = Mutex(true)
        /// How often the network's state has been asked for, and how many of those get an answer. The rest wait.
        let onlineChecks = Mutex((made: 0, answered: Int.max))
        private(set) var sites: RecordingSites!
        private(set) var icons: DomainIcons!

        init() throws {
            store = try .inMemory()
            try store.replaceSendAs([Self.own])
            sites = RecordingSites { [self] _ in
                guard sitesAnswer.withLock({ $0 }) else { throw URLError(.timedOut) }
                return .image(TestIcon.png(64, 64))
            }
            relaunch()
        }

        func relaunch() {
            icons = DomainIcons(
                store: store,
                fetcher: DomainIconFetcher(transport: sites, trackers: TrackerHosts([]), suffixes: { Self.suffixes }),
                logoRecords: CompanyLogoDNS(suffixes: { Self.suffixes }, records: { [self] name in try await ask(name) }),
                folder: folder, sharedMailboxes: SharedMailboxDomains(text: "mailbox.example"),
                isOnline: { [self] in
                    let number = onlineChecks.withLock { checks in
                        checks.made += 1
                        return checks.made
                    }
                    while onlineChecks.withLock({ $0.answered < number }) {
                        await RecordingSites.hold(for: .milliseconds(5))
                    }
                    return true
                }, now: { [self] in clock.withLock { $0 } })
            icons.isActive = true
        }

        nonisolated private func ask(_ name: String) async throws -> [[UInt8]] {
            recorded.withLock { $0.append(name) }
            while true {
                switch answer.withLock({ $0 }) {
                case .noRecord: return []
                case .fails: throw DomainIconFetcher.NoAnswer.failed
                case nil: await RecordingSites.hold(for: .milliseconds(5))
                }
            }
        }

        /// The names asked of DNS, and the hosts asked for a picture.
        var names: [String] { recorded.withLock { $0 } }
        var hosts: [String] { sites.requests.compactMap { $0.url?.host() } }

        func add(
            _ id: String, from domain: String, minutes: Double = 0, verdict: DMARCVerdict = .pass,
            labels: Set<String> = [Label.inboxID]
        ) throws {
            try store.apply(SyncBatch(messages: [Message(
                id: id, threadID: id, internalDate: Self.start + minutes * 60, labelIDs: labels, snippet: "",
                headers: MessageHeaders(subject: "Sale", from: EmailAddress(address: "news@\(domain)")), dmarcVerdict: verdict)]))
        }

        /// Reads the inbox and waits until every lookup it led to has ended.
        func lookUp() async throws {
            icons.inboxChanged()
            try await settle()
        }

        func open(_ id: String) async throws {
            icons.opened(try store.recordOpenedDomains(messageIDs: [id], at: Self.start) { _ in false })
            try await settle()
        }

        func settle() async throws {
            try await wait("the lookups to end", seen: { "Asked \(self.names) and \(self.hosts)" }) {
                let mirror = Mirror(reflecting: self.icons!)
                return (mirror.descendant("inboxLookups") as? [String: Task<Void, Never>])?.isEmpty == true
                    && (mirror.descendant("walks") as? [String: Task<Void, Never>])?.isEmpty == true
                    && mirror.descendant("inboxRead").map { Mirror(reflecting: $0).children.isEmpty } == true
            }
        }

        func nextDay() { clock.withLock { $0 += 24 * 3_600 } }

        /// Whether `shop.example` is known to have a logo, or nil when that isn't known.
        var hasLogo: Bool? {
            get throws {
                try store.reader.read {
                    try Bool.fetchOne($0, sql: "SELECT hasLogo FROM companyLogo WHERE domain = 'shop.example'")
                }
            }
        }

        func remove() { try? FileManager.default.removeItem(at: folder) }
    }

    nonisolated private static let name = "default._bimi.shop.example."

    /// Starts the lookup of the one company in the inbox and leaves it waiting to hear whether the phone is online.
    private func startLookup(_ fixture: Fixture) async throws {
        // One check for the reading of the inbox, one for the lookup.
        fixture.onlineChecks.withLock { $0.answered = 1 }
        fixture.icons.inboxChanged()
        try await wait("the lookup to start") { fixture.onlineChecks.withLock { $0.made } == 2 }
    }

    // MARK: Who is asked

    /// The name and the host are the main domain's, and a name under a private suffix has neither until its mail is opened.
    @Test(arguments: [
        ("shop.example", "shop.example"), ("k7f3.mail.shop.example", "shop.example"), ("mail.shop.co.example", "shop.co.example"),
        ("k7f3.free.example", nil), ("mail.k7f3.free.example", nil), ("free.example", nil), ("co.example", nil),
        ("mailbox.example", nil), ("ada.mailbox.example", nil),
    ] as [(String, String?)])
    func onlyAMainDomainsNameIsAskedBeforeAnOpen(domain: String, main: String?) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.add("m", from: domain)
        try await fixture.lookUp()
        #expect(fixture.names == (main.map { ["default._bimi.\($0)."] } ?? []))
        #expect(fixture.hosts == (main.map { [$0] } ?? []))
        guard domain.hasSuffix("k7f3.free.example") else { return }
        try await fixture.open("m")
        #expect(fixture.names == ["default._bimi.k7f3.free.example."] && fixture.hosts == ["k7f3.free.example"])
    }

    /// Why a company may not be asked.
    enum Refusal: CaseIterable, Sendable { case failed, archived, own, noOwnAddresses, signedOut }

    private func refuse(_ refusal: Refusal, in fixture: Fixture) async throws {
        switch refusal {
        case .failed: try fixture.add("m", from: "shop.example", verdict: .notPass)
        case .archived: try fixture.add("m", from: "shop.example", labels: [])
        case .own:
            try fixture.store.replaceSendAs([
                Fixture.own, SendAsAddress(address: "news@shop.example", verificationStatus: SendAsAddress.acceptedStatus),
            ])
        case .noOwnAddresses: try fixture.store.replaceSendAs([])
        case .signedOut:
            fixture.icons.cancelRequests()
            try fixture.store.eraseAll()
            try await fixture.icons.removeAll()
        }
    }

    /// The company loses its right to be asked before the inbox is read, or after, with its lookup about to start.
    @Test(arguments: Refusal.allCases, [false, true])
    func aCompanyThatMayNotBeAskedHasNoNameAsked(refusal: Refusal, asItStarts: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.add("m", from: "shop.example")
        if asItStarts { try await startLookup(fixture) }
        let lookups = try fixture.icons.lookupsUnderWay()
        try await refuse(refusal, in: fixture)
        fixture.onlineChecks.withLock { $0.answered = .max }
        try await waitForEnd(of: lookups)
        try await fixture.lookUp()
        try await Task.sleep(for: .milliseconds(100))
        #expect(fixture.names.isEmpty && fixture.hosts.isEmpty)
    }

    @Test(arguments: [false, true])
    func inTheBackgroundNoNameIsAsked(asItStarts: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.add("m", from: "shop.example")
        if asItStarts { try await startLookup(fixture) }
        fixture.icons.isActive = false
        fixture.onlineChecks.withLock { $0.answered = .max }
        fixture.icons.inboxChanged()
        try await fixture.settle()
        try await Task.sleep(for: .milliseconds(100))
        #expect(fixture.names.isEmpty && fixture.hosts.isEmpty)

        fixture.icons.isActive = true
        try await wait("the name") { fixture.names == [Self.name] }
        try await fixture.settle()
        #expect(fixture.hosts == ["shop.example"])
    }

    /// The name shares the inbox's three places: with no answer, no fourth is asked.
    @Test func threeNamesAreAskedAtOnceNewestFirst() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        for number in 0..<8 { try fixture.add("m\(number)", from: "shop\(number).example", minutes: -Double(number)) }
        fixture.answer.withLock { $0 = nil }
        fixture.icons.inboxChanged()
        try await wait("three names") { fixture.names.count == 3 }
        try await Task.sleep(for: .milliseconds(200))
        #expect(Set(fixture.names) == Set((0..<3).map { "default._bimi.shop\($0).example." }) && fixture.names.count == 3)
        #expect(fixture.hosts.isEmpty)
        fixture.answer.withLock { $0 = .noRecord }
        try await fixture.settle()
        #expect(fixture.names.count == 8 && fixture.hosts.count == 8)
    }

    // MARK: How often

    /// "No such record", with the company's site answering in the same lookup, settles it at once.
    @Test func noRecordSettlesOnceTheSiteAnswers() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.add("m", from: "mail.shop.example")
        for _ in 0..<4 {
            try await fixture.lookUp()
            #expect(try fixture.hasLogo == false)
            fixture.nextDay()
            fixture.relaunch()
        }
        #expect(fixture.names == [Self.name] && fixture.hosts == ["shop.example"])
    }

    /// DNS that can't be reached is asked on three days, and then only after an open, which gives the inbox no more tries. If
    /// the site gives its icon on the first day, that is the last one before the open (decision 0174).
    @Test(arguments: [true, false])
    func aNameThatCannotBeReachedIsAskedOnThreeDays(siteAnswers: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        fixture.answer.withLock { $0 = .fails }
        fixture.sitesAnswer.withLock { $0 = siteAnswers }
        try fixture.add("m", from: "mail.shop.example")
        let days = siteAnswers ? 1 : 3
        for day in 1...5 {
            for _ in 0..<2 { try await fixture.lookUp() }
            #expect(fixture.names == Array(repeating: Self.name, count: min(day, days)), "Day \(day)")
            #expect(fixture.hosts == Array(repeating: "shop.example", count: min(day, days)), "Day \(day)")
            fixture.nextDay()
            fixture.relaunch()
        }
        #expect(try fixture.hasLogo == nil)
        try await fixture.open("m")
        #expect(fixture.names.count == days + 1)
        fixture.nextDay()
        try await fixture.lookUp()
        #expect(fixture.names.count == days + 1)
    }

    /// "No such record" on three days settles as no logo, when no site is asked, as the icon is held already and only an open
    /// asks (decision 0174), and when the site never answers. An open then asks for no name.
    @Test(arguments: [true, false])
    func noRecordOnThreeDaysSettles(isIconHeld: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.add("m", from: "shop.example")
        fixture.sitesAnswer.withLock { $0 = false }
        if isIconHeld {
            let date = Fixture.start - 60
            #expect(try fixture.store.claimIconHost(
                "shop.example", forInboxMessage: "m", at: date, askingAgainUpTo: .distantPast) == .claimed)
            try fixture.store.recordIconAnswer(.icon, host: "shop.example", claimedAt: date)
        }
        for day in 1...5 {
            for _ in 0..<2 {
                if isIconHeld { try await fixture.open("m") } else { try await fixture.lookUp() }
            }
            #expect(fixture.names == Array(repeating: Self.name, count: min(day, 3)), "Day \(day)")
            #expect(try fixture.hasLogo == (day < 3 ? nil : false), "Day \(day)")
            fixture.nextDay()
            fixture.relaunch()
        }
        #expect(fixture.hosts == Array(repeating: "shop.example", count: isIconHeld ? 0 : 3))
        try await fixture.open("m")
        #expect(fixture.names.count == 3)
    }
}
