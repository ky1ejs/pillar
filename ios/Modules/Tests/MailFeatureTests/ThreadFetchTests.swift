import Foundation
import PillarStore
import PillarSync
import Synchronization
import Testing
@testable import MailFeature

/// A thread fetch a test scripts: each call is counted, then fails with the next queued error or, with none queued,
/// stores Gmail's copy of the thread (`copy`) in one `MailStore.apply`, as `ThreadFetcher` does. A queued
/// `GmailError.notFound` first deletes the stored copy, as `ThreadFetcher` does.
private final class ScriptedFetcher: ThreadFetching {
    private let state = Mutex<(calls: [String], failures: [any Error])>(([], []))
    private let store: MailStore
    private let copy: [Message]

    init(store: MailStore, copy: [Message], failures: [any Error] = []) {
        self.store = store
        self.copy = copy
        state.withLock { $0.failures = failures }
    }

    var calls: [String] { state.withLock { $0.calls } }

    func fetchMissingVerdicts(threadID: String) async throws {}

    func fetch(threadID: String) async throws {
        let failure: (any Error)? = state.withLock { state in
            state.calls.append(threadID)
            return state.failures.isEmpty ? nil : state.failures.removeFirst()
        }
        if let failure {
            if case GmailError.notFound = failure {
                let stored = try store.messageIDs(inThreads: [threadID])[threadID] ?? []
                try store.apply(SyncBatch(deletedMessageIDs: Array(stored)))
            }
            throw failure
        }
        let messages = copy.filter { $0.threadID == threadID }
        try store.apply(SyncBatch(
            messages: messages,
            bodyParts: Dictionary(uniqueKeysWithValues: messages.map {
                ($0.id, [MessagePart(partID: "0", mimeType: "text/plain", text: "Body of \($0.id)", size: 10)])
            })))
    }
}

/// Made-up people on example.com: an inbox thread, an archived thread the store holds, and Gmail's copies, the
/// archived one with a reply the store lacks and one thread the store never held.
private enum FetchFixture {
    static let ines = EmailAddress(name: "Ines Varga", address: "ines@example.com")

    static func message(_ id: String, thread: String, minutes: Double, labels: Set<String> = []) -> Message {
        Message(id: id, threadID: thread, internalDate: Date(timeIntervalSince1970: 1_797_000_000 + minutes * 60),
                labelIDs: labels, snippet: "Snippet of \(id)", headers: MessageHeaders(subject: "Subject of \(thread)", from: ines))
    }

    static func store() throws -> MailStore {
        let store = try MailStore.inMemory()
        try store.apply(SyncBatch(
            messages: [
                message("i1", thread: "t-inbox", minutes: 10, labels: [Label.inboxID]),
                message("a1", thread: "t-archived", minutes: 20),
            ],
            historyID: "100"))
        return store
    }

    /// What Gmail has: the archived thread with a reply, and a thread the store never held.
    static let gmail = [
        message("a1", thread: "t-archived", minutes: 20),
        message("a2", thread: "t-archived", minutes: 25),
        message("p1", thread: "t-pottery", minutes: 5),
    ]
}

/// Waits, a turn of the main actor at a time, until `condition` holds or 30 seconds pass.
@MainActor
private func waitUntil(_ condition: () -> Bool) async {
    let deadline = ContinuousClock.now + .seconds(30)
    while !condition(), ContinuousClock.now < deadline {
        try? await Task.sleep(for: .milliseconds(10))
    }
}

