import Foundation
import GRDB
@testable import PillarStore
import Testing
@testable import PillarSync

/// Gmail's search for the All Mail switch, and the fetch of one thread opened from its results (FR-29,
/// decision 0070).
@Suite(.timeLimit(.minutes(10)))
struct GmailSearchTests {
    /// A mailbox with two inbox threads, synced, and an archived thread the store never held: two messages, the
    /// newer one from Bruno and unread, plus a trashed reply that doesn't show.
    private func setUp() async throws -> (FakeGmail, MailStore) {
        let gmail = FakeGmail()
        gmail.add("m1", thread: "t-inbox", minutes: 10, subject: "Coast trip", labels: [Label.inboxID])
        gmail.add("m2", thread: "t-other", minutes: 20, subject: "Garden club", labels: [Label.inboxID])
        let store = try MailStore.inMemory()
        try await SyncEngine(client: gmail.client(), store: store).sync()
        gmail.add("a1", thread: "t-archived", minutes: 30, subject: "Coast trip tickets", labels: [], text: "Platform 3")
        gmail.add("a2", thread: "t-archived", minutes: 40, from: FakeGmail.bruno, subject: "Re: Coast trip tickets",
                  labels: [Label.unreadID])
        gmail.add("a3", thread: "t-archived", minutes: 50, from: FakeGmail.me, subject: "Re: Coast trip tickets",
                  labels: [Label.trashID])
        gmail.clearCalls()
        return (gmail, store)
    }

    private func inbox(_ store: MailStore) throws -> [InboxThread] {
        try store.reader.read(InboxThread.fetchInbox)
    }

    /// FR-29: a thread the store holds shows the store's row, with no call; one it doesn't is a row from Gmail's
    /// metadata, summarised from the messages it shows, at one `threads.get` (metadata) each. Newest first.
    @Test func searchMergesStoredRowsAndGmailRowsNewestFirst() async throws {
        let (gmail, store) = try await setUp()

        let page = try await GmailThreadSearch(client: gmail.client(), store: store).page(matching: "coast trip")
        let rows = page.threads
        #expect(page.nextPageToken == nil)

        #expect(rows.map(\.id) == ["t-archived", "t-inbox"])
        let archived = try #require(rows.first)
        #expect(archived.subject == "Coast trip tickets")
        #expect(archived.senderNames == ["Ada Fernsby", "Bruno Quill"])
        #expect(archived.messageCount == 2 && archived.isUnread)
        #expect(archived.snippet == "Text of a2")
        #expect(rows.last == (try store.threadRows(ids: ["t-inbox"])).first)
        let calls = gmail.calls
        #expect(calls.map(\.path) == ["threads", "threads/t-archived"])
        #expect(calls[0].query["q"] == "coast trip" && calls[0].query["maxResults"] == "20")
        #expect(calls[1].query["format"] == "metadata")
        // Nothing is stored by a search.
        #expect(try store.threadRows(ids: ["t-archived"]).isEmpty)
    }

    /// A row from Gmail's metadata tells the account's own reply by the stored send-as addresses (decision 0098).
    @Test func aGmailRowsAvatarSenderIsNotTheAccountsOwnReply() async throws {
        let (gmail, store) = try await setUp()
        try store.replaceSendAs([SendAsAddress(address: FakeGmail.me.address, isPrimary: true)])
        gmail.add("a4", thread: "t-archived", minutes: 60, from: FakeGmail.me, subject: "Re: Coast trip tickets", labels: [])

        let page = try await GmailThreadSearch(client: gmail.client(), store: store).page(matching: "coast trip")
        let archived = try #require(page.threads.first { $0.id == "t-archived" })
        #expect(archived.snippet == "Text of a4")
        #expect(archived.avatarSender == FakeGmail.bruno)
    }

    @Test func searchFetchesARemotelyRestoredThreadWithNoCachedVisibleMessages() async throws {
        let (gmail, store) = try await setUp()
        gmail.add("restored", thread: "t-restored", minutes: 30, subject: "Restored ticket", labels: [Label.trashID])
        try await ThreadFetcher(client: gmail.client(), store: store).fetch(threadID: "t-restored")
        #expect(try store.inboxStates(threadIDs: ["t-restored"]) == ["t-restored": false])
        #expect(try store.threadRows(ids: ["t-restored"]).isEmpty)
        gmail.removeLabels([Label.trashID], from: "restored")
        gmail.clearCalls()

        let page = try await GmailThreadSearch(client: gmail.client(), store: store).page(matching: "restored")
        #expect(page.threads.contains { $0.id == "t-restored" })
        #expect(gmail.calls.contains { $0.path == "threads/t-restored" && $0.query["format"] == "metadata" })
    }

