import Foundation
import GRDB
import Testing
@testable import PillarStore

/// The store's full-text search (`MailStore.search`, `SearchIndex`). Every test reads the store alone: PillarStore
/// has no network code, so none of them can make a request (FR-30's store half).
@Suite(.timeLimit(.minutes(1)))
struct SearchTests {
    private static func plain(_ text: String, id: String = "0") -> MessagePart {
        MessagePart(partID: id, mimeType: "text/plain", text: text, size: text.utf8.count)
    }

    private static func html(_ text: String, id: String = "1") -> MessagePart {
        MessagePart(partID: id, mimeType: "text/html", text: text, size: text.utf8.count)
    }

    private func ids(_ store: MailStore, _ text: String, scope: SearchScope = .inbox) throws -> [String] {
        try store.search(text, scope: scope).map(\.id)
    }

    private func indexCounts(_ store: MailStore) throws -> (index: Int, messages: Int) {
        try store.reader.read { db in
            (try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM messageSearch") ?? -1,
             try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM message") ?? -1)
        }
    }

    // MARK: What is indexed

    @Test func findsMailBySubjectSenderRecipientsAndBody() throws {
        let store = try MailStore.inMemory()
        var message = Fixtures.message("m1", thread: "t1", minutes: 0, from: Fixtures.bruno, subject: "Allotment rota")
        message.headers.cc = [EmailAddress(name: "Dora Pennick", address: "dora@example.com")]
        try store.apply(SyncBatch(messages: [message], bodyParts: ["m1": [Self.plain("Bring the wheelbarrow")]]))

        for text in ["allotment", "Bruno", "bruno@example.com", "Sam Tester", "sam", "Pennick", "dora@example",
                     "wheelbarrow"] {
            #expect(try ids(store, text) == ["t1"], "\(text) found nothing")
        }
        #expect(try ids(store, "compost").isEmpty)
    }

    @Test func anHTMLBodyIsIndexedAsTextBesideThePlainPart() throws {
        let store = try MailStore.inMemory()
        try store.apply(SyncBatch(
            messages: [
                Fixtures.message("m1", thread: "html", minutes: 0, subject: "Newsletter"),
                Fixtures.message("m2", thread: "both", minutes: 1, subject: "Both kinds"),
                Fixtures.message("m3", thread: "stub", minutes: 2, subject: "Receipt"),
            ],
            bodyParts: [
                "m1": [Self.html("<style>.gooseberry { }</style><p>Seed&nbsp;swap on <b>Sunday</b></p>")],
                "m2": [Self.plain("Plain version"), Self.html("<p>Marrow fancy version</p>")],
                "m3": [Self.plain("\r\n"), Self.html("<p>Invoice 4471 from Quill Hardware</p>")],
            ]))

        #expect(try ids(store, "seed swap sunday") == ["html"])
        // Markup and styles aren't words of the mail.
        #expect(try ids(store, "gooseberry").isEmpty)
        #expect(try ids(store, "style").isEmpty)
        #expect(try ids(store, "nbsp").isEmpty)
        #expect(try ids(store, "plain version") == ["both"])
        // The thread shows the HTML, so its words are found though the plain part differs or is only a line break.
        #expect(try ids(store, "marrow fancy") == ["both"])
        #expect(try ids(store, "invoice 4471 quill") == ["stub"])
    }

    @Test func attachmentsAreNotIndexed() throws {
        let store = try MailStore.inMemory()
        let notes = MessagePart(partID: "2", mimeType: "text/plain", filename: "notes.txt", text: "Quince jelly", size: 12)
        let fetched = MessagePart(partID: "3", mimeType: "text/plain", text: "Damson jam", attachmentID: "a3", size: 10)
        try store.apply(SyncBatch(
            messages: [Fixtures.message("m1", thread: "t1", minutes: 0)],
            bodyParts: ["m1": [Self.plain("Body words"), notes, fetched]]))
        #expect(try ids(store, "body") == ["t1"])
        #expect(try ids(store, "quince").isEmpty)
        #expect(try ids(store, "damson").isEmpty)
    }

    // MARK: Kept in step with the messages

    @Test func addingReplacingAndDeletingAMessageUpdatesTheIndex() throws {
        let store = try MailStore.inMemory()
        try store.apply(SyncBatch(messages: [Fixtures.message("m1", thread: "t1", minutes: 0, subject: "Pumpkin show")]))
        #expect(try ids(store, "pumpkin") == ["t1"])

        // The body arrives later, in a batch of its own.
        try store.apply(SyncBatch(bodyParts: ["m1": [Self.plain("Judging at noon")]]))
        #expect(try ids(store, "judging") == ["t1"])

        // Replacing the message's headers reindexes it, and keeps its body.
        try store.apply(SyncBatch(messages: [Fixtures.message("m1", thread: "t1", minutes: 0, subject: "Squash show")]))
        #expect(try ids(store, "pumpkin").isEmpty)
        #expect(try ids(store, "squash") == ["t1"])
        #expect(try ids(store, "judging") == ["t1"])

        // Replacing the body drops the old words.
        try store.apply(SyncBatch(bodyParts: ["m1": [Self.plain("Judging moved to two")]]))
        #expect(try ids(store, "noon").isEmpty)
        #expect(try ids(store, "moved") == ["t1"])

        try store.apply(SyncBatch(deletedMessageIDs: ["m1"]))
        #expect(try ids(store, "squash", scope: .everythingStored).isEmpty)
        #expect(try indexCounts(store) == (0, 0))
    }

    @Test func theIndexHasOneRowPerMessageAfterAMixedBatch() throws {
        let store = try MailStore.inMemory()
        try store.apply(SyncBatch(
            messages: (1...6).map { Fixtures.message("m\($0)", thread: "t\($0 % 3)", minutes: Double($0)) },
            bodyParts: ["m1": [Self.plain("One")], "m2": [Self.html("<p>Two</p>")]]))
        try store.apply(SyncBatch(
            messages: [
                Fixtures.message("m2", thread: "t2", minutes: 2, subject: "Replaced"),
                Fixtures.message("m7", thread: "t1", minutes: 7),
            ],
            labelChanges: [LabelChange(messageID: "m3", removed: [Label.inboxID])],
            deletedMessageIDs: ["m4", "m6"],
            bodyParts: ["m5": [Self.plain("Five")], "missing": [Self.plain("Skipped")]]))
        let counts = try indexCounts(store)
        #expect(counts.messages == 5)
        #expect(counts.index == counts.messages)
        // Every index row is a stored message's.
        let orphans = try store.reader.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM messageSearch WHERE rowid NOT IN (SELECT rowid FROM message)")
        }
        #expect(orphans == 0)

        // Erasing the store empties the index too.
        try store.eraseAll()
        #expect(try indexCounts(store) == (0, 0))
    }

