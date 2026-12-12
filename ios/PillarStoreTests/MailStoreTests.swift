import Foundation
import GRDB
import Testing
@testable import PillarStore

@Suite(.timeLimit(.minutes(1)))
struct MigrationTests {
    @Test func migratesAnEmptyDatabaseToTheCurrentSchema() throws {
        let store = try MailStore.inMemory()
        try store.reader.read { db in
            #expect(try Schema.migrator.hasCompletedMigrations(db))
            #expect(try Schema.migrator.appliedIdentifiers(db) == Set(Schema.migrator.migrations))

            for table in ["thread", "message", "messageLabel", "messagePart", "label", "syncState"] {
                #expect(try db.tableExists(table), "missing table \(table)")
            }
            let messageColumns = Set(try db.columns(in: "message").map(\.name))
            #expect(messageColumns.isSuperset(of: [
                "id", "threadId", "internalDate", "snippet", "subject", "fromName", "fromAddress", "toAddresses",
                "ccAddresses", "replyToAddresses", "rfc822MessageId", "inReplyTo", "referencesHeader",
            ]))
            #expect(try db.columns(in: "syncState").map(\.name) == ["id", "historyId"])
            #expect(try db.foreignKeys(on: "message").map(\.destinationTable) == ["thread"])
        }
        #expect(try store.historyID() == nil)
        #expect(try store.reader.read(InboxThread.fetchInbox).isEmpty)
    }

    @Test func reopeningAFileKeepsItsData() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "Mail.sqlite")

        do {
            let store = try MailStore(url: url)
            try store.apply(SyncBatch(messages: [Fixtures.message("m1", thread: "t1", minutes: 0)], historyID: "42"))
        }
        let reopened = try MailStore(url: url)
        #expect(try reopened.historyID() == "42")
        #expect(try reopened.reader.read(InboxThread.fetchInbox).map(\.id) == ["t1"])
    }
}

@Suite(.timeLimit(.minutes(1)))
struct SyncBatchTests {
    /// A store holding one inbox thread and history id 100.
    private func seededStore() throws -> MailStore {
        let store = try MailStore.inMemory()
        try store.apply(SyncBatch(messages: [Fixtures.message("m1", thread: "t1", minutes: 0)], historyID: "100"))
        return store
    }

    private struct Snapshot: Equatable {
        var historyID: String?
        var inbox: [InboxThread]
        var thread: [Message]
        var messageCount: Int
    }

    private func snapshot(_ store: MailStore) throws -> Snapshot {
        try store.reader.read { db in
            Snapshot(
                historyID: try String.fetchOne(db, sql: "SELECT historyId FROM syncState"),
                inbox: try InboxThread.fetchInbox(db),
                thread: try MailStore.fetchThreadMessages("t1", db),
                messageCount: try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM message") ?? -1
            )
        }
    }

    @Test func appliesMessagesAndTheHistoryIDTogether() throws {
        let store = try seededStore()
        try store.apply(SyncBatch(
            messages: [Fixtures.message("m2", thread: "t2", minutes: 5, from: Fixtures.bruno)],
            historyID: "101"))
        #expect(try store.historyID() == "101")
        #expect(try store.reader.read(InboxThread.fetchInbox).map(\.id) == ["t2", "t1"])
    }

    @Test func aFailingMessageMidwayRollsBackTheWholeBatch() throws {
        let store = try seededStore()
        let before = try snapshot(store)

        // The second message has an empty id, which the schema refuses, after the first was written.
        let batch = SyncBatch(
            messages: [
                Fixtures.message("m2", thread: "t1", minutes: 5, from: Fixtures.bruno),
                Fixtures.message("", thread: "t3", minutes: 6),
                Fixtures.message("m4", thread: "t4", minutes: 7),
            ],
            labelChanges: [LabelChange(messageID: "m1", removed: [Label.inboxID])],
            historyID: "200")
        #expect(throws: DatabaseError.self) { try store.apply(batch) }

        #expect(try snapshot(store) == before)
        #expect(try store.historyID() == "100")
    }

