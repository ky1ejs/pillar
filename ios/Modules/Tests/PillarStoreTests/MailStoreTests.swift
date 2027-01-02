import Foundation
import GRDB
import Testing
@testable import PillarStore

@Suite(.timeLimit(.minutes(10)))
struct MigrationTests {
    @Test func migratesAnEmptyDatabaseToTheCurrentSchema() throws {
        let store = try MailStore.inMemory()
        try store.reader.read { db in
            #expect(try Schema.migrator.hasCompletedMigrations(db))
            #expect(try Schema.migrator.appliedIdentifiers(db) == Set(Schema.migrator.migrations))

            for table in [
                "thread", "message", "messageLabel", "messagePart", "label", "syncState", "fullSyncProgress",
                "fullSyncListedThread", "sendAs", "finishedSync", "outbox",
            ] {
                #expect(try db.tableExists(table), "missing table \(table)")
            }
            let messageColumns = Set(try db.columns(in: "message").map(\.name))
            #expect(messageColumns.isSuperset(of: [
                "id", "threadId", "internalDate", "snippet", "subject", "fromName", "fromAddress", "toAddresses",
                "ccAddresses", "replyToAddresses", "rfc822MessageId", "inReplyTo", "referencesHeader",
            ]))
            #expect(try db.columns(in: "messagePart").map(\.name) == [
                "messageId", "partId", "position", "mimeType", "filename", "text", "attachmentId", "size",
                "contentId", "isInline", "inlineData",
            ])
            #expect(try db.columns(in: "syncState").map(\.name) == ["id", "historyId"])
            #expect(try db.foreignKeys(on: "message").map(\.destinationTable) == ["thread"])
        }
        #expect(try store.historyID() == nil)
        #expect(try store.fullSyncProgress() == nil)
        #expect(try store.reader.read(InboxThread.fetchInbox).isEmpty)
    }

    @Test(arguments: [Schema.archiveRetry, "v18: outgoing send retry", "v20: group receipts from one bulk action"])
    func snoozeMigrationPreservesExistingMailboxAndOutgoingQueues(version: String) throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "Mail.sqlite")
        let draftID = UUID()

        do {
            let queue = try DatabaseQueue(path: url.path(percentEncoded: false))
            try Schema.migrator.migrate(queue, upTo: version)
            try queue.write { db in
                try db.execute(sql: """
                    INSERT INTO outbox (id, accountId, kind, threadId, messageIds)
                    VALUES ('archive-1', 'fixture', 'archive', 't1', '["m1"]')
                    """)
                try db.execute(sql: """
                    INSERT INTO outgoingSend (draftId, messageId, mime, outcome)
                    VALUES (?, '<one@example.com>', X'01', 0)
                    """, arguments: [draftID.uuidString])
                if version == "v20: group receipts from one bulk action" {
                    try db.execute(sql: "UPDATE outbox SET bulkActionID = 'bulk-1'")
                    #expect(try !db.tableExists("snooze"))
                }
                if version != Schema.archiveRetry {
                    try db.execute(sql: """
                        UPDATE outgoingSend
                        SET fromAddress = 'sender@example.com', outcome = 3, rateLimitCount = 2, retryAt = 100
                        """)
                }
            }
            try queue.close()
        }

        let store = try MailStore(url: url)
        let archive = try #require(store.pendingArchives(accountID: "fixture").first)
        #expect(archive.id == "archive-1")
        #expect(archive.messageIDs == ["m1"])
        #expect(!archive.isSnooze)
        #expect(archive.bulkActionID == (version.hasPrefix("v20:") ? "bulk-1" : nil))
        let appliedMigrations = try store.reader.read { db in try Schema.migrator.appliedIdentifiers(db) }
        #expect(appliedMigrations.contains("v21: durable snooze and service delivery"))
        #expect(try store.snoozeServiceIntents(accountID: "fixture").isEmpty)
        let outgoing = try #require(store.outgoingSends(session: store.outgoingSessionMark()).first)
        #expect(outgoing.draftID == draftID)
        if version == Schema.archiveRetry {
            #expect(outgoing.outcome == .pending)
            #expect(outgoing.rateLimitCount == 0)
        } else {
            #expect(outgoing.outcome == .queued)
            #expect(outgoing.fromAddress == "sender@example.com")
            #expect(outgoing.rateLimitCount == 2)
            #expect(outgoing.retryAt == Date(timeIntervalSince1970: 100))
        }
    }

    @Test func upgradesRecipientIndexSchemaWithoutDiscardingAnExistingSnooze() throws {
        let queue = try DatabaseQueue()
        try Schema.migrator.migrate(queue, upTo: Schema.recipientIndex)
        try queue.write { db in
            try db.execute(sql: """
                INSERT INTO snooze (threadId, accountId, editId, returnAt, gmailDelivered, serviceDelivered, refreshOwed)
                VALUES ('t1', 'fixture', 'edit-1', 1900000000, 1, 1, 1)
                """)
            try db.execute(sql: "INSERT INTO recipientIndexFill (id, afterRowID, untilRowID) VALUES (1, 4, 9)")
            #expect(try !db.columns(in: "snooze").contains { $0.name == "keepAfterRefresh" })
        }

        try Schema.migrator.migrate(queue)
        try queue.read { db in
            #expect(try Schema.migrator.hasCompletedMigrations(db))
            #expect(try db.tableExists(RecipientIndex.table))
            // Made by this migration and dropped by a later one (`recipientNameTableDropped`).
            #expect(try db.tableExists(RecipientIndex.nameTable) == false)
            #expect(try db.tableExists(RecipientIndex.personNameIndex))
            #expect(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM recipientIndexFill") == 1)
            let snooze = try #require(try Row.fetchOne(db, sql: "SELECT * FROM snooze WHERE editId = 'edit-1'"))
            #expect((snooze["returnAt"] as Double) == 1_900_000_000)
            #expect(snooze["refreshOwed"] as Bool)
            #expect(!(snooze["keepAfterRefresh"] as Bool))
        }
    }

    /// A store written before the full sync progress existed opens with no progress. Migration v3 then drops its
    /// history id, so the next sync is a full one (see `aV2DatabaseGainsPartFieldsAndOwesAFullSync`).
    @Test func aV1DatabaseGainsFullSyncProgressAndKeepsItsData() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "Mail.sqlite")

        do {
            let queue = try DatabaseQueue(path: url.path(percentEncoded: false))
            try Schema.migrator.migrate(queue, upTo: Schema.v1)
            try queue.write { db in
                try db.execute(sql: "INSERT INTO syncState (id, historyId) VALUES (1, '42')")
                #expect(try !db.tableExists("fullSyncProgress"))
            }
            try queue.close()
        }
        let store = try MailStore(url: url)
        #expect(try store.historyID() == nil)
        #expect(try store.fullSyncProgress() == nil)
        try store.apply(SyncBatch(fullSync: .listed(FullSyncProgress(startHistoryID: "50", pageToken: "p2"), threadIDs: ["t1"])))
        #expect(try store.fullSyncProgress() == FullSyncProgress(startHistoryID: "50", pageToken: "p2"))
    }

    /// FR-24, FR-27: a store written at v2 opens with its mail and its parts, which gain an empty Content-ID, not
    /// inline and no bytes. Its history id and any unfinished full sync are dropped, so the next sync is a full one
    /// from the start, which stores the parts again with the new fields.
    @Test func aV2DatabaseGainsPartFieldsAndOwesAFullSync() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "Mail.sqlite")

        do {
            let queue = try DatabaseQueue(path: url.path(percentEncoded: false))
            try Schema.migrator.migrate(queue, upTo: Schema.v2)
            try queue.write { db in
                try db.execute(sql: "INSERT INTO thread (id, subject, isInInbox, messageCount) VALUES ('t1', 'Lunch', 1, 1)")
                try db.execute(sql: """
                    INSERT INTO message (id, threadId, internalDate, snippet, subject, fromName, fromAddress,
                      toAddresses, ccAddresses, replyToAddresses)
                    VALUES ('m1', 't1', 0, '', 'Lunch', 'Ada Fernsby', 'ada@example.com', '[]', '[]', '[]')
                    """)
                try db.execute(sql: "INSERT INTO messageLabel (messageId, labelId) VALUES ('m1', 'INBOX')")
                try db.execute(sql: """
                    INSERT INTO messagePart (messageId, partId, position, mimeType, filename, text, attachmentId, size)
                    VALUES ('m1', '0', 0, 'text/plain', NULL, 'Hello', NULL, 5),
                           ('m1', '1', 1, 'image/png', 'logo.png', NULL, 'att-1', 120)
                    """)
                try db.execute(sql: "INSERT INTO syncState (id, historyId) VALUES (1, '42')")
                try db.execute(sql: "INSERT INTO fullSyncProgress (id, startHistoryId, pageToken) VALUES (1, '40', 'p2')")
                try db.execute(sql: "INSERT INTO fullSyncListedThread (threadId) VALUES ('t1')")
                #expect(try !db.columns(in: "messagePart").map(\.name).contains("contentId"))
            }
            try queue.close()
        }

        let store = try MailStore(url: url)
        #expect(try store.reader.read(InboxThread.fetchInbox).map(\.id) == ["t1"])
        #expect(try store.bodyParts(messageID: "m1") == [
            MessagePart(partID: "0", mimeType: "text/plain", text: "Hello", size: 5),
            MessagePart(partID: "1", mimeType: "image/png", filename: "logo.png", attachmentID: "att-1", size: 120),
        ])
        #expect(try store.historyID() == nil)
        #expect(try store.fullSyncProgress() == nil)
        #expect(try store.reader.read { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM fullSyncListedThread") } == 0)
        #expect(try store.hasSynced())
    }

    /// Pre-v3 stores record a finished sync before dropping the history id. v3/v4 stores skip that step and
    /// retain their history id until v8 records it. Either path preserves a synced empty inbox; no id means
    /// no finished sync. Sign-out erases the record.
    @Test(arguments: [Schema.v2, Schema.v3, Schema.v4], [true, false])
    func migratedStoresPreserveWhetherASyncFinished(version: String, hadSynced: Bool) throws {
        func oldStore(in folder: URL) throws -> URL {
            let url = folder.appending(path: "\(UUID().uuidString).sqlite")
            let queue = try DatabaseQueue(path: url.path(percentEncoded: false))
            try Schema.migrator.migrate(queue, upTo: version)
            if hadSynced {
                try queue.write { try $0.execute(sql: "INSERT INTO syncState (id, historyId) VALUES (1, '42')") }
            }
            try queue.close()
            return url
        }
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let store = try MailStore(url: try oldStore(in: folder))
        #expect(try store.historyID() == nil)
        #expect(try store.hasSynced() == hadSynced)
        #expect(try store.reader.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM finishedSync")
        } == (hadSynced ? 1 : 0))
        try store.eraseAll()
        #expect(try !store.hasSynced())
    }

    /// FR-27 (PILLAR-151, decision 0064): a store at v7 holding mail decoded before the charset fixes opens with the
    /// mail and its parts as they were, but with no history id and no unfinished full sync, so the next sync is a
    /// full one that decodes each body afresh. A synced store still reads as synced; one that never synced doesn't.
    @Test func aV7DatabaseOwesAFullSyncToDecodeItsTextAgain() throws {
        func v7Store(historyID: String?, in folder: URL) throws -> URL {
            let url = folder.appending(path: "\(UUID().uuidString).sqlite")
            let queue = try DatabaseQueue(path: url.path(percentEncoded: false))
            try Schema.migrator.migrate(queue, upTo: Schema.v7)
            try queue.write { db in
                try db.execute(sql: "INSERT INTO thread (id, subject, isInInbox, messageCount) VALUES ('t1', 'Lunch', 1, 1)")
                try db.execute(sql: """
                    INSERT INTO message (id, threadId, internalDate, snippet, subject, fromName, fromAddress,
                      toAddresses, ccAddresses, replyToAddresses)
                    VALUES ('m1', 't1', 0, '', 'Lunch', 'Ada Fernsby', 'ada@example.com', '[]', '[]', '[]')
                    """)
                try db.execute(sql: """
                    INSERT INTO messagePart (messageId, partId, position, mimeType, filename, text, attachmentId, size)
                    VALUES ('m1', '0', 0, 'text/plain', NULL, 'R\u{C3}\u{A9}sum\u{C3}\u{A9}', NULL, 8),
                           ('m1', '1', 1, 'image/png', 'logo.png', NULL, 'att-1', 120)
                    """)
                if let historyID {
                    try db.execute(sql: "INSERT INTO syncState (id, historyId) VALUES (1, ?)", arguments: [historyID])
                    try db.execute(sql: "INSERT INTO fullSyncProgress (id, startHistoryId, pageToken) VALUES (1, '40', 'p2')")
                    try db.execute(sql: "INSERT INTO fullSyncListedThread (threadId) VALUES ('t1')")
                }
            }
            try queue.close()
            return url
        }
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let synced = try MailStore(url: try v7Store(historyID: "42", in: folder))
        #expect(try synced.historyID() == nil)
        #expect(try synced.fullSyncProgress() == nil)
        #expect(try synced.hasSynced())
        #expect(try synced.reader.read(InboxThread.fetchInbox).map(\.id) == ["t1"])
        #expect(try synced.bodyParts(messageID: "m1").map(\.attachmentID) == [nil, "att-1"])

        // Every message holding a text part owes a new decoding. Sign-out's erase leaves none owed, so the pass
        // doesn't run over the next account's mail.
        func owed(_ store: MailStore) throws -> [String] {
            try store.reader.read { try String.fetchAll($0, sql: "SELECT messageId FROM textRedecode") }
        }
        #expect(try owed(synced) == ["m1"])
        try synced.eraseAll()
        #expect(try owed(synced).isEmpty)

        let neverSynced = try MailStore(url: try v7Store(historyID: nil, in: folder))
        #expect(try !neverSynced.hasSynced())

        // It runs once: a sync's history id survives the next open.
        let url = try v7Store(historyID: "42", in: folder)
        try MailStore(url: url).apply(SyncBatch(historyID: "50"))
        #expect(try MailStore(url: url).historyID() == "50")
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

@Suite(.timeLimit(.minutes(10)))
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
        try store.apply(SyncBatch(bodyParts: ["m1": parts]))

        var updated = Fixtures.message("m1", thread: "t1", minutes: 0)
        updated.labelIDs = [Label.inboxID, Label.unreadID]
        try store.apply(SyncBatch(messages: [updated]))

        #expect(try store.bodyParts(messageID: "m1") == parts)
        #expect(try store.bodyParts(messageID: "unknown").isEmpty)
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

    /// FR-24, FR-27: a part's Content-ID, disposition and inline bytes are stored and read back, with the thread
    /// and on their own.
    @Test func storesAndReadsAPartsContentIDDispositionAndBytes() throws {
        let store = try seededStore()
        let parts = [
            MessagePart(partID: "0", mimeType: "text/html", text: "<img src=\"cid:logo@example.com\">", size: 34),
            MessagePart(partID: "1", mimeType: "image/png", filename: "logo.png", attachmentID: "att-1", size: 120,
                        contentID: "logo@example.com", isInline: true),
            MessagePart(partID: "2", mimeType: "application/octet-stream", filename: "note.bin", size: 3,
                        inlineData: Data([1, 2, 3])),
        ]
        try store.apply(SyncBatch(bodyParts: ["m1": parts]))

        #expect(try store.bodyParts(messageID: "m1") == parts)
        #expect(try store.bodyPart(messageID: "m1", partID: "1") == parts[1])
        #expect(try store.bodyPart(messageID: "m1", partID: "2")?.inlineData == Data([1, 2, 3]))
        #expect(try store.bodyPart(messageID: "m1", partID: "9") == nil)
        #expect(try store.bodyPart(messageID: "unknown", partID: "1") == nil)
    }

    @Test func tellsWhichMessagesItHolds() throws {
        let store = try seededStore()
        let many = (0..<1200).map { "x\($0)" }
        #expect(try store.storedMessageIDs(among: many + ["m1", "m1"]) == ["m1"])
        #expect(try store.storedMessageIDs(among: [String]()).isEmpty)
        try store.apply(SyncBatch(deletedMessageIDs: ["m1"]))
        #expect(try store.storedMessageIDs(among: ["m1"]).isEmpty)
    }

    @Test func readsThreadsAndTheirMessageIDs() throws {
        let store = try seededStore()
        try store.apply(SyncBatch(messages: [
            Fixtures.message("m2", thread: "t2", minutes: 5, labels: [Label.inboxID, Label.trashID]),
            Fixtures.message("m3", thread: "t3", minutes: 6, labels: ["SENT"]),
        ]))
        #expect(try store.inboxThreadIDs() == ["t1"])

        #expect(try store.messageIDs(inThreads: ["t1", "t2", "t9"]) == ["t1": ["m1"], "t2": ["m2"]])
        #expect(try store.messageIDs(inThreads: [String]()).isEmpty)
        // t2's only message is trashed, so the thread is stored but out of the inbox.
        #expect(try store.inboxStates(threadIDs: ["t1", "t2", "t3", "t9"]) == ["t1": true, "t2": false, "t3": false])
        #expect(try store.inboxStates(threadIDs: [String]()).isEmpty)
    }

    @Test func deletingAThreadsLastMessageRemovesTheThread() throws {
        let store = try seededStore()
        try store.apply(SyncBatch(
            bodyParts: ["m1": [MessagePart(partID: "0", mimeType: "text/plain", text: "Hi", size: 2)]]))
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
        let labels = try await store.reader.read { db in try Label.order(Column("name")).fetchAll(db) }
        #expect(labels == [Label(id: "Label_2", name: "Family", kind: .user)])
    }

    private func messageLabels(_ store: MailStore) throws -> [String: Set<String>] {
        try store.reader.read { db in
            var labels: [String: Set<String>] = [:]
            for row in try Row.fetchAll(db, sql: "SELECT messageId, labelId FROM messageLabel") {
                labels[row["messageId"], default: []].insert(row["labelId"])
            }
            return labels
        }
    }

    /// A listing takes every user label id it lacks off the messages, and keeps every system label, listed or not.
    @Test func aListingTakesUnlistedUserLabelsOffMessagesAndKeepsSystemLabels() throws {
        let store = try MailStore.inMemory()
        let system = ["INBOX", "UNREAD", "SENT", "STARRED", "IMPORTANT", "CATEGORY_UPDATES", "CATEGORY_FORUMS"]
        try store.replaceLabels(system.map { Label(id: $0, name: $0, kind: .system) } + [
            Label(id: "Label_1", name: "Receipts", kind: .user),
            Label(id: "Label_2", name: "Family", kind: .user),
            Label(id: "Label_3", name: "Travel", kind: .user),
        ])
        try store.apply(SyncBatch(messages: [
            Fixtures.message("m1", thread: "t1", minutes: 0, labels: [
                "INBOX", "UNREAD", "CATEGORY_UPDATES", "Label_1", "Label_2", "Label_3",
            ]),
            Fixtures.message("m2", thread: "t2", minutes: 1, labels: ["SENT", "STARRED", "CATEGORY_FORUMS", "Label_2"]),
            // Ids the store never had: a user label, a fixed system label and a category Gmail added later.
            Fixtures.message("m3", thread: "t3", minutes: 2, labels: ["INBOX", "IMPORTANT", "CATEGORY_NEW", "Label_9"]),
        ]))

        // Label_2 is deleted, and Label_3 renamed. The listing also leaves out STARRED, IMPORTANT and both
        // categories, as a listing that lacked them would.
        try store.replaceLabels([
            Label(id: "INBOX", name: "INBOX", kind: .system),
            Label(id: "UNREAD", name: "UNREAD", kind: .system),
            Label(id: "SENT", name: "SENT", kind: .system),
            Label(id: "Label_1", name: "Receipts", kind: .user),
            Label(id: "Label_3", name: "Trips", kind: .user),
        ])

        #expect(try messageLabels(store) == [
            "m1": ["INBOX", "UNREAD", "CATEGORY_UPDATES", "Label_1", "Label_3"],
            "m2": ["SENT", "STARRED", "CATEGORY_FORUMS"],
            "m3": ["INBOX", "IMPORTANT", "CATEGORY_NEW"],
        ])
    }

    /// A system label the previous listing named stays on its messages when the next listing lacks it, even with an
    /// id Gmail's fixed set doesn't have.
    @Test func aListingKeepsASystemLabelThePreviousListingNamed() throws {
        let store = try MailStore.inMemory()
        try store.replaceLabels([Label(id: "YELLOW_STAR", name: "YELLOW_STAR", kind: .system)])
        try store.apply(SyncBatch(messages: [
            Fixtures.message("m1", thread: "t1", minutes: 0, labels: ["INBOX", "YELLOW_STAR"]),
        ]))

        try store.replaceLabels([Label(id: "INBOX", name: "INBOX", kind: .system)])

        #expect(try messageLabels(store) == ["m1": ["INBOX", "YELLOW_STAR"]])
    }

    /// A user label id left on messages by a listing before this reconcile, with no stored label, goes at the next.
    @Test func aListingTakesOffAUserLabelAnEarlierListingLeftBehind() throws {
        let store = try MailStore.inMemory()
        try store.apply(SyncBatch(messages: [
            Fixtures.message("m1", thread: "t1", minutes: 0, labels: ["INBOX", "Label_1"]),
        ]))
        #expect(try messageLabels(store) == ["m1": ["INBOX", "Label_1"]])

        try store.replaceLabels([Label(id: "INBOX", name: "INBOX", kind: .system)])

        #expect(try messageLabels(store) == ["m1": ["INBOX"]])
    }
}