    @Test func searchMasksQueuedAndDeliveredTrashTargetsButShowsARemoteReply() async throws {
        let (gmail, store) = try await setUp()
        let search = GmailThreadSearch(client: gmail.client(), store: store)
        let id = try #require(try store.trash(threadID: "t-inbox", accountID: "fixture"))
        #expect(try await search.page(matching: "coast").threads.map(\.id) == ["t-archived"])
        try store.markArchivesDelivered(ids: [id], accountID: "fixture")
        #expect(try await search.page(matching: "coast").threads.map(\.id) == ["t-archived"])

        gmail.add("reply", thread: "t-inbox", minutes: 50, subject: "Re: Coast trip")
        let page = try await search.page(matching: "coast")
        let thread = try #require(page.threads.first { $0.id == "t-inbox" })
        #expect(thread.subject == "Re: Coast trip")
        #expect(thread.messageCount == 1)
    }

    /// A thread Gmail lists but then answers 404 for is left out, and an error from the listing is passed on.
    @Test func searchSkipsAThreadGoneSinceItWasListedAndPassesErrorsOn() async throws {
        let (gmail, store) = try await setUp()
        let search = GmailThreadSearch(client: gmail.client(), store: store)
        gmail.onCall("threads/t-archived") { gmail.delete("a1"); gmail.delete("a2"); gmail.delete("a3") }
        #expect(try await search.page(matching: "coast").threads.map(\.id) == ["t-inbox"])

        gmail.goOffline()
        await #expect(throws: URLError.self) { try await search.page(matching: "coast") }
    }

    /// FR-29: a page names Gmail's next page, and asking for that token returns the next threads, at one more
    /// `threads.list` with the token, and rows as the first page's.
    @Test func searchPagesOnWithGmailsToken() async throws {
        let (gmail, store) = try await setUp()
        let search = GmailThreadSearch(client: gmail.client(), store: store, maxResults: 1)

        let first = try await search.page(matching: "coast")
        #expect(first.threads.map(\.id) == ["t-archived"])
        let token = try #require(first.nextPageToken)
        let second = try await search.page(matching: "coast", pageToken: token)
        #expect(second.threads.map(\.id) == ["t-inbox"])
        #expect(second.nextPageToken == nil)

        let lists = gmail.calls.filter { $0.path == "threads" }
        #expect(lists.map { $0.query["pageToken"] } == [nil, token])
        #expect(lists.allSatisfy { $0.query["q"] == "coast" })
    }

    /// FR-29: opening a result the store doesn't hold fetches the thread whole (`threads.get`, full) and stores it
    /// in one transaction, out of the inbox, with a body for each message it shows. The inbox is unchanged.
    @Test func fetchStoresAnArchivedThreadWholeOutOfTheInbox() async throws {
        let (gmail, store) = try await setUp()
        let before = try inbox(store)

        try await ThreadFetcher(client: gmail.client(), store: store).fetch(threadID: "t-archived")

        #expect(gmail.calls.map(\.path) == ["threads/t-archived"])
        #expect(gmail.calls.first?.query["format"] == "full")
        #expect(try inbox(store) == before)
        #expect(try store.inboxStates(threadIDs: ["t-archived"]) == ["t-archived": false])
        #expect(try store.messageIDs(inThreads: ["t-archived"])["t-archived"] == ["a1", "a2", "a3"])
        #expect(try store.bodyParts(messageID: "a1").first?.text == "Platform 3")
        #expect(try !store.bodyParts(messageID: "a2").isEmpty)
        #expect(try store.bodyParts(messageID: "a3").isEmpty, "A trashed message's body was stored")
        // Found by the store's own All Mail search from now on, and not by the inbox's.
        #expect(try store.search("platform", scope: .everythingStored).map(\.id) == ["t-archived"])
        #expect(try store.search("platform", scope: .inbox).isEmpty)

        // A sync afterwards keeps it out of the inbox, and the inbox whole.
        try await SyncEngine(client: gmail.client(), store: store).sync()
        #expect(try inbox(store).map(\.id) == before.map(\.id))
    }

    /// The fetched copy enters the inbox only when Gmail says it is in the inbox: then it is whole.
    @Test func fetchPutsAThreadInTheInboxOnlyWhenGmailHasItThere() async throws {
        let (gmail, store) = try await setUp()
        gmail.addLabels([Label.inboxID], to: "a2")

        try await ThreadFetcher(client: gmail.client(), store: store).fetch(threadID: "t-archived")

        #expect(try inbox(store).map(\.id) == ["t-archived", "t-other", "t-inbox"])
        #expect(try !store.bodyParts(messageID: "a1").isEmpty && !store.bodyParts(messageID: "a2").isEmpty)
    }

