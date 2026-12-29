import Foundation
import GRDB
import PillarStore
import PillarSync
import Synchronization
import Testing
@testable import PillarAvatars

/// When a company's site is asked for its icon, and what is kept of its answer until sign-out (decision 0106).
@MainActor
@Suite(.timeLimit(.minutes(10)))
struct DomainIconsTests {
    private static let domain = "shop.example.com"
    private let start = Date(timeIntervalSince1970: 1_797_000_000)

    /// A store with an opened mail from `domain`, and its icons on a folder of their own.
    @MainActor
    private final class Fixture {
        let store: MailStore
        let folder = FileManager.default.temporaryDirectory
            .appending(path: "DomainIconsTests-\(UUID().uuidString)")
            .appending(path: "DomainIcons", directoryHint: .isDirectory)
        let sites: RecordingSites
        let clock: Mutex<Date>
        let online = Mutex(true)
        private(set) var icons: DomainIcons!

        init(at start: Date, _ answer: @escaping @Sendable (URL) async throws -> RecordingSites.Reply) throws {
            store = try MailStore.inMemory()
            sites = RecordingSites(answer)
            clock = Mutex(start)
            icons = make()
            try storeMail()
        }

        /// The icons as another launch would make them, on the same store and folder.
        func make() -> DomainIcons {
            DomainIcons(
                store: store, fetcher: DomainIconFetcher(transport: sites, trackers: TrackerHosts([])), folder: folder,
                isOnline: { [self] in online.withLock { $0 } }, now: { [self] in clock.withLock { $0 } })
        }

        func storeMail() throws {
            try store.apply(SyncBatch(messages: [Message(
                id: "m1", threadID: "t1", internalDate: clock.withLock { $0 }, labelIDs: [Label.inboxID], snippet: "",
                headers: MessageHeaders(subject: "Sale", from: EmailAddress(address: "news@\(domain)")),
                dmarcVerdict: .pass)]))
        }

        /// The user opens the mail, `hours` after the last time.
        func open(hoursLater hours: Double = 0, with icons: DomainIcons? = nil) throws {
            let date = clock.withLock { date in
                date += hours * 3_600
                return date
            }
            (icons ?? self.icons).opened(
                try store.recordOpenedDomains(messageIDs: ["m1"], at: date) { _ in false })
        }

        var result: String? {
            get throws { try store.reader.read { try String.fetchOne($0, sql: "SELECT iconResult FROM openedDomain") } }
        }

        var files: [String] {
            (try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) ?? []
        }

        /// Whether a walk of `icons` is under way.
        static func isWalking(_ icons: DomainIcons) -> Bool {
            (Mirror(reflecting: icons).descendant("walks") as? [String: Task<Void, Never>])?.isEmpty != true
        }

        func remove() { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }
    }

    private func wait(_ what: String, until condition: () throws -> Bool) async throws {
        // Until a deadline, not for 500 tries of 10 ms, which a loaded 3-core runner can end before the walk does.
        let deadline = ContinuousClock.now + .seconds(30)
        while try !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(try condition(), "\(what)")
    }

    /// Until every walk of each of `icons` has ended, then long enough for one that shouldn't happen to have started, and until
    /// that has ended too. An open while a walk of its domain is under way asks nothing, so a test that opens again waits for the walk, not for
    /// a time. Give it each launch the test opened mail with: one knows nothing of another's walks.
    private func settle(_ icons: DomainIcons...) async throws {
        try await wait("A walk didn't end") { !icons.contains(where: Fixture.isWalking) }
        try await pause()
        try await wait("A walk didn't end") { !icons.contains(where: Fixture.isWalking) }
    }

    /// Long enough for a request that shouldn't happen to have happened, while walks are held on purpose.
    private func pause() async throws { try await Task.sleep(for: .milliseconds(150)) }