@Suite(.timeLimit(.minutes(10)))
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
            lastMessageDate: Fixtures.start.addingTimeInterval(10 * 60), messageCount: 1, isUnread: false,
            visibleMessageIDs: ["b1"], avatarSender: Fixtures.bruno))
    }

    @Test func aReplyAppearsInsideItsThreadNotAsANewRow() async throws {
        let store = try MailStore.inMemory()
        try store.apply(SyncBatch(messages: [
            Fixtures.message("m1", thread: "t1", minutes: 0, from: Fixtures.ada),
            Fixtures.message("m9", thread: "t9", minutes: 10, from: Fixtures.bruno, subject: "Other"),
        ]))

        var inbox = MailStore.inbox.values(in: store.reader).makeAsyncIterator()
        var thread = MailStore.threadMessages(id: "t1").values(in: store.reader).makeAsyncIterator()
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
        #expect(messages[1].message.headers.inReplyTo == "<m1@mail.example.com>")
        #expect(messages[1].message.headers.to == [Fixtures.me])
        #expect(messages[0].message.labelIDs == [Label.inboxID])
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
        var thread = MailStore.threadMessages(id: "t1").values(in: store.reader).makeAsyncIterator()
        #expect(try await inbox.next()?.first?.messageCount == 2)
        #expect(try await thread.next()?.count == 2)

        // The newer message gets the label (and is unread): the row falls back to the older one.
        try store.apply(SyncBatch(labelChanges: [LabelChange(messageID: "m2", added: [label, Label.unreadID])]))
        let row = try #require(try await nextValue(&inbox) { $0.first?.messageCount == 1 }.first)
        #expect(row == InboxThread(
            id: "t1", subject: "Plans", snippet: "Snippet of m1", senderNames: ["Ada Fernsby"],
            lastMessageDate: Fixtures.start, messageCount: 1, isUnread: false, visibleMessageIDs: ["m1"],
            avatarSender: Fixtures.ada))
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
            try Row.fetchAll(
                db, sql: "EXPLAIN QUERY PLAN " + InboxThread.inboxSQL,
                arguments: StatementArguments(ThreadSummary.hiddenLabelIDs)).map { $0["detail"] as String }
        }
        #expect(plan.contains { $0.contains("SEARCH thread USING INDEX thread_on_isInInbox_lastMessageDate_id (isInInbox=?)") },
                "plan: \(plan)")
        // Each row's messages, for its visible ids and its avatar sender, by the index on message(threadId).
        #expect(plan.filter { $0.contains("SEARCH shown USING INDEX") && $0.hasSuffix("(threadId=?)") }.count == 2,
                "plan: \(plan)")
        // The send-as table, a handful of rows, is read whole, once for the query.
        #expect(!plan.contains { $0.contains("SCAN") && $0 != "SCAN sendAs" }, "plan: \(plan)")
        #expect(!plan.contains { $0.contains("TEMP B-TREE") }, "plan: \(plan)")
    }
}