/// Opening a search result out of the inbox (FR-29, decision 0070): fetched from Gmail and stored as it opens.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct ThreadFetchTests {
    private func model(_ id: String, _ store: MailStore, _ fetcher: ScriptedFetcher?) -> ThreadModel {
        ThreadModel(threadID: id, store: store, attachments: FakeAttachmentCache(), fetcher: fetcher)
    }

    /// FR-29: a result the store doesn't hold is fetched, stored and shown; the inbox is unchanged.
    @Test func aThreadTheStoreDoesntHoldIsFetchedAndShown() async throws {
        let store = try FetchFixture.store()
        let mail = MailModel(store: store, syncer: ScriptedSyncer())
        let inboxBefore = mail.threads
        let fetcher = ScriptedFetcher(store: store, copy: FetchFixture.gmail)
        let thread = model("t-pottery", store, fetcher)
        #expect(thread.messages.isEmpty)

        await thread.fetchIfOutOfInbox()

        #expect(fetcher.calls == ["t-pottery"])
        await waitUntil { !thread.messages.isEmpty }
        #expect(thread.messages.map(\.id) == ["p1"])
        #expect(thread.messages.first?.bodyParts.first?.text == "Body of p1")
        #expect(thread.fetchState == .idle)
        try await Task.sleep(for: .milliseconds(50))
        #expect(mail.threads == inboxBefore && mail.threads.map(\.id) == ["t-inbox"])
    }

    /// A failed fetch of a thread the store doesn't hold says why, with a retry that tries again.
    @Test func aFailedFetchOfAThreadNotHeldOffersARetry() async throws {
        let store = try FetchFixture.store()
        let fetcher = ScriptedFetcher(store: store, copy: FetchFixture.gmail, failures: [URLError(.notConnectedToInternet)])
        let thread = model("t-pottery", store, fetcher)

        await thread.fetchIfOutOfInbox()
        guard case .failed(let message) = thread.fetchState else {
            Issue.record("Expected a failure, got \(thread.fetchState)")
            return
        }
        #expect(message.contains("Gmail can't be reached"))
        #expect(thread.messages.isEmpty)

        await thread.retry()
        #expect(fetcher.calls == ["t-pottery", "t-pottery"])
        #expect(thread.fetchState == .idle)
        await waitUntil { !thread.messages.isEmpty }
        #expect(thread.messages.map(\.id) == ["p1"])
    }

    /// Exhausting the fetcher's store-conflict retries explains the sync conflict and allows another fetch.
    @Test func aStoreThatKeptChangingOffersADistinctRetry() async throws {
        let store = try FetchFixture.store()
        let fetcher = ScriptedFetcher(
            store: store, copy: FetchFixture.gmail, failures: [ThreadFetcher.StoreKeptChanging()])
        let thread = model("t-pottery", store, fetcher)

        await thread.fetchIfOutOfInbox()
        #expect(thread.fetchState == .failed(
            "Mail kept changing while this conversation was loading. Try again once the sync finishes."))
        #expect(thread.messages.isEmpty)

        await thread.retry()
        #expect(fetcher.calls == ["t-pottery", "t-pottery"])
        #expect(thread.fetchState == .idle)
        await waitUntil { !thread.messages.isEmpty }
        #expect(thread.messages.map(\.id) == ["p1"])
    }

    /// A thread Gmail no longer has says so.
    @Test func aThreadGoneFromGmailSaysSo() async throws {
        let store = try FetchFixture.store()
        let thread = model("t-pottery", store, ScriptedFetcher(store: store, copy: [], failures: [GmailError.notFound]))
        await thread.fetchIfOutOfInbox()
        #expect(thread.fetchState == .failed("This conversation is no longer in Gmail."))
    }

    /// A stored out-of-inbox thread that Gmail answers 404 for says it is no longer in Gmail, though the stored
    /// copy still shows when the fetch returns, before the observation delivers its deletion.
    @Test func aStoredThreadGoneFromGmailSaysSo() async throws {
        let store = try FetchFixture.store()
        let thread = model("t-archived", store, ScriptedFetcher(store: store, copy: [], failures: [GmailError.notFound]))
        #expect(thread.messages.map(\.id) == ["a1"])

        await thread.fetchIfOutOfInbox()

        #expect(thread.fetchState == .failed("This conversation is no longer in Gmail."))
        await waitUntil { thread.messages.isEmpty }
        #expect(thread.messages.isEmpty)
        #expect(thread.fetchState == .failed("This conversation is no longer in Gmail."))
    }

    /// A stored out-of-inbox thread is refreshed as it opens, with a connection: Gmail's reply the store lacked
    /// shows. It shows from the store meanwhile.
    @Test func aStoredArchivedThreadIsRefreshedWithAConnection() async throws {
        let store = try FetchFixture.store()
        let fetcher = ScriptedFetcher(store: store, copy: FetchFixture.gmail)
        let thread = model("t-archived", store, fetcher)
        #expect(thread.messages.map(\.id) == ["a1"])

        await thread.fetchIfOutOfInbox()

        #expect(fetcher.calls == ["t-archived"])
        await waitUntil { thread.messages.count == 2 }
        #expect(thread.messages.map(\.id) == ["a1", "a2"])
        #expect(try store.inboxStates(threadIDs: ["t-archived"]) == ["t-archived": false])
    }

    /// With no connection, a stored out-of-inbox thread opens from the store as it is, with no error.
    @Test func aStoredArchivedThreadOpensAsItIsOffline() async throws {
        let store = try FetchFixture.store()
        let fetcher = ScriptedFetcher(store: store, copy: FetchFixture.gmail, failures: [URLError(.notConnectedToInternet)])
        let thread = model("t-archived", store, fetcher)

        await thread.fetchIfOutOfInbox()

        #expect(fetcher.calls == ["t-archived"])
        #expect(thread.fetchState == .idle)
        #expect(thread.messages.map(\.id) == ["a1"])
        // Once per opening: appearing again doesn't fetch again.
        await thread.fetchIfOutOfInbox()
        #expect(fetcher.calls.count == 1)
    }

    /// An inbox thread, which sync keeps current, isn't fetched; nor is a thread opened from the inbox.
    @Test func anInboxThreadOrOneOpenedFromTheInboxIsNotFetched() async throws {
        let store = try FetchFixture.store()
        let fetcher = ScriptedFetcher(store: store, copy: FetchFixture.gmail)
        await model("t-inbox", store, fetcher).fetchIfOutOfInbox()
        await model("t-archived", store, nil).fetchIfOutOfInbox()
        #expect(fetcher.calls.isEmpty)
    }
}
