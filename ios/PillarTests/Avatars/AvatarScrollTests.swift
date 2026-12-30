import GRDB
import MailFeature
import PillarContacts
import PillarStore
import PillarSync
import SwiftUI
import Synchronization
import Testing
import UIKit
@testable import Pillar
@testable import PillarAvatars

/// The avatars of a long inbox as it scrolls.
@MainActor
@Suite(.timeLimit(.minutes(2)))
struct AvatarScrollTests {
    /// 500 threads, each from another person, at 25 companies whose pictures an earlier launch left on disk: logos for the 100
    /// threads of five of them, and icons for the rest. Scrolling from the first to the last looks their photos up, looks
    /// their pictures up in the store and on disk, never on the main thread, and asks no company's site or record.
    /// `NewestFirstReadsTests` has that `LiveContacts` reads photos on a queue of their own.
    @Test func scrollingALongInboxLooksNothingUpOnTheMainThread() async throws {
        let store = try MailStore.inMemory()
        let folder = FileManager.default.temporaryDirectory.appending(path: "AvatarScroll-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try store.apply(SyncBatch(messages: (0..<500).map { number in
            Message(
                id: "m\(number)", threadID: "t\(number)",
                internalDate: Date(timeIntervalSince1970: 1_797_000_000 - Double(number) * 60),
                labelIDs: [PillarStore.Label.inboxID], snippet: "Notes from the garden club.",
                headers: MessageHeaders(
                    subject: "Update \(number)",
                    from: EmailAddress(name: "Person \(number)", address: Self.address(number))),
                dmarcVerdict: .pass)
        }, historyID: "100"))
        let sites = RecordingSites { .image($0.path().hasSuffix(".svg") ? TestLogo.square : TestIcon.png(64, 64)) }
        let records = FiveLogos()
        func icons() -> DomainIcons {
            DomainIcons(store: store, fetcher: DomainIconFetcher(transport: sites), logoRecords: records,
                        folder: folder, isOnline: { true })
        }
        let earlier = icons()
        earlier.opened(try store.recordOpenedDomains(messageIDs: (0..<25).map { "m\($0)" }, at: .now) { _ in false })
        let start = ContinuousClock.now
        // Ends before the suite's time limit, since an attachment made after that is lost.
        while try store.picturesFound() < 25, ContinuousClock.now - start < .seconds(90) {
            try await Task.sleep(for: .milliseconds(10))
        }
        // scripts/test-ios prints this, but not a failed check's message, so CI's log shows how many icons came and when.
        Attachment.record(
            "\(try store.picturesFound()) of 25 pictures, from \(sites.requests.count) requests, in \(ContinuousClock.now - start)",
            named: "avatar-scroll-icons.txt")
        try #require(try store.picturesFound() == 25)
        #expect(sites.requests.count == 25 && records.lookups.all.count == 25)
        #expect(sites.urls.count { $0.hasSuffix(".svg") } == 5)

        // The store runs a synchronous read on its caller's thread, so the trace sees which one asked.
        let logoLookups = Lookups(), iconLookups = Lookups()
        try await store.reader.read { db in
            db.trace { event in
                let sql = "\(event)"
                if sql.contains("SELECT hasLogo FROM") { logoLookups.record("") }
                if sql.contains("SELECT iconHost FROM") || sql.contains("SELECT result FROM iconHost") { iconLookups.record("") }
            }
        }
        let contacts = WatchedContacts()
        let mail = MailModel(
            store: store, syncer: ScriptedSyncer(), attachments: FakeAttachmentCache(), sender: FakeMailSender(),
            drafts: .temporary(), contacts: contacts, domainIcons: icons())
        #expect(mail.threads.count == 500)
        let host = try ImageHost()
        defer { host.close() }
        host.window.rootViewController = UIHostingController(rootView: NavigationStack { InboxView(mail: mail) }
            .environment(\.contactPhotos, mail.contactPhotos).environment(\.domainIcons, mail.domainIcons))
        host.window.layoutIfNeeded()
        let list = try #require(Self.scrollView(in: host.window), "The inbox has no list")

        // The list only estimates its height until its rows have been laid out, so the end moves on the way down.
        let deadline = ContinuousClock.now + .seconds(60)
        while !contacts.lookups.all.contains(Self.address(499)), ContinuousClock.now < deadline {
            let end = list.contentSize.height + list.adjustedContentInset.bottom - list.bounds.height
            list.contentOffset.y = min(end, list.contentOffset.y + list.bounds.height / 2)
            list.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(contacts.lookups.all.contains(Self.address(499)), "The scroll never reached the last thread")
        #expect(contacts.lookups.all.count > 250, "Only \(contacts.lookups.all.count) photos were looked up")
        #expect(logoLookups.all.count >= 25, "Only \(logoLookups.all.count) logos were looked up")
        #expect(iconLookups.all.count >= 20, "Only \(iconLookups.all.count) icons were looked up")
        #expect(logoLookups.onMain == 0 && iconLookups.onMain == 0, "The store was read for a picture on the main thread")
        let cache = Mirror(reflecting: try #require(mail.domainIcons)).descendant("cache") as? RemoteImageCache
        let files = try await #require(cache).fileReads
        #expect(files.all >= 25, "Only \(files.all) picture files were read")
        #expect(files.onMain == 0, "A picture file was read on the main thread")
        #expect(TilePicture.runsOnMain.withLock { $0 } == 0, "A picture was looked at for a tile on the main thread")
        #expect(sites.requests.count == 25, "The scroll asked a site")
        #expect(records.lookups.all.count == 25, "The scroll looked a record up")
        #expect(records.lookups.onMain == 0, "A record was looked up on the main thread")
    }

    /// A sync brought mail from 30 companies, and then 30 more came with nothing to say so. Scrolling past all of it and
    /// back, and searching for the newer mail, asks only the 30 main domains the sync led to (decision 0157).
    @Test func scrollingAndSearchingStartNoLookup() async throws {
        let store = try MailStore.inMemory()
        let folder = FileManager.default.temporaryDirectory.appending(path: "AvatarScroll-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try store.replaceSendAs([SendAsAddress(address: "sam@own.example", isPrimary: true, isDefault: true)])
        func add(_ numbers: Range<Int>, _ word: String) throws {
            try store.apply(SyncBatch(messages: numbers.map { number in
                Message(
                    id: "m\(number)", threadID: "t\(number)",
                    internalDate: Date(timeIntervalSince1970: 1_797_000_000 - Double(number) * 60),
                    labelIDs: [PillarStore.Label.inboxID], snippet: "",
                    headers: MessageHeaders(
                        subject: "\(word) \(number)",
                        from: EmailAddress(name: "Person \(number)", address: "news@mail.firm\(number).example")),
                    dmarcVerdict: .pass)
            }, historyID: "100"))
        }
        try add(0..<30, "Synced")
        let sites = RecordingSites { _ in .image(TestIcon.png(64, 64)) }
        let icons = DomainIcons(store: store, fetcher: DomainIconFetcher(transport: sites), folder: folder, isOnline: { true })
        icons.isActive = true
        icons.inboxChanged()
        let asked = (0..<30).map { "https://firm\($0).example/apple-touch-icon.png" }.sorted()
        try await wait("the sync's lookups", seen: { "Asked \(sites.urls)" }) { sites.requests.count == 30 }
        #expect(sites.urls.sorted() == asked)

        try add(30..<60, "Later")
        let contacts = WatchedContacts()
        let mail = MailModel(
            store: store, syncer: ScriptedSyncer(), attachments: FakeAttachmentCache(), sender: FakeMailSender(),
            drafts: .temporary(), contacts: contacts, domainIcons: icons)
        let host = try ImageHost()
        defer { host.close() }
        host.window.rootViewController = UIHostingController(rootView: NavigationStack { InboxView(mail: mail) }
            .environment(\.scenePhase, .active)
            .environment(\.contactPhotos, mail.contactPhotos).environment(\.domainIcons, mail.domainIcons))
        host.window.layoutIfNeeded()
        let list = try #require(Self.scrollView(in: host.window), "The inbox has no list")
        let last = "news@mail.firm59.example"
        let deadline = ContinuousClock.now + .seconds(60)
        while !contacts.lookups.all.contains(last), ContinuousClock.now < deadline {
            let end = list.contentSize.height + list.adjustedContentInset.bottom - list.bounds.height
            list.contentOffset.y = min(end, list.contentOffset.y + list.bounds.height / 2)
            list.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(contacts.lookups.all.contains(last), "The scroll never reached the last thread")
        list.contentOffset.y = -list.adjustedContentInset.top
        list.layoutIfNeeded()

        mail.search.setEditing(true)
        mail.search.text = "Later"
        try await wait("the search") { mail.search.results.count == 30 }
        // Long enough for a request that shouldn't happen to have happened.
        try await Task.sleep(for: .milliseconds(500))
        #expect(sites.urls.sorted() == asked)
        #expect(try await store.reader.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM openedDomain") } == 0)
    }

    private static func address(_ number: Int) -> String { "person\(number)@company\(number % 25).example" }

    private static func scrollView(in view: UIView) -> UIScrollView? {
        (view as? UICollectionView) ?? view.subviews.lazy.compactMap(scrollView).first
    }
}

/// Lookups as they were made, and how many of them on the main thread.
private final class Lookups: Sendable {
    private let state = Mutex<(all: [String], onMain: Int)>(([], 0))

    var all: [String] { state.withLock { $0.all } }
    var onMain: Int { state.withLock { $0.onMain } }

    func record(_ what: String) {
        let isMain = Thread.isMainThread
        state.withLock {
            $0.all.append(what)
            if isMain { $0.onMain += 1 }
        }
    }
}

/// The records of the scroll's companies, of which the first five publish a logo.
private final class FiveLogos: CompanyLogoRecords {
    let lookups = Lookups()

    func logoURL(for mainDomain: String) async throws -> URL? {
        lookups.record(mainDomain)
        return (0..<5).contains { mainDomain == "company\($0).example" }
            ? URL(string: "https://files.example.com/\(mainDomain).svg") : nil
    }
}

/// An allowed Contacts with no photos, which notes each address it is asked for.
private final class WatchedContacts: ContactsProviding {
    let lookups = Lookups()

    var access: ContactsAccess { .allowed }
    func requestAccess() async -> ContactsAccess { access }
    func people(matching text: String) async -> [RecipientSuggestion] { [] }
    func changes() -> AsyncStream<Void> { AsyncStream { _ in } }

    func photo(for address: String) async -> Data? {
        lookups.record(address)
        return nil
    }
}