    @Test func aFailingBatchLeavesTheIndexAsItWas() throws {
        let store = try MailStore.inMemory()
        try store.apply(SyncBatch(messages: [Fixtures.message("m1", thread: "t1", minutes: 0, subject: "Kept")]))
        #expect(throws: (any Error).self) {
            try store.apply(SyncBatch(
                messages: [Fixtures.message("m2", thread: "t2", minutes: 1, subject: "Rolled back")],
                historyID: ""))
        }
        #expect(try ids(store, "rolled").isEmpty)
        #expect(try ids(store, "kept") == ["t1"])
        #expect(try indexCounts(store) == (1, 1))
    }

    // MARK: Results

    @Test func returnsEachThreadOnceNewestFirstAsInboxRows() throws {
        let store = try MailStore.inMemory()
        try store.apply(SyncBatch(messages: [
            Fixtures.message("a1", thread: "older", minutes: 1, subject: "Plum harvest"),
            Fixtures.message("a2", thread: "older", minutes: 2, subject: "Re: Plum harvest"),
            Fixtures.message("a3", thread: "older", minutes: 3, subject: "Re: Plum harvest"),
            Fixtures.message("b1", thread: "newer", minutes: 4, from: Fixtures.bruno, subject: "Plum chutney"),
        ]))
        let results = try store.search("plum")
        #expect(results.map(\.id) == ["newer", "older"])
        let inbox = try store.reader.read(InboxThread.fetchInbox)
        #expect(results == inbox, "search rows differ from the inbox rows for the same threads")
        #expect(try store.search("plum", limit: 1).map(\.id) == ["newer"])
    }

    @Test func everyWordMustMatchEachAsAPrefix() throws {
        let store = try MailStore.inMemory()
        try store.apply(SyncBatch(messages: [
            Fixtures.message("m1", thread: "both", minutes: 1, subject: "Greenhouse heater"),
            Fixtures.message("m2", thread: "one", minutes: 2, subject: "Greenhouse glass"),
        ]))
        #expect(try ids(store, "green heat") == ["both"])
        #expect(try ids(store, "greenhouse") == ["one", "both"])
        #expect(try ids(store, "house").isEmpty, "a word matches from its start only")
        #expect(try ids(store, "greenhouse shed").isEmpty)
    }

    @Test func textWithNoWordFindsNothing() throws {
        let store = try MailStore.inMemory()
        try store.apply(SyncBatch(messages: [Fixtures.message("m1", thread: "t1", minutes: 0)]))
        for text in ["", "   ", "\"\"", "*", "-", "()", ":", "\u{301}"] {
            #expect(try ids(store, text, scope: .everythingStored).isEmpty, "\(text.debugDescription) found mail")
        }
    }

    @Test func aMatchInATrashedSpamOrDraftMessageDoesNotFindItsThread() throws {
        let store = try MailStore.inMemory()
        try store.apply(SyncBatch(messages: [
            Fixtures.message("m1", thread: "t1", minutes: 1, subject: "Beans"),
            Fixtures.message("m2", thread: "t1", minutes: 2, subject: "Trashed turnip", labels: [Label.trashID]),
            Fixtures.message("m3", thread: "t1", minutes: 3, subject: "Spam turnip", labels: [Label.spamID]),
            Fixtures.message("m4", thread: "t1", minutes: 4, subject: "Draft turnip", labels: [Label.draftID]),
        ]))
        #expect(try ids(store, "beans") == ["t1"])
        #expect(try ids(store, "turnip", scope: .everythingStored).isEmpty)
    }

    @Test(arguments: [
        (SearchScope.inbox, "thread_on_isInInbox_lastMessageDate_id (isInInbox=?)"),
        (.everythingStored, "thread_on_lastMessageDate_id"),
    ])
    func theSearchWalksThreadsByTheirDateIndexWithoutASort(scope: SearchScope, index: String) throws {
        let store = try MailStore.inMemory()
        let plan = try store.reader.read { db in
            try Row.fetchAll(
                db, sql: "EXPLAIN QUERY PLAN " + SearchIndex.searchSQL(scope),
                arguments: StatementArguments(["\"x\"*"]) + StatementArguments(ThreadSummary.hiddenLabelIDs)
                    + StatementArguments([50])
            ).map { $0["detail"] as String }
        }
        #expect(plan.contains { $0.contains("USING INDEX \(index)") }, "plan: \(plan)")
        #expect(plan.contains { $0.contains("SEARCH m EXISTS USING INDEX") && $0.hasSuffix("(threadId=?)") }, "plan: \(plan)")
        #expect(!plan.contains { $0.contains("TEMP B-TREE") }, "plan: \(plan)")
        #expect(!plan.contains { $0.contains("rowid=?") }, "plan: \(plan)")
    }

    // MARK: Scope

    /// The scopes over one store: an inbox thread, an archived one and threads whose every message is in Trash or
    /// Spam, all matching.
    private func scopedStore() throws -> MailStore {
        let store = try MailStore.inMemory()
        try store.apply(SyncBatch(messages: [
            Fixtures.message("i1", thread: "inbox", minutes: 1, subject: "Rhubarb crowns"),
            Fixtures.message("a1", thread: "archived", minutes: 2, subject: "Rhubarb forcing", labels: []),
            Fixtures.message("x1", thread: "trashed", minutes: 3, subject: "Rhubarb trash",
                             labels: [Label.inboxID, Label.trashID]),
            Fixtures.message("s1", thread: "spam", minutes: 4, subject: "Rhubarb spam", labels: [Label.spamID]),
            Fixtures.message("y1", thread: "mixed", minutes: 5, subject: "Rhubarb mixed", labels: [Label.trashID]),
            Fixtures.message("y2", thread: "mixed", minutes: 6, subject: "Rhubarb mixed", labels: [Label.spamID]),
        ]))
        return store
    }

    /// FR-28: by default, search looks only at the threads the inbox shows, so an archived thread that matches is
    /// left out.
    @Test func FR28_anArchivedThreadIsAbsentFromADefaultSearch() throws {
        let store = try scopedStore()
        #expect(try store.search("rhubarb").map(\.id) == ["inbox"])
        #expect(try ids(store, "rhubarb", scope: .inbox) == ["inbox"])
        #expect(try ids(store, "forcing").isEmpty)
    }

    /// FR-29's store half: searching everything stored finds the archived thread too, but not a thread whose every
    /// message is in Trash or Spam.
    @Test func FR29_searchingEverythingStoredFindsTheArchivedThread() throws {
        let store = try scopedStore()
        #expect(try ids(store, "rhubarb", scope: .everythingStored) == ["archived", "inbox"])
        #expect(try ids(store, "forcing", scope: .everythingStored) == ["archived"])
    }

    /// FR-30's store half: a cached thread is found by reading the store alone, as with no network. The store
    /// module has no network code, and the search is a read of the database.
    @Test func FR30_aCachedThreadIsFoundFromTheStoreAlone() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "Mail.sqlite")
        do {
            let store = try MailStore(url: url)
            try store.apply(SyncBatch(
                messages: [Fixtures.message("m1", thread: "cached", minutes: 0, subject: "Seed order")],
                bodyParts: ["m1": [Self.plain("Twelve packets of parsnip")]], historyID: "7"))
        }
        // Opened afresh, as on a launch in airplane mode.
        let reopened = try MailStore(url: url)
        #expect(try reopened.search("parsnip packets").map(\.id) == ["cached"])
    }

    // MARK: The user's text

    @Test(arguments: [
        "\"leek", "leek\"", "\"leek trench\"", "leek*", "*leek", "-leek", "leek -trench", "subject:leek",
        "body: leek", "leek NEAR trench", "NEAR(leek trench)", "(leek", "leek)", "leek) OR (trench",
        "leek AND", "{subject}: leek", "^leek", "leek + trench", "leek'", "leek; DROP TABLE message",
    ])
    func syntaxInTheTextIsSearchedAsPlainWords(text: String) throws {
        let store = try MailStore.inMemory()
        try store.apply(SyncBatch(messages: [
            Fixtures.message("m1", thread: "t1", minutes: 0, subject: "Leek trench, subject and body: AND OR NEAR drop table message"),
        ]))
        #expect(try ids(store, text) == ["t1"], "\(text) didn't find the thread")
    }

    @Test func syntaxWordsAreSearchedForNotObeyed() throws {
        let store = try MailStore.inMemory()
        try store.apply(SyncBatch(messages: [
            Fixtures.message("m1", thread: "leek", minutes: 0, subject: "Leek"),
            Fixtures.message("m2", thread: "near", minutes: 1, subject: "Leek near the gate"),
        ]))
        // `NOT` and `OR` are words the mail must hold, not operators that would widen or narrow the search.
        #expect(try ids(store, "leek OR gate") == [])
        #expect(try ids(store, "leek NOT gate") == [])
        #expect(try ids(store, "leek NEAR") == ["near"])
        #expect(try ids(store, "subject:gate") == [])
    }

    @Test func theQueryPassesEachWordQuotedWithAPrefixStar() {
        #expect(SearchIndex.matchQuery("Leek trench") == "\"Leek\"* \"trench\"*")
        #expect(SearchIndex.matchQuery("\"a\" -b c:d NEAR(e*) {f}") == "\"a\"* \"b\"* \"c\"* \"d\"* \"NEAR\"* \"e\"* \"f\"*")
        #expect(SearchIndex.matchQuery("ada@example.com") == "\"ada\"* \"example\"* \"com\"*")
        #expect(SearchIndex.matchQuery(" \" * - : ( ) ") == nil)
    }

    @Test func matchingIgnoresCaseAndAccents() throws {
        let store = try MailStore.inMemory()
        try store.apply(SyncBatch(
            messages: [Fixtures.message("m1", thread: "t1", minutes: 0, subject: "Café ÉLAN Straße")],
            bodyParts: ["m1": [Self.plain("Crème brûlée at Zoë's, Øresund")]]))
        for text in ["cafe", "CAFÉ", "café", "elan", "élan", "straße", "STRAßE",
                     "creme brulee", "CRÈME", "zoe", "Zoë", "øresund", "ØRESUND"] {
            #expect(try ids(store, text) == ["t1"], "\(text) found nothing")
        }
        // An accent typed as a combining mark matches one stored precomposed, and the other way round.
        #expect(try ids(store, "cre\u{300}me") == ["t1"])
        try store.apply(SyncBatch(messages: [
            Fixtures.message("m2", thread: "t2", minutes: 1, subject: "Ne\u{301}ro decomposed"),
        ]))
        #expect(try ids(store, "Néro") == ["t2"])
        #expect(try ids(store, "nero") == ["t2"])
    }

    /// The `unicode61` tokenizer splits words at spaces and punctuation and has no dictionary for languages written
    /// without spaces: a run of Chinese or Japanese characters is one word, found by its start (decision 0056).
    @Test func cjkTextIsFoundByWholeRunsAndTheirStarts() throws {
        let store = try MailStore.inMemory()
        try store.apply(SyncBatch(
            messages: [Fixtures.message("m1", thread: "t1", minutes: 0, subject: "会議の予定")],
            bodyParts: ["m1": [Self.plain("東京タワー、北京 天安门。서울 시청")]]))
        for text in ["会議の予定", "会議", "東京タワー", "東京", "北京", "天安门", "서울", "시청"] {
            #expect(try ids(store, text) == ["t1"], "\(text) found nothing")
        }
        // The middle of a run isn't the start of a word.
        #expect(try ids(store, "タワー").isEmpty)
        #expect(try ids(store, "予定").isEmpty)
    }
}

