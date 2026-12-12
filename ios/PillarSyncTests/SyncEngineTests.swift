import Foundation
import GRDB
import PillarStore
import Testing
@testable import PillarSync

@Suite(.timeLimit(.minutes(1)))
struct SyncEngineTests {
    /// A fake mailbox of five inbox threads (t1 has two messages, one with an HTML part) and one sent-only thread,
    /// and an engine on an empty store with pages of two.
    private func setUp() -> (FakeGmail, MailStore, SyncEngine) {
        let gmail = FakeGmail()
        gmail.add("m1", thread: "t1", minutes: 1, subject: "Lunch on Friday", html: "<p>Text of m1</p>")
        gmail.add("m1b", thread: "t1", minutes: 2, from: FakeGmail.me, labels: ["SENT"])
        for index in 2...5 {
            gmail.add("m\(index)", thread: "t\(index)", minutes: index * 10, from: FakeGmail.bruno, subject: "Plan \(index)")
        }
        gmail.add("s1", thread: "sent", minutes: 3, from: FakeGmail.me, labels: ["SENT"])
        let store = try! MailStore.inMemory()
        return (gmail, store, SyncEngine(client: gmail.client(), store: store, pageSize: 2))
    }

    private func inbox(_ store: MailStore) throws -> [String] {
        try store.reader.read { db in try String.fetchAll(db, sql: "SELECT id FROM thread WHERE isInInbox = 1 ORDER BY id") }
    }

    private func storedMessageIDs(_ store: MailStore) throws -> [String] {
        try store.reader.read { db in try String.fetchAll(db, sql: "SELECT id FROM message ORDER BY id") }
    }

    private func ids(_ store: MailStore, thread: String) throws -> [String] {
        try store.reader.read { db in
            try String.fetchAll(db, sql: "SELECT id FROM message WHERE threadId = ? ORDER BY internalDate, id", arguments: [thread])
        }
    }

    private func labels(_ store: MailStore, message: String) throws -> [String] {
        try store.reader.read { db in
            try String.fetchAll(db, sql: "SELECT labelId FROM messageLabel WHERE messageId = ?", arguments: [message])
        }
    }

    private func rowCounts(_ store: MailStore, _ tables: [String]) throws -> [Int] {
        try store.reader.read { db in
            try tables.map { try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \($0)") ?? -1 }
        }
    }

    // MARK: FR-31

    @Test func firstSyncIsAFullSyncWithBodiesAndTheHistoryID() async throws {
        let (gmail, store, engine) = setUp()

        #expect(try await engine.sync() == .full)

        #expect(try inbox(store) == ["t1", "t2", "t3", "t4", "t5"])
        #expect(try storedMessageIDs(store) == ["m1", "m1b", "m2", "m3", "m4", "m5"])
        #expect(try store.historyID() == String(gmail.historyID))
        #expect(try store.bodyParts(messageID: "m1") == [
            MessagePart(partID: "0", mimeType: "text/plain", text: "Text of m1", size: 10),
            MessagePart(partID: "1", mimeType: "text/html", text: "<p>Text of m1</p>", size: 17),
        ])
        #expect(try store.bodyParts(messageID: "m1b").map(\.text) == ["Text of m1b"])
        let labels = try await MailStore.labels.values(in: store.reader).first { _ in true } ?? []
        #expect(labels.map(\.id).contains("Label_1"))