@Suite(.timeLimit(.minutes(10)))
struct FullSyncProgressTests {
    private func listed(_ store: MailStore) throws -> [String] {
        try store.reader.read { db in try String.fetchAll(db, sql: "SELECT threadId FROM fullSyncListedThread ORDER BY threadId") }
    }

    /// A store with inbox threads t1, t2 and t3, and archived thread a1.
    private func storeWithInbox() throws -> MailStore {
        let store = try MailStore.inMemory()
        try store.apply(SyncBatch(messages: [
            Fixtures.message("m1", thread: "t1", minutes: 1),
            Fixtures.message("m2", thread: "t2", minutes: 2),
            Fixtures.message("m3", thread: "t3", minutes: 3),
            Fixtures.message("a1", thread: "a1", minutes: 4, labels: []),
        ]))
        return store
    }

    @Test func eachPageAddsItsListedIDsAndMovesTheToken() throws {
        let store = try storeWithInbox()
        try store.apply(SyncBatch(fullSync: .listed(FullSyncProgress(startHistoryID: "10", pageToken: "p2"), threadIDs: ["t1"])))
        try store.apply(SyncBatch(fullSync: .listed(FullSyncProgress(startHistoryID: "10", pageToken: nil), threadIDs: ["t2", "t1"])))

        #expect(try store.fullSyncProgress() == FullSyncProgress(startHistoryID: "10", pageToken: nil))
        #expect(try listed(store) == ["t1", "t2"])
        #expect(try store.unlistedInboxThreadIDs() == ["t3"])
    }