// MARK: Migration

@Suite(.timeLimit(.minutes(1)))
struct SearchMigrationTests {
    /// A store written at v5, before the index, with mail in it: v6 indexes that mail, plain and HTML bodies alike,
    /// and the index has one row per message.
    @Test func aV5DatabaseWithMailIsIndexedByV6() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "Mail.sqlite")

        do {
            let queue = try DatabaseQueue(path: url.path(percentEncoded: false))
            try Schema.migrator.migrate(queue, upTo: Schema.v5)
            try queue.write { db in
                #expect(try !db.tableExists("messageSearch"))
                try db.execute(sql: """
                    INSERT INTO thread (id, subject, isInInbox, messageCount, lastMessageDate)
                    VALUES ('t1', 'Fence posts', 1, 1, 2), ('t2', 'Archived', 0, 1, 1), ('t3', 'Headers only', 1, 1, 3);
                    INSERT INTO message (id, threadId, internalDate, snippet, subject, fromName, fromAddress,
                      toAddresses, ccAddresses, replyToAddresses)
                    VALUES ('m1', 't1', 2, '', 'Fence posts', 'Ada Fernsby', 'ada@example.com',
                            '[{"name":"Sam Tester","address":"sam@example.com"}]', '[]', '[]'),
                           ('m2', 't2', 1, '', 'Archived', 'Bruno Quill', 'bruno@example.com', '[]',
                            '[{"name":"Dora Pennick","address":"dora@example.com"}]', '[]'),
                           ('m3', 't3', 3, '', 'Headers only', '', 'cleo@example.com', '[]', '[]', '[]');
                    INSERT INTO messageLabel (messageId, labelId) VALUES ('m1', 'INBOX'), ('m3', 'INBOX');
                    INSERT INTO messagePart (messageId, partId, position, mimeType, filename, text, attachmentId, size)
                    VALUES ('m1', '0', 0, 'text/plain', NULL, 'Creosote the posts', NULL, 18),
                           ('m2', '0', 0, 'text/html', NULL, '<p>Hedge&amp;ditch</p>', NULL, 22),
                           ('m2', '1', 1, 'text/plain', 'list.txt', 'Attached secateurs', NULL, 18);
                    INSERT INTO syncState (id, historyId) VALUES (1, '42');
                    """)
            }
            try queue.close()
        }

        let store = try MailStore(url: url)
        #expect(try store.reader.read { db in try Schema.migrator.appliedIdentifiers(db).contains(Schema.v6) })
        #expect(try store.search("creosote").map(\.id) == ["t1"])
        #expect(try store.search("sam tester").map(\.id) == ["t1"])
        #expect(try store.search("cleo").map(\.id) == ["t3"])
        #expect(try store.search("hedge ditch", scope: .everythingStored).map(\.id) == ["t2"])
        #expect(try store.search("pennick", scope: .everythingStored).map(\.id) == ["t2"])
        #expect(try store.search("secateurs", scope: .everythingStored).isEmpty)
        // The migration left the rest of the store as it was.
        #expect(try store.historyID() == "42")
        let counts = try store.reader.read { db in
            (try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM messageSearch"),
             try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM message"))
        }
        #expect(counts.0 == 3 && counts.1 == 3)
        // And keeps it in step from there.
        try store.apply(SyncBatch(deletedMessageIDs: ["m1"]))
        #expect(try store.search("creosote").isEmpty)
    }
}
