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
        #expect(Set(paths) == ["profile", "labels", "threads", "threads/t1", "threads/t2", "threads/t3", "threads/t4", "threads/t5"])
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

        let calls = gmail.calls
        #expect(calls.allSatisfy { $0.path == "history" || $0.path.hasPrefix("messages/") })
        #expect(Set(calls.map(\.path).filter { $0.hasPrefix("messages/") }) == ["messages/m6", "messages/m2b"])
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

    @Test func aMessageDeletedBeforeItIsFetchedIsSkipped() async throws {
        let (gmail, store, engine) = setUp()
        try await engine.sync()
        gmail.add("m8", thread: "t8", minutes: 300)
        gmail.fail("messages/m8", with: [404])

        #expect(try await engine.sync() == .incremental)
        #expect(try !storedMessageIDs(store).contains("m8"))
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
        gmail.fail("messages/m11", with: [400])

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

    @Test func aSecondRequestWhileOneRunsIsCoalesced() async throws {
        let (gmail, store, engine) = setUp()
        gmail.delay("profile", by: 0.5)

        async let first = engine.sync()
        async let second = engine.sync()
        let outcomes = try await [first, second]

        #expect(outcomes == [.full, .full])
        #expect(gmail.calls.filter { $0.path == "profile" }.count == 1)
        #expect(gmail.calls.filter { $0.path == "threads/t1" }.count == 1)
        #expect(try inbox(store).count == 5)

        // Once it has finished, the next request starts a new sync.
        #expect(try await engine.sync() == .incremental)
    }
}