    @Test func clearingDropsTheProgressAndTheListedIDs() throws {
        let store = try storeWithInbox()
        try store.apply(SyncBatch(fullSync: .listed(FullSyncProgress(startHistoryID: "10", pageToken: "p2"), threadIDs: ["t1"])))
        try store.apply(SyncBatch(historyID: "10", fullSync: .cleared))

        #expect(try store.fullSyncProgress() == nil)
        #expect(try listed(store).isEmpty)
        #expect(try store.historyID() == "10")
        #expect(try store.unlistedInboxThreadIDs() == ["t1", "t2", "t3"])
    }

    /// The progress goes in the page's transaction: a page that fails leaves the progress of the page before it.
    @Test func aFailingPageLeavesTheProgressAsItWas() throws {
        let store = try storeWithInbox()
        try store.apply(SyncBatch(fullSync: .listed(FullSyncProgress(startHistoryID: "10", pageToken: "p2"), threadIDs: ["t1"])))

        let failing = SyncBatch(
            messages: [Fixtures.message("", thread: "t9", minutes: 9)],
            fullSync: .listed(FullSyncProgress(startHistoryID: "10", pageToken: "p3"), threadIDs: ["t2"]))
        #expect(throws: DatabaseError.self) { try store.apply(failing) }
        // And a finish whose history id the schema refuses keeps the progress too.
        #expect(throws: DatabaseError.self) { try store.apply(SyncBatch(historyID: "", fullSync: .cleared)) }

        #expect(try store.fullSyncProgress() == FullSyncProgress(startHistoryID: "10", pageToken: "p2"))
        #expect(try listed(store) == ["t1"])
    }

