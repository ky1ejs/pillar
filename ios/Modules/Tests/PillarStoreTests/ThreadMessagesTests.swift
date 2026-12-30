import Foundation
import GRDB
import Testing
@testable import PillarStore

@Suite(.timeLimit(.minutes(10)))
struct ThreadMessagesTests {
    @Test func aThreadsMessagesComeOldestFirstWithTheirBodies() async throws {
        let store = try MailStore.inMemory()
        let first = Fixtures.message("m1", thread: "t1", minutes: 0)
        let reply = Fixtures.message("m2", thread: "t1", minutes: 5, from: Fixtures.bruno, subject: "Re: Lunch on Friday")
        let plain = MessagePart(partID: "0", mimeType: "text/plain", text: "See you there.", size: 14)
        try store.apply(SyncBatch(messages: [reply, first], bodyParts: ["m2": [plain]], historyID: "1"))

        var iterator = MailStore.threadMessages(id: "t1").values(in: store.reader).makeAsyncIterator()
        let messages = try await nextValue(&iterator) { _ in true }
        #expect(messages.map(\.id) == ["m1", "m2"])
        #expect(messages[0].bodyParts.isEmpty)
        #expect(messages[1].bodyParts == [plain])
        #expect(messages[1].message.headers.from == Fixtures.bruno)
    }

    @Test func theObservationSeesABodyStoredLater() async throws {
        let store = try MailStore.inMemory()
        try store.apply(SyncBatch(messages: [Fixtures.message("m1", thread: "t1", minutes: 0)]))
        var iterator = MailStore.threadMessages(id: "t1").values(in: store.reader).makeAsyncIterator()
        _ = try await nextValue(&iterator) { $0.count == 1 && $0[0].bodyParts.isEmpty }

        let part = MessagePart(partID: "0", mimeType: "text/plain", text: "Hello", size: 5)
        try store.apply(SyncBatch(bodyParts: ["m1": [part]]))
        let updated = try await nextValue(&iterator) { $0.first?.bodyParts.isEmpty == false }
        #expect(updated[0].bodyParts == [part])
    }

    @Test func eraseAllLeavesAnEmptyStoreAndCanRunAgain() throws {
        let store = try MailStore.inMemory()
        let part = MessagePart(partID: "0", mimeType: "text/plain", text: "Hello", size: 5)
        try store.apply(SyncBatch(
            messages: [Fixtures.message("m1", thread: "t1", minutes: 0)], bodyParts: ["m1": [part]], historyID: "7"))
        try store.replaceLabels([Label(id: "INBOX", name: "INBOX", kind: .system)])
        // A sign-out partway through the first full sync.
        try store.apply(SyncBatch(
            fullSync: .listed(FullSyncProgress(startHistoryID: "7", pageToken: "page-2"), threadIDs: ["t1"])))

        try store.eraseAll()
        try store.eraseAll()

        #expect(try store.historyID() == nil)
        #expect(try store.fullSyncProgress() == nil)
        #expect(try store.inboxThreadIDs().isEmpty)
        #expect(try store.bodyParts(messageID: "m1").isEmpty)
        for table in [
            "thread", "message", "messageLabel", "messagePart", "label", "syncState", "fullSyncProgress",
            "fullSyncListedThread",
        ] {
            let count = try store.reader.read { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \(table)") }
            #expect(count == 0, "\(table) isn't empty")
        }
    }
}