    /// A stored out-of-inbox thread opened again is refreshed: the stored copy is replaced, messages Gmail no
    /// longer has are deleted, and a 404 deletes the whole copy and is passed on. A failure changes nothing.
    @Test func fetchRefreshesAStoredCopyAndA404DeletesIt() async throws {
        let (gmail, store) = try await setUp()
        let fetcher = ThreadFetcher(client: gmail.client(), store: store)
        try await fetcher.fetch(threadID: "t-archived")

        gmail.delete("a1")
        gmail.add("a4", thread: "t-archived", minutes: 60, subject: "Re: Coast trip tickets", labels: [])
        try await fetcher.fetch(threadID: "t-archived")
        #expect(try store.messageIDs(inThreads: ["t-archived"])["t-archived"] == ["a2", "a3", "a4"])
        #expect(try !store.bodyParts(messageID: "a4").isEmpty)

        gmail.goOffline()
        await #expect(throws: URLError.self) { try await fetcher.fetch(threadID: "t-archived") }
        #expect(try store.messageIDs(inThreads: ["t-archived"])["t-archived"] == ["a2", "a3", "a4"])

        gmail.goOnline()
        for id in ["a2", "a3", "a4"] { gmail.delete(id) }
        await #expect(throws: GmailError.notFound) { try await fetcher.fetch(threadID: "t-archived") }
        #expect(try store.messageIDs(inThreads: ["t-archived"]).isEmpty)
        #expect(try inbox(store).map(\.id) == ["t-other", "t-inbox"])
    }

    /// A sync that stores the thread while the fetch waits for Gmail's answer wins: the fetch's older copy isn't
    /// written over it, the reply the sync stored survives, the thread stays in the inbox, and the fetch stores
    /// Gmail's current copy instead.
    @Test func aSyncDuringTheFetchIsNotUndone() async throws {
        let (gmail, store) = try await setUp()
        let engine = SyncEngine(client: gmail.client(), store: store)
        let fetcher = ThreadFetcher(client: gmail.client(), store: store)
        try await fetcher.fetch(threadID: "t-archived")

        // The fetch's `threads.get` is answered with {a1, a2, a3}, then held before it reaches the fetcher.
        let hold = gmail.hold("threads/t-archived")
        let fetch = Task { try await fetcher.fetch(threadID: "t-archived") }
        await hold.arrived()
        // Meanwhile a reply arrives in the inbox, and a sync stores the thread whole, in the inbox, with it.
        gmail.add("a5", thread: "t-archived", minutes: 70, from: FakeGmail.bruno, subject: "Re: Coast trip tickets",
                  labels: [Label.inboxID, Label.unreadID])
        try await engine.sync()
        #expect(try store.messageIDs(inThreads: ["t-archived"])["t-archived"] == ["a1", "a2", "a3", "a5"])
        hold.open()
        try await fetch.value

        #expect(try store.messageIDs(inThreads: ["t-archived"])["t-archived"] == ["a1", "a2", "a3", "a5"])
        #expect(try !store.bodyParts(messageID: "a5").isEmpty)
        #expect(try inbox(store).map(\.id) == ["t-archived", "t-other", "t-inbox"])
        #expect(gmail.calls.filter { $0.path == "threads/t-archived" && $0.query["format"] == "full" }.count == 4,
                "Expected the first fetch, the held one, the sync's and the fetch's second")

        // A sync afterwards changes nothing.
        try await engine.sync()
        #expect(try inbox(store).map(\.id) == ["t-archived", "t-other", "t-inbox"])
    }

    /// A label listing can delete message labels after history replay. An older held thread response must not
    /// restore that deleted label; it is fetched again, just as after an `apply` during the request.
    @Test func aLabelRemovedDuringTheFetchIsNotRestored() async throws {
        let (gmail, store) = try await setUp()
        gmail.addLabels(["Label_old"], to: "a1")
        let fetcher = ThreadFetcher(client: gmail.client(), store: store)
        try await fetcher.fetch(threadID: "t-archived")
        func hasOldLabel() throws -> Bool {
            try store.reader.read { db in
                try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM messageLabel WHERE messageId = 'a1' AND labelId = 'Label_old')") ?? false
            }
        }
        #expect(try hasOldLabel())

        let hold = gmail.hold("threads/t-archived")
        let fetch = Task { try await fetcher.fetch(threadID: "t-archived") }
        await hold.arrived()
        gmail.removeLabels(["Label_old"], from: "a1")
        try store.replaceLabels([])
        hold.open()
        try await fetch.value

        #expect(try !hasOldLabel())
        #expect(gmail.calls.filter { $0.path == "threads/t-archived" }.count == 3)
    }

    /// When the store changes under every attempt, the fetch stores nothing and says so.
    @Test func aFetchTheStoreKeepsChangingUnderGivesUp() async throws {
        let (gmail, store) = try await setUp()
        let fetcher = ThreadFetcher(client: gmail.client(), store: store, attempts: 2)
        for skip in 0..<2 {
            gmail.onCall("threads/t-archived", skipping: skip) {
                try? store.apply(SyncBatch(labelChanges: [LabelChange(messageID: "m1", added: [Label.unreadID])]))
            }
        }

        await #expect(throws: ThreadFetcher.StoreKeptChanging()) {
            try await fetcher.fetch(threadID: "t-archived")
        }
        #expect(try store.messageIDs(inThreads: ["t-archived"]).isEmpty)
    }
}