    @Test func aFailingHistoryIDRollsBackTheMessagesBeforeIt() throws {
        let store = try seededStore()
        let before = try snapshot(store)

        // Every message and label change is written before the history id, which the schema refuses when empty.
        let batch = SyncBatch(
            messages: [Fixtures.message("m2", thread: "t1", minutes: 5, from: Fixtures.bruno)],
            labelChanges: [LabelChange(messageID: "m1", removed: [Label.inboxID])],
            deletedMessageIDs: ["m1"],
            historyID: "")
        #expect(throws: DatabaseError.self) { try store.apply(batch) }

        #expect(try snapshot(store) == before)
    }

    @Test func replacingAMessageKeepsItsBodyParts() throws {
        let store = try seededStore()
        let parts = [
            MessagePart(partID: "0", mimeType: "text/plain", text: "Hello", size: 5),
            MessagePart(partID: "1", mimeType: "text/html", text: "<p>Hello</p>", size: 12),
        ]
        try store.saveBodyParts(parts, messageID: "m1")

        var updated = Fixtures.message("m1", thread: "t1", minutes: 0)
        updated.labelIDs = [Label.inboxID, Label.unreadID]
        try store.apply(SyncBatch(messages: [updated]))

        #expect(try store.bodyParts(messageID: "m1") == parts)
        #expect(try store.bodyParts(messageID: "unknown").isEmpty)
        #expect(throws: DatabaseError.self) { try store.saveBodyParts(parts, messageID: "unknown") }
    }

    @Test func appliesBodyPartsWithTheirMessageInOneBatch() throws {
        let store = try seededStore()
        let parts = [MessagePart(partID: "0", mimeType: "text/plain", text: "Hello", size: 5)]
        try store.apply(SyncBatch(
            messages: [Fixtures.message("m2", thread: "t2", minutes: 5)],
            bodyParts: ["m2": parts, "never-stored": parts],
            historyID: "101"))
        #expect(try store.bodyParts(messageID: "m2") == parts)
        #expect(try store.bodyParts(messageID: "never-stored").isEmpty)

        // A failing history id rolls the body parts back with everything else.
        let replacement = [MessagePart(partID: "0", mimeType: "text/plain", text: "Changed", size: 7)]
        #expect(throws: DatabaseError.self) {
            try store.apply(SyncBatch(bodyParts: ["m2": replacement], historyID: ""))
        }
        #expect(try store.bodyParts(messageID: "m2") == parts)
    }

    @Test func listsMessageIDsByLabel() throws {
        let store = try seededStore()
        try store.apply(SyncBatch(messages: [
            Fixtures.message("m2", thread: "t2", minutes: 5, labels: [Label.inboxID, Label.trashID]),
            Fixtures.message("m3", thread: "t3", minutes: 6, labels: ["SENT"]),
        ]))
        #expect(try store.messageIDs(labelledWith: Label.inboxID) == ["m1", "m2"])
        #expect(try store.messageIDs(labelledWith: "Label_9").isEmpty)

        #expect(try store.messageIDs(inThreads: ["t1", "t2", "t9"]) == ["t1": ["m1"], "t2": ["m2"]])
        #expect(try store.messageIDs(inThreads: [String]()).isEmpty)
        // t2's only message is trashed, so the thread is stored but out of the inbox.
        #expect(try store.inboxStates(threadIDs: ["t1", "t2", "t3", "t9"]) == ["t1": true, "t2": false, "t3": false])
        #expect(try store.inboxStates(threadIDs: [String]()).isEmpty)
    }

    @Test func deletingAThreadsLastMessageRemovesTheThread() throws {
        let store = try seededStore()
        try store.saveBodyParts([MessagePart(partID: "0", mimeType: "text/plain", text: "Hi", size: 2)], messageID: "m1")
        try store.apply(SyncBatch(deletedMessageIDs: ["m1", "never-stored"], historyID: "101"))

        let counts = try store.reader.read { db in
            try ["thread", "message", "messagePart", "messageLabel"].map { table in
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \(table)") ?? -1
            }
        }
        #expect(counts == [0, 0, 0, 0])
        #expect(try store.historyID() == "101")
    }

    @Test func replacesLabels() async throws {
        let store = try MailStore.inMemory()
        try store.replaceLabels([
            Label(id: "INBOX", name: "INBOX", kind: .system),
            Label(id: "Label_1", name: "Receipts", kind: .user),
        ])
        try store.replaceLabels([Label(id: "Label_2", name: "Family", kind: .user)])
        var labels = MailStore.labels.values(in: store.reader).makeAsyncIterator()
        #expect(try await labels.next() == [Label(id: "Label_2", name: "Family", kind: .user)])
    }
}