    @Test func anIconIsAskedForOnceAndKept() async throws {
        let fixture = try Fixture(at: start) { _ in .image(TestIcon.png(180, 180)) }
        defer { fixture.remove() }
        let version = fixture.icons.version
        try fixture.open()
        try await wait("The icon wasn't kept") { fixture.icons.version > version }

        #expect(try fixture.result == "icon")
        #expect(fixture.sites.urls == ["https://example.com/apple-touch-icon.png"])
        let icon = try #require(await fixture.icons.icon(for: Self.domain))
        #expect(icon.width == 120 && icon.height == 120)

        // One file, readable after the first unlock and left out of backups.
        #expect(fixture.files.count == 1)
        #expect(!fixture.files.joined().contains("shop"), "The file is named for the domain")
        #expect(try fixture.folder.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)

        // Never again: not at once, not a year on, not in another launch. Once the walk has ended, so that the store, and
        // not the walk still under way, is what keeps the opens from asking.
        try await settle(fixture.icons)
        try fixture.open()
        try await settle(fixture.icons)
        #expect(fixture.sites.requests.count == 1, "Asked again at once")
        try fixture.open(hoursLater: 24 * 365)
        try await settle(fixture.icons)
        #expect(fixture.sites.requests.count == 1, "Asked again a year on")
        let relaunched = fixture.make()
        try fixture.open(hoursLater: 24 * 365, with: relaunched)
        try await settle(relaunched)
        #expect(fixture.sites.requests.count == 1)
        #expect(relaunched.iconInMemory(for: Self.domain) == nil)
        #expect(await relaunched.icon(for: Self.domain) != nil)
        #expect(relaunched.iconInMemory(for: Self.domain) != nil)
    }

    @Test func aDomainWithNoIconIsNotAskedAgain() async throws {
        let fixture = try Fixture(at: start) { _ in .missing }
        defer { fixture.remove() }
        try fixture.open()
        try await wait("No result was kept") { try fixture.result == "noIcon" }
        #expect(fixture.sites.requests.count == 5, "Two paths at the main domain and at the domain, and the main domain's page")
        try await settle(fixture.icons)
        try fixture.open(hoursLater: 24 * 365)
        try await settle(fixture.icons)
        #expect(fixture.sites.requests.count == 5)
        #expect(fixture.files.isEmpty)
        #expect(await fixture.icons.icon(for: Self.domain) == nil)
    }

    /// The next open after a failure of the network asks again, but not within a day.
    @Test func aFailedRequestIsTriedAgainAtMostOnceADay() async throws {
        let fails = Mutex(true)
        let fixture = try Fixture(at: start) { _ in
            if fails.withLock({ $0 }) {
                // Slower than a fixed wait, as on a busy machine: the walk is still under way when a test looks.
                try await Task.sleep(for: .milliseconds(400))
                throw URLError(.timedOut)
            }
            return .image(TestIcon.png(64, 64))
        }
        defer { fixture.remove() }
        try fixture.open()
        try await wait("The main domain wasn't asked") { fixture.sites.requests.count == 1 }
        try await settle(fixture.icons)
        #expect(try fixture.result == nil)

        fails.withLock { $0 = false }
        try fixture.open()
        try await settle(fixture.icons)
        #expect(fixture.sites.requests.count == 1, "Asked again at once")
        try fixture.open(hoursLater: 23.9)
        try await settle(fixture.icons)
        #expect(fixture.sites.requests.count == 1, "Asked again within a day")

        try fixture.open(hoursLater: 0.1)
        try await wait("It wasn't tried again a day later") { try fixture.result == "icon" }
        #expect(fixture.sites.requests.count == 2)
    }

    /// Mail opened offline makes no attempt, so the first open with a connection asks, however soon.
    @Test func aDomainOpenedOfflineIsAskedAtTheNextOpen() async throws {
        let fixture = try Fixture(at: start) { _ in .image(TestIcon.png(64, 64)) }
        defer { fixture.remove() }
        fixture.online.withLock { $0 = false }
        try fixture.open()
        // On a busy machine a walk can start late, and one that starts once the connection is back asks, rightly.
        try await settle(fixture.icons)
        #expect(fixture.sites.requests.isEmpty)

        fixture.online.withLock { $0 = true }
        try await settle(fixture.icons)
        #expect(fixture.sites.requests.isEmpty, "The connection coming back asked by itself")
        try fixture.open()
        try await wait("The next open didn't ask") { try fixture.result == "icon" }
    }

    @Test func twoOpensAtOnceAskOnce() async throws {
        let held = Mutex(true)
        let fixture = try Fixture(at: start) { _ in
            while held.withLock({ $0 }) { await RecordingSites.hold(for: .milliseconds(5)) }
            return .image(TestIcon.png(64, 64))
        }
        defer { fixture.remove() }
        let other = fixture.make()
        try fixture.open()
        try fixture.open()
        try fixture.open(with: other)
        // The walk of one launch asks, and the other's ends while that request is out.
        try await wait("Not one walk refused") {
            !fixture.sites.requests.isEmpty && Fixture.isWalking(fixture.icons) != Fixture.isWalking(other)
        }
        held.withLock { $0 = false }
        try await wait("No icon was kept") { try fixture.result == "icon" }
        try await settle(fixture.icons, other)
        #expect(fixture.sites.requests.count == 1)
    }

