import GRDB
import PillarAvatars
import PillarContacts
import PillarStore
import PillarSync
import SwiftUI
import Synchronization
import Testing
import UIKit
@testable import Pillar

/// The avatars of a long inbox as it scrolls.
@MainActor
@Suite(.timeLimit(.minutes(2)))
struct AvatarScrollTests {
    /// 500 threads, each from another person, at 25 companies whose icons an earlier launch left on disk. Scrolling from
    /// the first to the last looks their photos up, looks their icons up in the store and on disk, never on the main
    /// thread, and asks no company's site. `NewestFirstReadsTests` has that `LiveContacts` reads photos on a queue of
    /// their own.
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
        let sites = RecordingSites { _ in .image(TestIcon.png(64, 64)) }
        func icons() -> DomainIcons {
            DomainIcons(store: store, fetcher: DomainIconFetcher(transport: sites),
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
            "\(try store.picturesFound()) of 25 icons, from \(sites.requests.count) requests, in \(ContinuousClock.now - start)",
            named: "avatar-scroll-icons.txt")
        try #require(try store.picturesFound() == 25)
        #expect(sites.requests.count == 25)

        // The store runs a synchronous read on its caller's thread, so the trace sees which one asked.
        let storeLookups = Lookups()
        try await store.reader.read { db in
            db.trace { event in
                if "\(event)".contains("SELECT iconHost FROM") { storeLookups.record("") }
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
        for _ in 0..<2_000 where !contacts.lookups.all.contains(Self.address(499)) {
            let end = list.contentSize.height + list.adjustedContentInset.bottom - list.bounds.height
            list.contentOffset.y = min(end, list.contentOffset.y + list.bounds.height / 2)
            list.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(contacts.lookups.all.contains(Self.address(499)), "The scroll never reached the last thread")
        #expect(contacts.lookups.all.count > 250, "Only \(contacts.lookups.all.count) photos were looked up")
        #expect(storeLookups.all.count >= 25, "Only \(storeLookups.all.count) icons were looked up")
        #expect(storeLookups.onMain == 0, "The store was read for an icon on the main thread")
        let cache = Mirror(reflecting: try #require(mail.domainIcons)).descendant("cache") as? RemoteImageCache
        let files = try await #require(cache).fileReads
        #expect(files.all >= 25, "Only \(files.all) icon files were read")
        #expect(files.onMain == 0, "An icon file was read on the main thread")
        #expect(sites.requests.count == 25, "The scroll asked a site")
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