@Suite(.timeLimit(.minutes(1)))
struct InboxObservationTests {
    @Test func listsInboxThreadsNewestFirstWithTheirSummary() async throws {
        let store = try MailStore.inMemory()
        try store.apply(SyncBatch(messages: [
            Fixtures.message("a1", thread: "ta", minutes: 0, from: Fixtures.ada, subject: "Plans"),
            Fixtures.message("a2", thread: "ta", minutes: 30, from: Fixtures.cleo, subject: "Re: Plans",
                             snippet: "Sounds good", labels: [Label.inboxID, Label.unreadID]),
            Fixtures.message("a3", thread: "ta", minutes: 40, from: Fixtures.ada, subject: "Re: Plans"),
            Fixtures.message("b1", thread: "tb", minutes: 10, from: Fixtures.bruno, subject: "Invoice"),
            // Archived: no message in the thread has INBOX.
            Fixtures.message("c1", thread: "tc", minutes: 50, labels: []),
        ]))

        var inbox = MailStore.inbox.values(in: store.reader).makeAsyncIterator()
        let threads = try #require(try await inbox.next())

        #expect(threads.map(\.id) == ["ta", "tb"])
        let plans = threads[0]
        #expect(plans.subject == "Plans")
        #expect(plans.snippet == "Snippet of a3")
        #expect(plans.senderNames == ["Ada Fernsby", "cleo@example.com"])
        #expect(plans.messageCount == 3)
        #expect(plans.isUnread)
        #expect(plans.lastMessageDate == Fixtures.start.addingTimeInterval(40 * 60))
        #expect(threads[1] == InboxThread(
            id: "tb", subject: "Invoice", snippet: "Snippet of b1", senderNames: ["Bruno Quill"],
            lastMessageDate: Fixtures.start.addingTimeInterval(10 * 60), messageCount: 1, isUnread: false))
    }

    @Test func aReplyAppearsInsideItsThreadNotAsANewRow() async throws {
        let store = try MailStore.inMemory()
        try store.apply(SyncBatch(messages: [
            Fixtures.message("m1", thread: "t1", minutes: 0, from: Fixtures.ada),
            Fixtures.message("m9", thread: "t9", minutes: 10, from: Fixtures.bruno, subject: "Other"),
        ]))

        var inbox = MailStore.inbox.values(in: store.reader).makeAsyncIterator()
        var thread = MailStore.thread(id: "t1").values(in: store.reader).makeAsyncIterator()
        #expect(try await inbox.next()?.map(\.id) == ["t9", "t1"])
        #expect(try await thread.next()?.map(\.id) == ["m1"])

        var reply = Fixtures.message("m2", thread: "t1", minutes: 20, from: Fixtures.me, subject: "Re: Lunch on Friday")
        reply.headers.inReplyTo = "<m1@mail.example.com>"
        try store.apply(SyncBatch(messages: [reply]))

        let threads = try await nextValue(&inbox) { $0.first?.messageCount == 2 }
        #expect(threads.map(\.id) == ["t1", "t9"])
        #expect(threads[0].senderNames == ["Ada Fernsby", "Sam Tester"])
        let messages = try await nextValue(&thread) { $0.count == 2 }
        #expect(messages.map(\.id) == ["m1", "m2"])
        #expect(messages[1].headers.inReplyTo == "<m1@mail.example.com>")
        #expect(messages[1].headers.to == [Fixtures.me])
        #expect(messages[0].labelIDs == [Label.inboxID])
    }

    @Test func removingInboxFromEveryMessageDropsTheThread() async throws {
        let store = try MailStore.inMemory()
        try store.apply(SyncBatch(messages: [
            Fixtures.message("m1", thread: "t1", minutes: 0),
            Fixtures.message("m2", thread: "t1", minutes: 5, labels: [Label.inboxID, Label.unreadID]),
            Fixtures.message("m3", thread: "t2", minutes: 1),
        ]))
        var inbox = MailStore.inbox.values(in: store.reader).makeAsyncIterator()
        #expect(try await inbox.next()?.map(\.id) == ["t1", "t2"])

        // One message still has INBOX: the thread stays. Reading it clears the unread flag.
        try store.apply(SyncBatch(labelChanges: [
            LabelChange(messageID: "m1", removed: [Label.inboxID]),
            LabelChange(messageID: "m2", removed: [Label.unreadID]),
        ]))
        let stillThere = try await nextValue(&inbox) { $0.first?.isUnread == false }
        #expect(stillThere.map(\.id) == ["t1", "t2"])

        try store.apply(SyncBatch(labelChanges: [LabelChange(messageID: "m2", removed: [Label.inboxID])]))
        let archived = try await nextValue(&inbox) { $0.count == 1 }
        #expect(archived.map(\.id) == ["t2"])

        // Adding INBOX back brings it back.
        try store.apply(SyncBatch(labelChanges: [LabelChange(messageID: "m1", added: [Label.inboxID])]))
        let back = try await nextValue(&inbox) { $0.count == 2 }
        #expect(back.map(\.id) == ["t1", "t2"])
    }

    @Test(arguments: [Label.trashID, Label.spamID, Label.draftID])
    func aHiddenMessageIsLeftOutOfItsThread(label: String) async throws {
        let store = try MailStore.inMemory()
        try store.apply(SyncBatch(messages: [
            Fixtures.message("m1", thread: "t1", minutes: 0, from: Fixtures.ada, subject: "Plans"),
            Fixtures.message("m2", thread: "t1", minutes: 10, from: Fixtures.bruno, subject: "Re: Plans"),
        ]))
        var inbox = MailStore.inbox.values(in: store.reader).makeAsyncIterator()
        var thread = MailStore.thread(id: "t1").values(in: store.reader).makeAsyncIterator()
        #expect(try await inbox.next()?.first?.messageCount == 2)
        #expect(try await thread.next()?.count == 2)

        // The newer message gets the label (and is unread): the row falls back to the older one.
        try store.apply(SyncBatch(labelChanges: [LabelChange(messageID: "m2", added: [label, Label.unreadID])]))
        let row = try #require(try await nextValue(&inbox) { $0.first?.messageCount == 1 }.first)
        #expect(row == InboxThread(
            id: "t1", subject: "Plans", snippet: "Snippet of m1", senderNames: ["Ada Fernsby"],
            lastMessageDate: Fixtures.start, messageCount: 1, isUnread: false))
        #expect(try await nextValue(&thread) { $0.count == 1 }.map(\.id) == ["m1"])

        // With the label on the thread's last shown message too, the thread leaves the inbox and shows nothing,
        // though its messages stay stored.
        try store.apply(SyncBatch(labelChanges: [LabelChange(messageID: "m1", added: [label])]))
        #expect(try await nextValue(&inbox) { $0.isEmpty }.isEmpty)
        #expect(try await nextValue(&thread) { $0.isEmpty }.isEmpty)
        #expect(try await store.reader.read { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM message") } == 2)

        // Taking the label off brings both back.
        try store.apply(SyncBatch(labelChanges: [
            LabelChange(messageID: "m1", removed: [label]),
            LabelChange(messageID: "m2", removed: [label]),
        ]))
        #expect(try await nextValue(&inbox) { $0.first?.messageCount == 2 }.first?.snippet == "Snippet of m2")
    }

    @Test func theInboxQueryReadsTheIndexWithoutAScanOrSort() throws {
        let store = try MailStore.inMemory()
        let plan = try store.reader.read { db in
            try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN " + InboxThread.inboxSQL).map { $0["detail"] as String }
        }
        #expect(plan.contains { $0.contains("SEARCH thread USING INDEX thread_on_isInInbox_lastMessageDate_id (isInInbox=?)") },
                "plan: \(plan)")
        #expect(!plan.contains { $0.contains("SCAN") }, "plan: \(plan)")
        #expect(!plan.contains { $0.contains("TEMP B-TREE") }, "plan: \(plan)")
    }
}