    /// One thread can hold mail from many domains: three are asked at once, and the rest as those answer. Sign-out also
    /// drops those still waiting.
    @Test(arguments: [false, true])
    func threeDomainsAreAskedAtOnce(signsOut: Bool) async throws {
        let held = Mutex(true)
        let running = Mutex((now: 0, most: 0))
        let fixture = try Fixture(at: start) { _ in
            running.withLock {
                $0.now += 1
                $0.most = max($0.most, $0.now)
            }
            while held.withLock({ $0 }) { await RecordingSites.hold(for: .milliseconds(5)) }
            running.withLock { $0.now -= 1 }
            return .image(TestIcon.png(64, 64))
        }
        defer { fixture.remove() }
        let ids = (0..<10).map { "many\($0)" }
        try fixture.store.apply(SyncBatch(messages: ids.map { id in
            Message(id: id, threadID: "t2", internalDate: start, labelIDs: [Label.inboxID], snippet: "",
                    headers: MessageHeaders(subject: "Sale", from: EmailAddress(address: "news@\(id).example")),
                    dmarcVerdict: .pass)
        }))
        let domains = try fixture.store.recordOpenedDomains(messageIDs: ids, at: start) { _ in false }
        #expect(domains.count == 10)
        fixture.icons.opened(domains)
        fixture.icons.opened(domains)
        try await wait("Nothing was asked") { fixture.sites.requests.count >= 3 }
        try await pause()
        #expect(fixture.sites.requests.count == 3)

        let walks = try fixture.icons.lookupsUnderWay()
        if signsOut { try await fixture.icons.removeAll() }
        held.withLock { $0 = false }
        try await wait("Requests are still held") { running.withLock { $0.now } == 0 }
        if signsOut {
            try await waitForEnd(of: walks)
            try await settle(fixture.icons)
            #expect(fixture.sites.requests.count == 3)
        } else {
            try await wait("Not every icon came") { fixture.files.count == 10 }
            #expect(fixture.sites.requests.count == 10)
        }
        #expect(running.withLock { $0.most } == 3)
    }

    @Test func aTrackersDomainIsNeverAsked() async throws {
        let fixture = try Fixture(at: start) { _ in .image(TestIcon.png(64, 64)) }
        defer { fixture.remove() }
        let icons = DomainIcons(
            store: fixture.store, fetcher: DomainIconFetcher(transport: fixture.sites, trackers: TrackerHosts(["example.com"])),
            folder: fixture.folder, isOnline: { true })
        try fixture.open(with: icons)
        try await settle(icons)
        #expect(fixture.sites.requests.isEmpty)
    }

    // MARK: Sign-out

    /// An answer that comes after sign-out writes no file and no result, even once the next account has opened mail from
    /// the same domain, and the second path isn't asked.
    @Test(arguments: [true, false])
    func anAnswerAfterSignOutKeepsNothing(isImage: Bool) async throws {
        let (gate, release) = AsyncStream<Void>.makeStream()
        let answered = Mutex(false)
        let fixture = try Fixture(at: start) { _ in
            // Ignores its cancellation, as an answer already on its way would.
            await Task { for await _ in gate { break } }.value
            answered.withLock { $0 = true }
            return isImage ? .image(TestIcon.png(64, 64)) : .missing
        }
        defer { fixture.remove() }
        try fixture.open()
        try await wait("Nothing was asked") { fixture.sites.requests.count == 1 }

        let walks = try fixture.icons.lookupsUnderWay()
        try fixture.store.eraseAll()
        try await fixture.icons.removeAll()
        fixture.online.withLock { $0 = false }
        try fixture.storeMail()
        try fixture.open(hoursLater: 1)
        release.finish()
        try await wait("The held answer never came") { answered.withLock { $0 } }
        try await waitForEnd(of: walks)
        try await settle(fixture.icons)

        #expect(fixture.files.isEmpty)
        #expect(try fixture.result == nil)
        #expect(await fixture.icons.icon(for: Self.domain) == nil)
        #expect(fixture.sites.requests.count == 1)
    }
}