    /// Listed ids belong to one full sync: a page of a full sync with another start history id drops the old ones.
    @Test func progressWithAnotherStartHistoryIDReplacesTheListedIDs() throws {
        let store = try storeWithInbox()
        try store.apply(SyncBatch(fullSync: .listed(FullSyncProgress(startHistoryID: "10", pageToken: "p2"), threadIDs: ["t1", "t2"])))
        try store.apply(SyncBatch(fullSync: .listed(FullSyncProgress(startHistoryID: "20", pageToken: "q2"), threadIDs: ["t3"])))

        #expect(try store.fullSyncProgress() == FullSyncProgress(startHistoryID: "20", pageToken: "q2"))
        #expect(try listed(store) == ["t3"])
    }

    /// States this store never writes, as another writer could leave them: listed ids with no progress beside them
    /// count for nothing, and the next page drops them.
    @Test func listedIDsWithNoProgressAreIgnoredAndDropped() throws {
        let store = try storeWithInbox()
        try insertRaw(store, "INSERT INTO fullSyncListedThread (threadId) VALUES ('t1'), ('t2')")
        #expect(try store.fullSyncProgress() == nil)
        #expect(try store.unlistedInboxThreadIDs() == ["t1", "t2", "t3"])

        try store.apply(SyncBatch(fullSync: .listed(FullSyncProgress(startHistoryID: "10", pageToken: "p2"), threadIDs: ["t3"])))
        #expect(try listed(store) == ["t3"])
    }

    /// A page token needs a start history id, and neither may be empty: the schema refuses those rows.
    @Test(arguments: [
        "INSERT INTO fullSyncProgress (id, startHistoryId, pageToken) VALUES (1, NULL, 'p2')",
        "INSERT INTO fullSyncProgress (id, startHistoryId, pageToken) VALUES (1, '', 'p2')",
        "INSERT INTO fullSyncProgress (id, startHistoryId, pageToken) VALUES (1, '10', '')",
        "INSERT INTO fullSyncProgress (id, startHistoryId, pageToken) VALUES (2, '10', 'p2')",
        "INSERT INTO fullSyncListedThread (threadId) VALUES ('')",
    ])
    func theSchemaRefusesProgressItCannotResumeFrom(sql: String) throws {
        let store = try MailStore.inMemory()
        #expect(throws: DatabaseError.self) { try insertRaw(store, sql) }
        #expect(try store.fullSyncProgress() == nil)
    }

    /// An empty set of listed ids counts every inbox thread unlisted; a large one counts each by its key.
    @Test func anEmptyOrLargeListedSetIsCountedExactly() throws {
        let store = try storeWithInbox()
        try store.apply(SyncBatch(fullSync: .listed(FullSyncProgress(startHistoryID: "10", pageToken: "p2"), threadIDs: [])))
        #expect(try store.unlistedInboxThreadIDs() == ["t1", "t2", "t3"])

        let many = (0..<20_000).map { "x\($0)" } + ["t2"]
        try store.apply(SyncBatch(fullSync: .listed(FullSyncProgress(startHistoryID: "10", pageToken: "p3"), threadIDs: many)))
        #expect(try store.unlistedInboxThreadIDs() == ["t1", "t3"])
        #expect(try listed(store).count == 20_001)
    }

    /// The reconcile's read goes through the inbox index and looks each thread up in the listed ids by key, so it
    /// reads no archived thread and no listed id it doesn't need.
    @Test func theUnlistedInboxQueryReadsIndexesWithoutAScan() throws {
        let store = try MailStore.inMemory()
        let plan = try store.reader.read { db in
            try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN " + MailStore.unlistedInboxSQL).map { $0["detail"] as String }
        }
        #expect(plan.contains { $0.contains("SEARCH thread USING COVERING INDEX thread_on_isInInbox_lastMessageDate_id (isInInbox=?)") },
                "plan: \(plan)")
        #expect(plan.contains { $0.contains("SEARCH l USING PRIMARY KEY (threadId=?)") }, "plan: \(plan)")
        #expect(!plan.contains { $0.contains("SCAN") }, "plan: \(plan)")
    }

    private func insertRaw(_ store: MailStore, _ sql: String) throws {
        // The store has no raw write. An in-memory store's reader is its writer, a DatabaseQueue.
        guard let queue = store.reader as? DatabaseQueue else { Issue.record("not a queue"); return }
        try queue.write { db in try db.execute(sql: sql) }
    }
}

@Suite(.timeLimit(.minutes(10)))
struct ArchiveOutboxTests {
    @Test(arguments: ["archive", "trash", "label"])
    func mailboxEditRecoveryCountsAndRetriesEveryKind(kind: String) async throws {
        let store = try MailStore.inMemory()
        let accountID = "fixture"
        try store.apply(SyncBatch(messages: [Fixtures.message("m1", thread: "t1", minutes: 0)]))
        let queued: String?
        switch kind {
        case "archive": queued = try store.archive(threadID: "t1", accountID: accountID)
        case "trash": queued = try store.trash(threadID: "t1", accountID: accountID)
        default:
            queued = try store.setLabel(threadID: "t1", accountID: accountID, labelID: "Label_1", add: true)
        }
        let id = try #require(queued)
        try store.recordArchiveFailure(ids: [id], accountID: accountID, retryAt: nil)
        var count = MailStore.parkedArchiveCount(accountID: accountID).values(in: store.reader).makeAsyncIterator()
        #expect(try await nextValue(&count, where: { $0 == 1 }) == 1)

        // This is the inbox banner's shared retry action, including Trash and label-only edits.
        try store.retryParkedArchives(accountID: accountID)
        #expect(try await nextValue(&count, where: { $0 == 0 }) == 0)
        let retried = try #require(try store.pendingArchives(accountID: accountID).first)
        #expect(retried.id == id)
        #expect(!retried.isParked && retried.attempts == 0 && retried.retryAt == nil)
    }