        let paths = gmail.calls.map(\.path)
        #expect(paths.filter { $0 == "threads" }.count == 3)
        // The listing, each thread whole, and one history call replaying changes made while it listed (none).
        #expect(Set(paths) == ["profile", "labels", "threads", "threads/t1", "threads/t2", "threads/t3", "threads/t4", "threads/t5", "history"])
        #expect(gmail.calls.filter { $0.path.hasPrefix("threads/") }.allSatisfy { $0.query["format"] == "full" })
        #expect(paths.last == "history")
        #expect(gmail.calls.filter { $0.path == "threads" }.map { $0.query["pageToken"] } == [nil, "2", "4"])
    }

    @Test func laterSyncReadsHistoryAndFetchesOnlyChangedMessages() async throws {
        let (gmail, store, engine) = setUp()
        try await engine.sync()
        gmail.clearCalls()

        gmail.add("m6", thread: "t6", minutes: 100, subject: "New plan")   // messagesAdded
        gmail.add("m2b", thread: "t2", minutes: 101)                       // a reply in a stored thread
        gmail.archive(thread: "t3")                                        // labelsRemoved INBOX, elsewhere
        gmail.addLabels(["Label_1"], to: "m4")                             // labelsAdded
        gmail.removeLabels([Label.unreadID], from: "m5")                   // labelsRemoved
        gmail.delete("m1b")                                                // messagesDeleted

        #expect(try await engine.sync() == .incremental)

        // Only history and fetches of what changed: the reply by itself, and the new thread whole (threads.get,
        // since the store holds whole threads). No listing, profile or labels.
        let calls = gmail.calls
        #expect(calls.allSatisfy { $0.path == "history" || $0.path.hasPrefix("messages/") || $0.path.hasPrefix("threads/") })
        #expect(calls.filter { $0.path.hasPrefix("messages/") }.map { "\($0.path) \($0.query["format"] ?? "")" }
            == ["messages/m2b full"])
        #expect(calls.map(\.path).filter { $0.hasPrefix("threads/") } == ["threads/t6"])
        #expect(calls.filter { $0.path == "history" }.allSatisfy { $0.query["startHistoryId"] == "1007" })

        #expect(try inbox(store) == ["t1", "t2", "t4", "t5", "t6"])
        #expect(try storedMessageIDs(store) == ["m1", "m2", "m2b", "m3", "m4", "m5", "m6"])
        #expect(try store.bodyParts(messageID: "m6").map(\.text) == ["Text of m6"])
        let m4 = try await MailStore.thread(id: "t4").values(in: store.reader).first { _ in true }
        #expect(m4?.first?.labelIDs == [Label.inboxID, Label.unreadID, "Label_1"])
        let m5 = try await MailStore.thread(id: "t5").values(in: store.reader).first { _ in true }
        #expect(m5?.first?.isUnread == false)
        #expect(try store.historyID() == String(gmail.historyID))

        // Nothing changed since: one history call and no fetches.
        gmail.clearCalls()
        #expect(try await engine.sync() == .incremental)
        #expect(gmail.calls.map(\.path) == ["history"])
    }

    @Test func mailMovedBackToTheInboxIsFetchedWhenTheStoreLacksIt() async throws {
        let (gmail, store, engine) = setUp()
        try await engine.sync()
        gmail.addLabels([Label.inboxID], to: "s1")
        try await engine.sync()
        #expect(try inbox(store).contains("sent"))
    }

    // MARK: Whole threads (FR-20) and inbox mail only

    @Test func aReplyToAnArchivedThreadTheStoreLacksBringsTheWholeThread() async throws {
        let (gmail, store, engine) = setUp()
        gmail.add("a1", thread: "arch", minutes: 0, subject: "Old plan", labels: [])
        try await engine.sync()
        #expect(try !storedMessageIDs(store).contains("a1"))

        gmail.add("a2", thread: "arch", minutes: 600, from: FakeGmail.bruno, subject: "Old plan")
        gmail.clearCalls()
        #expect(try await engine.sync() == .incremental)

        #expect(gmail.calls.map(\.path).filter { $0 != "history" } == ["threads/arch"])
        let thread = try await MailStore.thread(id: "arch").values(in: store.reader).first { _ in true }
        #expect(thread?.map(\.id) == ["a1", "a2"])
        #expect(try inbox(store).contains("arch"))
        #expect(try store.bodyParts(messageID: "a1").map(\.text) == ["Text of a1"])
    }

    @Test func fetchesBodiesOnlyForInboxMail() async throws {
        let (gmail, store, engine) = setUp()
        try await engine.sync()
        gmail.archive(thread: "t3")
        try await engine.sync()
        gmail.clearCalls()

        gmail.add("sp1", thread: "spam1", minutes: 700, labels: ["SPAM"])        // spam in a new thread
        gmail.add("f1", thread: "filtered", minutes: 701, labels: ["Label_1"])   // filtered past the inbox
        gmail.add("sp2", thread: "t1", minutes: 702, labels: ["SPAM"])           // spam in an inbox thread
        gmail.add("m3b", thread: "t3", minutes: 703, from: FakeGmail.me, labels: ["SENT"]) // archived thread
        gmail.add("m2b", thread: "t2", minutes: 704)                             // inbox reply
        try await engine.sync()

        // Mail outside the inbox isn't fetched at all; a hidden message in an inbox thread only as metadata.
        let fetches = gmail.calls.filter { $0.path != "history" }.map { "\($0.path) \($0.query["format"] ?? "")" }
        #expect(fetches.sorted() == ["messages/m2b full", "messages/sp2 metadata"])
        let stored = try storedMessageIDs(store)
        #expect(!stored.contains("sp1") && !stored.contains("f1") && !stored.contains("m3b"))
        #expect(stored.contains("sp2"))
        #expect(try store.bodyParts(messageID: "sp2").isEmpty)
        #expect(try store.bodyParts(messageID: "m2b").map(\.text) == ["Text of m2b"])
    }

    // MARK: The invariant: a thread in the inbox is whole and current, with bodies

    @Test func anArchivedThreadThatWentStaleIsFetchedWholeWhenItReturns() async throws {
        let (gmail, store, engine) = setUp()
        gmail.add("m3a", thread: "t3", minutes: 31, from: FakeGmail.bruno)
        try await engine.sync()
        gmail.archive(thread: "t3")
        try await engine.sync()
        // While the history id goes stale, t3 loses m3 for good and gains a reply sent from Gmail's web client.
        gmail.delete("m3")
        gmail.add("m3b", thread: "t3", minutes: 33, from: FakeGmail.me, labels: ["SENT"])
        gmail.expireHistory()
        #expect(try await engine.sync() == .full)

        gmail.add("m3c", thread: "t3", minutes: 34, from: FakeGmail.bruno)
        #expect(try await engine.sync() == .incremental)
        #expect(try ids(store, thread: "t3") == ["m3a", "m3b", "m3c"])
        #expect(try store.bodyParts(messageID: "m3b").map(\.text) == ["Text of m3b"])
    }

    @Test func mailAddedToAnArchivedThreadGetsItsBodyWhenTheThreadReturns() async throws {
        let (gmail, store, engine) = setUp()
        try await engine.sync()
        gmail.archive(thread: "t3")
        try await engine.sync()
        gmail.add("m3b", thread: "t3", minutes: 31, from: FakeGmail.me, labels: ["SENT"])
        try await engine.sync()
        gmail.add("m3c", thread: "t3", minutes: 32, from: FakeGmail.bruno)
        gmail.clearCalls()
        try await engine.sync()

        #expect(gmail.calls.map(\.path).filter { $0 != "history" } == ["threads/t3"])
        #expect(try inbox(store).contains("t3"))
        #expect(try ids(store, thread: "t3") == ["m3", "m3b", "m3c"])
        #expect(try store.bodyParts(messageID: "m3b").map(\.text) == ["Text of m3b"])
    }

    @Test func anArchivedThreadMovedBackByALabelIsFetchedWhole() async throws {
        let (gmail, store, engine) = setUp()
        try await engine.sync()
        gmail.archive(thread: "t3")
        try await engine.sync()
        gmail.add("m3b", thread: "t3", minutes: 31, from: FakeGmail.me, labels: ["SENT"])   // not fetched
        try await engine.sync()
        #expect(try ids(store, thread: "t3") == ["m3"])

        gmail.addLabels([Label.inboxID], to: "m3")
        try await engine.sync()
        #expect(try inbox(store).contains("t3"))
        #expect(try ids(store, thread: "t3") == ["m3", "m3b"])
        #expect(try store.bodyParts(messageID: "m3b").map(\.text) == ["Text of m3b"])
    }

    @Test func anArchivedThreadBackInTheInboxWhileHistoryWasStaleIsFetchedWhole() async throws {
        let (gmail, store, engine) = setUp()
        try await engine.sync()
        gmail.archive(thread: "t3")
        try await engine.sync()
        gmail.add("m3b", thread: "t3", minutes: 31, from: FakeGmail.bruno)
        gmail.delete("m3")
        gmail.expireHistory()

        #expect(try await engine.sync() == .full)
        #expect(try inbox(store).contains("t3"))
        #expect(try ids(store, thread: "t3") == ["m3b"])
        #expect(try store.bodyParts(messageID: "m3b").map(\.text) == ["Text of m3b"])
    }

    @Test func aMessageTakenOutOfTheTrashGetsItsBody() async throws {
        let (gmail, store, engine) = setUp()
        try await engine.sync()
        gmail.add("m1c", thread: "t1", minutes: 5, labels: [Label.inboxID, Label.trashID])
        try await engine.sync()
        #expect(try store.bodyParts(messageID: "m1c").isEmpty)

        gmail.removeLabels([Label.trashID], from: "m1c")
        try await engine.sync()
        #expect(try store.bodyParts(messageID: "m1c").map(\.text) == ["Text of m1c"])
        #expect(try ids(store, thread: "t1") == ["m1", "m1b", "m1c"])
    }

    @Test func aFullSyncConfirmsAThreadItsListingMissedBeforeTakingItOutOfTheInbox() async throws {
        let (gmail, store, engine) = setUp()
        try await engine.sync()
        gmail.add("m3b", thread: "t3", minutes: 31)       // missed by the stale history
        gmail.archive(thread: "t4")
        gmail.expireHistory()
        gmail.hideFromListing("t3")                       // still in the inbox, but the listing skips it
        gmail.clearCalls()

        #expect(try await engine.sync() == .full)
        #expect(try inbox(store) == ["t1", "t2", "t3", "t5"])
        // t3 and t4 were confirmed with a metadata fetch; only t3, still in the inbox, was then fetched whole.
        let fetches = gmail.calls.filter { $0.path == "threads/t3" || $0.path == "threads/t4" }
            .map { "\($0.path) \($0.query["format"] ?? "")" }
        #expect(fetches.sorted() == ["threads/t3 full", "threads/t3 metadata", "threads/t4 metadata"])
        #expect(try ids(store, thread: "t3") == ["m3", "m3b"])
        #expect(try store.bodyParts(messageID: "m3b").map(\.text) == ["Text of m3b"])
    }

    @Test func aFirstSyncWhoseListingShiftsStillFindsEveryInboxThread() async throws {
        let (gmail, store, engine) = setUp()
        gmail.delay("threads/t2", by: 0.6)

        let running = Task { try await engine.sync() }
        try await Task.sleep(for: .milliseconds(300))
        // Page 1 (t1, t2) is being fetched. Archiving t1 shifts the offset listing, so page 2 skips t3.
        gmail.archive(thread: "t1")
        #expect(try await running.value == .full)

        #expect(try inbox(store) == ["t2", "t3", "t4", "t5"])
        #expect(gmail.calls.filter { $0.path == "threads" }.count > 3)
    }

    // MARK: Hard cases

    @Test func pagesThroughHistory() async throws {
        let (gmail, store, engine) = setUp()
        try await engine.sync()
        gmail.clearCalls()
        for index in 2...5 { gmail.archive(thread: "t\(index)") }

        try await engine.sync()
        #expect(gmail.calls.filter { $0.path == "history" }.map { $0.query["pageToken"] } == [nil, "2"])
        #expect(try inbox(store) == ["t1"])
    }

    @Test func aStaleHistoryIDTriggersAFullSync() async throws {
        let (gmail, store, engine) = setUp()
        try await engine.sync()
        gmail.archive(thread: "t2")
        gmail.add("m7", thread: "t7", minutes: 200)
        gmail.expireHistory()
        gmail.clearCalls()

        #expect(try await engine.sync() == .full)
        #expect(gmail.calls.first?.path == "history")
        #expect(gmail.calls.contains { $0.path == "profile" })
        // Mail archived while the history id went stale leaves the inbox too.
        #expect(try inbox(store) == ["t1", "t3", "t4", "t5", "t7"])
        #expect(try store.historyID() == String(gmail.historyID))
    }

    @Test func aFullSyncDeletesMessagesGmailNoLongerHas() async throws {
        let (gmail, store, engine) = setUp()
        try await engine.sync()
        gmail.delete("m1b")
        gmail.addLabels([Label.trashID], to: "m2")
        gmail.expireHistory()

        #expect(try await engine.sync() == .full)
        #expect(try ids(store, thread: "t1") == ["m1"])
        // A message trashed elsewhere takes its new labels, so its thread drops out of the inbox.
        #expect(try !inbox(store).contains("t2"))
        #expect(try labels(store, message: "m2").contains(Label.trashID))
    }

    @Test func anInterruptedFullSyncReconcilesOnlyWhatItFetchedWhole() async throws {
        let (gmail, store, engine) = setUp()
        try await engine.sync()
        gmail.delete("m1b")                 // t1, page 1
        gmail.archive(thread: "t5")         // not listed any more
        gmail.expireHistory()
        gmail.fail("threads/t4", with: [400])

        await #expect(throws: GmailError.http(status: 400)) { try await engine.sync() }
        // Page 1's threads were fetched whole and reconciled. The listing is incomplete, so t5 keeps its inbox
        // state until a full sync finishes.
        #expect(try ids(store, thread: "t1") == ["m1"])
        #expect(try inbox(store).contains("t5"))

        #expect(try await engine.sync() == .full)
        #expect(try inbox(store) == ["t1", "t2", "t3", "t4"])
    }

    @Test func aMessageOrThreadDeletedBeforeItIsFetchedIsSkipped() async throws {
        let (gmail, store, engine) = setUp()
        try await engine.sync()
        gmail.add("m8", thread: "t2", minutes: 300)     // a reply in a stored thread: messages.get
        gmail.add("m9", thread: "t9", minutes: 301)     // a new thread: threads.get
        gmail.fail("messages/m8", with: [404])
        gmail.fail("threads/t9", with: [404])

        #expect(try await engine.sync() == .incremental)
        #expect(try storedMessageIDs(store) == ["m1", "m1b", "m2", "m3", "m4", "m5"])
        #expect(try store.historyID() == String(gmail.historyID))
    }

    @Test func retries429And5xxDuringASync() async throws {
        let (gmail, store, engine) = setUp()
        gmail.fail("threads", with: [429])
        gmail.fail("threads/t2", with: [500, 503])
        #expect(try await engine.sync() == .full)
        #expect(try inbox(store).count == 5)
    }

    @Test func a401StopsTheSyncAsNeedsSignIn() async throws {
        let (gmail, store, engine) = setUp()
        try await engine.sync()
        let before = try store.historyID()
        gmail.add("m9", thread: "t9", minutes: 400)
        gmail.fail("history", with: [401])

        await #expect(throws: GmailError.needsSignIn) { try await engine.sync() }
        #expect(try store.historyID() == before)
        #expect(try !inbox(store).contains("t9"))
    }

    // MARK: Transactions and resuming

    @Test func anInterruptedFullSyncResumesWithoutDuplicates() async throws {
        let (gmail, store, engine) = setUp()
        // The second page's second thread fails, after its first was fetched.
        gmail.fail("threads/t4", with: [400])

        await #expect(throws: GmailError.http(status: 400)) { try await engine.sync() }
        // The first page committed whole; the second not at all, and no history id yet.
        #expect(try inbox(store) == ["t1", "t2"])
        #expect(try store.historyID() == nil)

        #expect(try await engine.sync() == .full)
        #expect(try inbox(store) == ["t1", "t2", "t3", "t4", "t5"])
        #expect(try storedMessageIDs(store) == ["m1", "m1b", "m2", "m3", "m4", "m5"])
        #expect(try rowCounts(store, ["thread", "messagePart", "messageLabel"]) == [5, 7, 11])
    }

    @Test func anInterruptedIncrementalSyncResumesAfterTheLastWholePage() async throws {
        let (gmail, store, engine) = setUp()
        try await engine.sync()
        let start = try #require(try store.historyID())
        gmail.archive(thread: "t2")                     // record 1, page 1
        gmail.add("m10", thread: "t10", minutes: 500)   // record 2, page 1
        gmail.add("m11", thread: "t11", minutes: 501)   // record 3, page 2
        gmail.archive(thread: "t3")                     // record 4, page 2
        gmail.fail("threads/t11", with: [400])

        await #expect(throws: GmailError.http(status: 400)) { try await engine.sync() }
        let resumeFrom = String(Int(start)! + 2)
        #expect(try store.historyID() == resumeFrom)
        #expect(try inbox(store) == ["t1", "t10", "t3", "t4", "t5"])

        gmail.clearCalls()
        #expect(try await engine.sync() == .incremental)
        #expect(gmail.calls.first?.query["startHistoryId"] == resumeFrom)
        #expect(try inbox(store) == ["t1", "t10", "t11", "t4", "t5"])
        #expect(try storedMessageIDs(store) == ["m1", "m10", "m11", "m1b", "m2", "m3", "m4", "m5"])
    }

    // MARK: One at a time

    @Test func requestsDuringASyncShareOneMorePass() async throws {
        let (gmail, store, engine) = setUp()
        gmail.delay("profile", by: 0.5)

        let first = Task { try await engine.sync() }
        try await Task.sleep(for: .milliseconds(150))
        async let second = engine.sync()
        async let third = engine.sync()
        let outcomes = try await [first.value, second, third]

        // One full sync (ending in its own history replay), then one incremental pass for both requests made
        // while it ran.
        #expect(outcomes == [.full, .incremental, .incremental])
        #expect(gmail.calls.filter { $0.path == "profile" }.count == 1)
        #expect(gmail.calls.filter { $0.path == "threads/t1" }.count == 1)
        #expect(gmail.calls.filter { $0.path == "history" }.count == 2)
        #expect(try inbox(store).count == 5)
    }

    @Test func aRequestAfterTheRunningSyncReadHistoryGetsItsChange() async throws {
        let (gmail, store, engine) = setUp()
        try await engine.sync()
        gmail.clearCalls()
        gmail.add("m6", thread: "t2", minutes: 100)
        gmail.delay("messages/m6", by: 1)

        // The first sync has read history and is fetching m6 when m7 arrives and the second request is made.
        let first = Task { try await engine.sync() }
        try await Task.sleep(for: .milliseconds(400))
        gmail.add("m7", thread: "t3", minutes: 101)
        let second = try await engine.sync()

        #expect(try await first.value == .incremental)
        #expect(second == .incremental)
        #expect(try storedMessageIDs(store).contains("m7"))
        #expect(gmail.calls.filter { $0.path == "history" }.count == 2)
    }

    @Test func cancellingStopsBeforeTheNextBatch() async throws {
        let (gmail, store, engine) = setUp()
        gmail.delay("threads/t3", by: 1)

        let running = Task { try await engine.sync() }
        try await Task.sleep(for: .milliseconds(300))
        await engine.cancel()

        await #expect(throws: CancellationError.self) { try await running.value }
        // The first page was applied whole; nothing after it, and no history id.
        #expect(try inbox(store) == ["t1", "t2"])
        #expect(try store.historyID() == nil)

        gmail.delay("threads/t3", by: 0)
        #expect(try await engine.sync() == .full)
        #expect(try inbox(store).count == 5)
    }

    @Test func aSyncRequestedRightAfterCancelRunsAfresh() async throws {
        let (gmail, store, engine) = setUp()
        gmail.delay("threads/t1", by: 0.6)

        let cancelled = Task { try await engine.sync() }
        try await Task.sleep(for: .milliseconds(200))
        await engine.cancel()
        gmail.delay("threads/t1", by: 0)
        // The cancelled sync may still be unwinding; a new request doesn't wait for it or share its fate.
        #expect(try await engine.sync() == .full)
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        #expect(try inbox(store).count == 5)
    }
}