    /// Decision 0164: only the messages the user saw are marked read, once, and a sync that still carries `UNREAD`
    /// doesn't bring it back while the edit is queued.
    @Test func markingReadTargetsOnlyTheSeenUnreadMessages() throws {
        let store = try MailStore.inMemory()
        let unread: Set<String> = [Label.inboxID, Label.unreadID]
        let batch = SyncBatch(messages: [
            Fixtures.message("read", thread: "t1", minutes: 0, labels: [Label.inboxID]),
            Fixtures.message("seen", thread: "t1", minutes: 1, labels: unread),
            Fixtures.message("later", thread: "t1", minutes: 2, labels: unread),
        ])
        try store.apply(batch)
        func unreadIDs() throws -> [String] {
            try store.reader.read { db in try MailStore.fetchThreadMessages("t1", db) }
                .filter { $0.labelIDs.contains(Label.unreadID) }.map(\.id)
        }

        #expect(try store.markRead(threadID: "t1", accountID: "fixture", messageIDs: ["read", "seen"]) != nil)
        let edit = try #require(try store.pendingArchives(accountID: "fixture").first)
        #expect(edit.messageIDs == ["seen"] && edit.labelID == Label.unreadID && !edit.addsLabel)
        #expect(try unreadIDs() == ["later"])
        #expect(try store.threadRows(ids: ["t1"]).first?.isUnread == true)
        #expect(try store.markRead(threadID: "t1", accountID: "fixture", messageIDs: ["read", "seen"]) == nil)

        try store.apply(batch)
        #expect(try unreadIDs() == ["later"])

        #expect(try store.markRead(threadID: "t1", accountID: "fixture", messageIDs: ["later"]) != nil)
        #expect(try store.threadRows(ids: ["t1"]).first?.isUnread == false)
        #expect(try store.inboxStates(threadIDs: ["t1"]) == ["t1": true])
    }

    /// Several conversations marked read, then unread: one action each, of only the messages it changes. Nothing was sent yet,
    /// so the second takes back what the first queued for those messages.
    @Test func bulkReadStateIsOneActionAndTakesBackTheOther() throws {
        let store = try MailStore.inMemory()
        let unread: Set<String> = [Label.inboxID, Label.unreadID]
        let trashed: Set<String> = [Label.trashID, Label.unreadID]
        try store.apply(SyncBatch(messages: [
            Fixtures.message("a1", thread: "a", minutes: 0, labels: [Label.inboxID]),
            Fixtures.message("a2", thread: "a", minutes: 1, labels: unread),
            Fixtures.message("a3", thread: "a", minutes: 2, labels: trashed),
            Fixtures.message("b1", thread: "b", minutes: 3, labels: unread),
            Fixtures.message("c1", thread: "c", minutes: 4, labels: [Label.inboxID]),
            Fixtures.message("d1", thread: "d", minutes: 5, labels: unread),
        ]))
        func queued() throws -> [[String]] { try store.pendingArchives(accountID: "fixture").map(\.messageIDs) }
        func unreadThreads() throws -> Set<String> { Set(try store.threadRows(ids: ["a", "b", "c", "d"]).filter(\.isUnread).map(\.id)) }

        // A reply that the user hasn't seen stays unread.
        #expect(try store.queueBulkEdit(threadIDs: ["d"], accountID: "fixture", edit: .markRead(messageIDs: ["d0"])).isEmpty)
        #expect(try store.queueBulkEdit(threadIDs: ["a", "b", "c"], accountID: "fixture", edit: .markRead(messageIDs: ["a2", "b1"])).count == 2)
        #expect(try queued() == [["a2"], ["b1"]])
        let edits = try store.pendingArchives(accountID: "fixture")
        #expect(edits.allSatisfy { $0.labelID == Label.unreadID && !$0.addsLabel && $0.bulkActionID != nil })
        #expect(Set(edits.map(\.bulkActionID)).count == 1)
        #expect(try unreadThreads() == ["d"])

        #expect(try store.queueBulkEdit(threadIDs: ["a", "b", "c"], accountID: "fixture", edit: .markUnread).count == 2)
        #expect(try queued() == [["a1"], ["c1"]])
        #expect(try store.pendingArchives(accountID: "fixture").allSatisfy { $0.labelID == Label.unreadID && $0.addsLabel })
        #expect(try unreadThreads() == ["a", "b", "c", "d"])
        #expect(try store.inboxThreadIDs() == ["a", "b", "c", "d"])
    }

    @Test func unavailableStoreRejectsTrashAndLabelEdits() throws {
        let store = try MailStore.inMemory(isUnavailableFallback: true)
        try store.apply(SyncBatch(messages: [Fixtures.message("m1", thread: "t1", minutes: 0)]))
        let before = try store.reader.read { db in try MailStore.fetchThreadMessages("t1", db) }
        let denied = CocoaError(.fileWriteUnknown)

        #expect(throws: denied) { try store.trash(threadID: "t1", accountID: "fixture") }
        #expect(throws: denied) { try store.markRead(threadID: "t1", accountID: "fixture", messageIDs: ["m1"]) }
        #expect(throws: denied) {
            try store.setLabel(threadID: "t1", accountID: "fixture", labelID: "Label_1", add: true)
        }

        #expect(try store.pendingArchives(accountID: "fixture").isEmpty)
        #expect(try store.reader.read { db in try MailStore.fetchThreadMessages("t1", db) } == before)
    }

    @Test func returningAnUnsentArchiveToInboxDoesNotAddItsSentReply() throws {
        let store = try MailStore.inMemory()
        try store.apply(SyncBatch(messages: [
            Fixtures.message("inbox", thread: "t1", minutes: 0),
            Fixtures.message("sent", thread: "t1", minutes: 1, labels: ["SENT"]),
        ]))
        let archived = try store.archive(threadID: "t1", accountID: "fixture")
        #expect(archived != nil)
        let inverse = try store.setLabel(threadID: "t1", accountID: "fixture", labelID: Label.inboxID, add: true)
        #expect(inverse == nil)
        #expect(try store.pendingArchives(accountID: "fixture").isEmpty)
        let shown = try store.reader.read { db in try MailStore.fetchThreadMessages("t1", db) }
        #expect(shown.filter { $0.labelIDs.contains(Label.inboxID) }.map(\.id) == ["inbox"])
    }

    @Test func aFreshReadAfterTheLatestDeliverySettlesEarlierAcceptedEditsOnThatThread() throws {
        let store = try MailStore.inMemory()
        let remote = SyncBatch(messages: [Fixtures.message("m1", thread: "t1", minutes: 0)])
        try store.apply(remote)
        let firstID = try #require(try store.setLabel(threadID: "t1", accountID: "fixture", labelID: "Label_1", add: true))
        try store.markArchivesDelivered(ids: [firstID], accountID: "fixture")
        let otherID = try #require(try store.setLabel(threadID: "t1", accountID: "other", labelID: "Label_2", add: true))
        try store.markArchivesDelivered(ids: [otherID], accountID: "other")
        let pendingID = try #require(try store.setLabel(threadID: "t1", accountID: "fixture", labelID: "Label_3", add: true))
        let latestID = try #require(try store.setLabel(threadID: "t1", accountID: "fixture", labelID: "Label_1", add: false))
        try store.markArchivesDelivered(ids: [latestID], accountID: "fixture")
        let newerID = try #require(try store.setLabel(threadID: "t1", accountID: "fixture", labelID: "Label_4", add: true))
        try store.markArchivesDelivered(ids: [newerID], accountID: "fixture")

        #expect(try store.reconcileArchive(id: latestID, accountID: "fixture", with: remote,
                                           ifNothingWrittenSince: store.writeMark()))
        #expect(try store.archivesAwaitingReconciliation().map(\.id) == [otherID, newerID])
        #expect(try store.pendingArchives(accountID: "fixture").map(\.id) == [pendingID])
        let labels = try store.reader.read { db in try MailStore.fetchThreadMessages("t1", db).first?.labelIDs }
        #expect(labels?.contains("Label_1") == false)
    }

    @Test func archiveVerificationCannotRestoreErasedMail() throws {
        let store = try MailStore.inMemory()
        let batch = SyncBatch(messages: [Fixtures.message("m1", thread: "t1", minutes: 0)])
        try store.apply(batch)
        let accountID = "fixture-account"
        let id = try #require(try store.archive(threadID: "t1", accountID: accountID))
        try store.markArchivesDelivered(ids: [id], accountID: accountID)
        try store.eraseAll()
        #expect(try store.reconcileArchive(id: id, accountID: accountID,
                                           with: batch, ifNothingWrittenSince: store.writeMark()))
        #expect(try store.threadRows(ids: ["t1"]).isEmpty)
    }

    @Test func archiveImmediatelyLeavesInboxAndKeepsReadableMail() async throws {
        let store = try MailStore.inMemory()
        let accountID = "fixture-account"
        try store.apply(SyncBatch(messages: [
            Fixtures.message("later", thread: "t1", minutes: 5),
            Fixtures.message("first", thread: "t1", minutes: 0, labels: [Label.inboxID, Label.unreadID]),
            Fixtures.message("archived", thread: "t1", minutes: 1, labels: []),
            Fixtures.message("draft", thread: "t1", minutes: 2, labels: [Label.inboxID, Label.draftID]),
            Fixtures.message("other", thread: "t2", minutes: 3),
        ]))
        let mark = store.writeMark()
        var inbox = MailStore.inbox.values(in: store.reader).makeAsyncIterator()
        #expect(try await inbox.next()?.map(\.id) == ["t1", "t2"])

        try store.archive(threadID: "t1", accountID: accountID)

        #expect(try await inbox.next()?.map(\.id) == ["t2"])
        let queued = try #require(store.pendingArchives(accountID: accountID).first)
        let archivedThreadID = try await store.reader.read { db in
            try String.fetchOne(db, sql: "SELECT threadId FROM outbox WHERE id = ?", arguments: [queued.id])
        }
        #expect(archivedThreadID == "t1")
        #expect(queued.messageIDs == ["first", "later"])
        #expect(try store.threadRows(ids: ["t1"]).first?.messageCount == 3)
        var thread = MailStore.threadMessages(id: "t1").values(in: store.reader).makeAsyncIterator()
        let messages = try #require(try await thread.next())
        #expect(messages.map(\.id) == ["first", "archived", "later"])
        #expect(messages.map { $0.message.labelIDs } == [[Label.unreadID], [], []])
        #expect(try !store.apply(SyncBatch(), ifNothingWrittenSince: mark))

        try store.archive(threadID: "t1", accountID: accountID)
        try store.archive(threadID: "missing", accountID: accountID)
        #expect(try store.pendingArchives(accountID: accountID) == [queued])
    }

    @Test func upgradingV8PreservesCachedMailAndMakesItArchivable() throws {
        let url = try makeStoreURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let queue = try DatabaseQueue(path: url.path(percentEncoded: false))
        try Schema.migrator.migrate(queue, upTo: Schema.v8)
        try queue.write { db in
            try db.execute(sql: """
                INSERT INTO thread (id, subject, isInInbox, messageCount) VALUES ('t1', 'Lunch', 1, 1);
                INSERT INTO message (id, threadId, internalDate, snippet, subject, fromName, fromAddress,
                    toAddresses, ccAddresses, replyToAddresses)
                VALUES ('m1', 't1', 0, 'Lunch plans', 'Lunch', 'Ada Fernsby', 'ada@example.com', '[]', '[]', '[]');
                INSERT INTO messageLabel (messageId, labelId) VALUES ('m1', 'INBOX');
                INSERT INTO messagePart (messageId, partId, position, mimeType, text, size)
                VALUES ('m1', '0', 0, 'text/plain', 'Lunch plans', 11);
                INSERT INTO syncState (id, historyId) VALUES (1, '42');
                """)
        }
        try queue.close()

        let accountID = "fixture-account"
        let archiveID: String
        do {
            let upgraded = try MailStore(url: url)
            #expect(try upgraded.inboxThreadIDs() == ["t1"])
            #expect(try upgraded.threadRows(ids: ["t1"]).map(\.subject) == ["Lunch"])
            #expect(try upgraded.pendingArchives(accountID: accountID).isEmpty)
            archiveID = try #require(try upgraded.archive(threadID: "t1", accountID: accountID))
        }

        let reopened = try MailStore(url: url)
        #expect(try reopened.inboxThreadIDs().isEmpty)
        #expect(try reopened.threadRows(ids: ["t1"]).map(\.subject) == ["Lunch"])
        #expect(try reopened.bodyParts(messageID: "m1").map(\.text) == ["Lunch plans"])
        #expect(try reopened.historyID() == "42")
        let queued = try reopened.pendingArchives(accountID: accountID)
        #expect(queued.map(\.id) == [archiveID])
        #expect(queued.map(\.messageIDs) == [["m1"]])
    }

    @Test func archiveRollsBackAfterTheOutboxInsertAndLabelRemoval() throws {
        let url = try makeStoreURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let accountID = "fixture-account"
        do {
            let store = try MailStore(url: url)
            try store.apply(SyncBatch(messages: [Fixtures.message("m1", thread: "t1", minutes: 0)]))
            let injector = try DatabaseQueue(path: url.path(percentEncoded: false))
            try injector.write { db in
                try db.execute(sql: """
                    CREATE TRIGGER rejectArchive BEFORE UPDATE OF isInInbox ON thread WHEN NEW.isInInbox = 0
                    BEGIN SELECT RAISE(ABORT, 'injected archive failure'); END
                    """)
            }

            #expect(throws: DatabaseError.self) {
                try store.archive(threadID: "t1", accountID: accountID)
            }
            try injector.write { try $0.execute(sql: "DROP TRIGGER rejectArchive") }
            try injector.close()
        }

        let reopened = try MailStore(url: url)
        #expect(try reopened.pendingArchives(accountID: accountID).isEmpty)
        #expect(try reopened.inboxThreadIDs() == ["t1"])
        #expect(try reopened.inboxMessageIDs(among: ["m1"]) == ["m1"])
        let archiveID = try #require(try reopened.archive(threadID: "t1", accountID: accountID))
        #expect(try reopened.pendingArchives(accountID: accountID).map(\.id) == [archiveID])
        #expect(try reopened.inboxThreadIDs().isEmpty)
    }

    @Test func competingArchiveAndSyncKeepLocalIntentAfterReopen() async throws {
        let url = try makeStoreURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let accountID = "fixture-account"
        let original = Fixtures.message("m1", thread: "t1", minutes: 0)
        let snapshot = SyncBatch(messages: [original], historyID: "42")
        let archiveID: String
        do {
            let store = try MailStore(url: url)
            try store.apply(SyncBatch(messages: [original], historyID: "41"))

            // Whichever transaction reaches SQLite first, sync must preserve both the archive and the cursor.
            async let archive = store.archive(threadID: "t1", accountID: accountID)
            async let sync: Void = store.apply(snapshot)
            let (id, _) = try await (archive, sync)
            archiveID = try #require(id)
            #expect(try store.inboxThreadIDs().isEmpty)
            #expect(try store.historyID() == "42")

            // Force both forms of stale INBOX write after the archive, independent of the scheduling above.
            try store.apply(SyncBatch(messages: [original], labelChanges: [
                LabelChange(messageID: "m1", added: [Label.inboxID, Label.unreadID]),
            ], historyID: "43"))
        }

        let reopened = try MailStore(url: url)
        #expect(try reopened.inboxThreadIDs().isEmpty)
        #expect(try reopened.inboxMessageIDs(among: ["m1"]).isEmpty)
        #expect(try reopened.threadRows(ids: ["t1"]).first?.isUnread == true)
        #expect(try reopened.historyID() == "43")
        let queued = try reopened.pendingArchives(accountID: accountID)
        #expect(queued.map(\.id) == [archiveID])
        #expect(queued.map(\.messageIDs) == [["m1"]])
    }

    @Test func archiveTargetsAndOrderSurviveReopen() throws {
        let url = try makeStoreURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let accountID = "fixture-account"
        let otherAccountID = "other-fixture-account"
        let beforeReopen: [QueuedArchive]
        do {
            let store = try MailStore(url: url)
            try store.apply(SyncBatch(messages: [
                Fixtures.message("m1", thread: "t1", minutes: 0),
                Fixtures.message("m2", thread: "t2", minutes: 1),
                Fixtures.message("m3", thread: "t3", minutes: 2),
            ]))
            try store.archive(threadID: "t2", accountID: accountID)
            try store.archive(threadID: "t3", accountID: otherAccountID)
            try store.archive(threadID: "t1", accountID: accountID)
            // A later reply is inbox mail in its own right. The old archive keeps its own targets.
            try store.apply(SyncBatch(messages: [Fixtures.message("new", thread: "t2", minutes: 5)]))
            #expect(try store.inboxThreadIDs() == ["t2"])
            try store.archive(threadID: "t2", accountID: accountID)
            beforeReopen = try store.pendingArchives(accountID: accountID)
        }

        let reopened = try MailStore(url: url)
        let archives = try reopened.pendingArchives(accountID: accountID)
        #expect(archives == beforeReopen)
        let archivedThreadIDs = try reopened.reader.read { db in
            try String.fetchAll(db, sql: "SELECT threadId FROM outbox WHERE accountId = ? ORDER BY sequence",
                                arguments: [accountID])
        }
        #expect(archivedThreadIDs == ["t2", "t1", "t2"])
        #expect(archives.map(\.messageIDs) == [["m2"], ["m1"], ["new"]])
        #expect(Set(archives.map(\.id)).count == 3)
        #expect(try reopened.pendingArchives(accountID: otherAccountID).map(\.messageIDs) == [["m3"]])
        #expect(try reopened.inboxThreadIDs().isEmpty)
    }

    @Test func erasingMailClearsQueuedAndDeliveredArchivesAfterReopen() throws {
        let url = try makeStoreURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let accountID = "fixture-account"
        let nextAccountID = "other-fixture-account"
        let reusedMessage = Fixtures.message("m1", thread: "t1", minutes: 0)
        let deliveredID: String
        do {
            let store = try MailStore(url: url)
            try store.apply(SyncBatch(messages: [
                reusedMessage, Fixtures.message("m2", thread: "t2", minutes: 1),
            ], historyID: "42", fullSync: .listed(
                FullSyncProgress(startHistoryID: "42", pageToken: "page-2"), threadIDs: ["t1"]
            )))
            deliveredID = try #require(try store.archive(threadID: "t1", accountID: accountID))
            try store.markArchivesDelivered(ids: [deliveredID], accountID: accountID)
            try store.archive(threadID: "t2", accountID: accountID)
            #expect(try store.archivesAwaitingReconciliation().map(\.id) == [deliveredID])
            #expect(try store.pendingArchives(accountID: accountID).map(\.messageIDs) == [["m2"]])
            #expect(try store.pendingArchives(accountID: nextAccountID).isEmpty)
            try store.eraseAll()
        }

        let reopened = try MailStore(url: url)
        #expect(try reopened.pendingArchives(accountID: accountID).isEmpty)
        #expect(try reopened.archivesAwaitingReconciliation().isEmpty)
        #expect(try reopened.threadRows(ids: ["t1", "t2"]).isEmpty)
        #expect(try reopened.historyID() == nil)
        #expect(try reopened.fullSyncProgress() == nil)
        #expect(try !reopened.hasSynced())

        try reopened.apply(SyncBatch(messages: [reusedMessage]))
        #expect(try reopened.inboxThreadIDs() == ["t1"])
        let nextArchiveID = try #require(try reopened.archive(threadID: "t1", accountID: nextAccountID))
        #expect(try reopened.pendingArchives(accountID: nextAccountID).map(\.id) == [nextArchiveID])
        #expect(try reopened.pendingArchives(accountID: accountID).isEmpty)
    }

    private func makeStoreURL() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appending(path: "Mail.sqlite")
    }
}
