import Foundation
import GRDB
import Testing
@testable import PillarStore

/// The store's full-text search (`MailStore.search`, `SearchIndex`). Every test reads the store alone: PillarStore
/// has no network code, so none of them can make a request (FR-30's store half).
@Suite(.timeLimit(.minutes(10)))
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
                arguments: StatementArguments(ThreadSummary.hiddenLabelIDs) + ["\"x\"*"]
                    + StatementArguments(ThreadSummary.hiddenLabelIDs)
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

// MARK: Migration and the fill after launch

/// Mail stored before the index (a store written at v5) is indexed after launch by `MailStore.fillSearchIndex`, not
/// by the migration (migration v7, decision 0059, PILLAR-149).
@Suite(.timeLimit(.minutes(10)))
struct SearchFillTests {
    private func temporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private func counts(_ reader: any DatabaseReader) throws -> (index: Int, distinct: Int, messages: Int, owed: Bool) {
        try reader.read { db in
            (try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM messageSearch") ?? -1,
             try Int.fetchOne(db, sql: "SELECT COUNT(DISTINCT rowid) FROM messageSearch") ?? -1,
             try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM message") ?? -1,
             try SearchIndex.fillIsOwed(db))
        }
    }

    /// A store written at v5 with three messages: an inbox thread with a plain body, an archived thread with an
    /// HTML body and an attachment, and an inbox thread with headers only.
    private func writeSmallV5Store(at url: URL) throws {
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
                       ('m2', '0', 0, 'text/html', NULL, '<p>Hedge&amp;ditch, the rhubarb bed</p>', NULL, 22),
                       ('m2', '1', 1, 'text/plain', 'list.txt', 'Attached secateurs', NULL, 18);
                INSERT INTO syncState (id, historyId) VALUES (1, '42');
                """)
        }
        try queue.close()
    }

    /// A store written at v5 with `count` inbox messages, one per thread, each with a newsletter-style HTML body of
    /// about 10 KB: a style sheet, nested layout tables, links, images and entities, as most bulk mail is. Message
    /// `n` is `m<n>` in thread `t<n>`, and its body holds the word `issue<n>`.
    private func writeLargeV5Store(at url: URL, count: Int) throws {
        let queue = try DatabaseQueue(path: url.path(percentEncoded: false))
        try Schema.migrator.migrate(queue, upTo: Schema.v5)
        let style = String(repeating: ".col td { padding: 0 12px; font: 15px/1.4 Helvetica, Arial, sans-serif; } ", count: 12)
        let story = """
            <tr><td class="col"><table role="presentation" width="100%" cellpadding="0" cellspacing="0"><tr>
            <td><img src="https://news.example.com/img/hero.png" width="560" alt="Allotment news"></td></tr><tr><td>
            <h2 style="margin:0;color:#2a5d34">Seed swap &amp; plant sale</h2><p style="margin:8px 0">Bring your spare
            seedlings to the hut on Sunday&nbsp;morning. Ada Fernsby will run the tombola &mdash; tickets &pound;1.
            <a href="https://news.example.com/r/abc123?utm_source=mail">Read more&nbsp;&rarr;</a></p></td></tr>
            </table></td></tr>
            """
        let stories = String(repeating: story, count: 14)
        try queue.write { db in
            let thread = try db.makeStatement(sql: """
                INSERT INTO thread (id, subject, isInInbox, messageCount, lastMessageDate) VALUES (?, ?, 1, 1, ?)
                """)
            let message = try db.makeStatement(sql: """
                INSERT INTO message (id, threadId, internalDate, snippet, subject, fromName, fromAddress,
                  toAddresses, ccAddresses, replyToAddresses)
                VALUES (?, ?, ?, '', ?, 'Allotment Society', 'news@example.com',
                  '[{"name":"Sam Tester","address":"sam@example.com"}]', '[]', '[]')
                """)
            let label = try db.makeStatement(sql: "INSERT INTO messageLabel (messageId, labelId) VALUES (?, 'INBOX')")
            let part = try db.makeStatement(sql: """
                INSERT INTO messagePart (messageId, partId, position, mimeType, filename, text, attachmentId, size)
                VALUES (?, '0', 0, 'text/html', NULL, ?, NULL, ?)
                """)
            for n in 0..<count {
                let html = """
                    <!DOCTYPE html><html><head><meta charset="utf-8"><title>Issue \(n)</title><style>\(style)</style>
                    </head><body><!-- preheader --><table role="presentation" width="600" align="center">
                    <tr><td><p>Newsletter issue\(n)</p></td></tr>\(stories)</table></body></html>
                    """
                try thread.execute(arguments: ["t\(n)", "Issue \(n)", n])
                try message.execute(arguments: ["m\(n)", "t\(n)", n, "Issue \(n)"])
                try label.execute(arguments: ["m\(n)"])
                try part.execute(arguments: ["m\(n)", html, html.utf8.count])
            }
        }
        try queue.close()
    }

    /// Opening a store that owes the index for 5,000 HTML mails parses no HTML and indexes no message: the
    /// migration only records the fill as owed, so it finishes within the bound. What stands for the 500 ms, on a busy
    /// machine as on a quiet one (`InboxPerformanceTests` says why):
    /// - The migrations run as many statements for 5,000 mails as for 5: none runs for each mail.
    /// - Their work (`StoreWork`) has a limit of about twice what it took on 2026-12-29: 569 steps and 107 pages a mail.
    ///   Nearly all of it is SQLite's check of foreign keys after each migration, so each new migration adds about 20 and
    ///   4: raise the limit when only that reaches it.
    /// - Opening the store takes under 500 ms of processor time, as the quiet Mac Studio would take it (`QuietTime`).
    ///   A migration that turned the mails' HTML to text goes over this, even in one statement.
    @Test func migratingAStoreOf5000HTMLMailsIndexesNothingAndFinishesWithin500ms() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "Mail.sqlite")
        try writeLargeV5Store(at: url, count: 5_000)
        var time = try QuietTime()
        for sample in 0..<5 {
            let copy = folder.appending(path: "Sample\(sample).sqlite")
            try FileManager.default.copyItem(at: url, to: copy)
            _ = try time.measure { try MailStore(url: copy) }
        }

        func migrationWork(at url: URL) throws -> StoreWork {
            let counter = StoreWorkCounter()
            try counter.open(url).close()
            return counter.work
        }
        let smallURL = folder.appending(path: "Small.sqlite")
        try writeLargeV5Store(at: smallURL, count: 5)
        let small = try migrationWork(at: smallURL)
        let work = try migrationWork(at: url)
        let cost = "Migrating a v5 store of 5,000 HTML mails to the latest version: \(work); of 5: \(small); \(time.samples)"
        print(cost)
        Attachment.record(cost, named: "search-migration-cost.txt")

        #expect(work.statements == small.statements, "a migration ran statements for each mail: \(cost)")
        #expect(work.steps <= 1_100 * 5_000 && work.pages <= 210 * 5_000, "\(cost)")
        #expect(time.milliseconds < 500, "\(cost), over the 500 ms bound")
        let store = try MailStore(url: url)
        #expect(try store.reader.read { db in try Schema.migrator.appliedIdentifiers(db).contains(Schema.v7) })
        let after = try counts(store.reader)
        #expect(after.index == 0, "the migration indexed \(after.index) messages")
        #expect(after.messages == 5_000 && after.owed)
        #expect(try store.search("issue42").isEmpty)
    }

    /// FR-28 and FR-29: once the fill after launch finishes, mail stored before the index is found, the inbox thread
    /// by the default search and the archived thread only with everything stored, plain and HTML bodies alike.
    @Test func FR28_FR29_mailStoredBeforeTheIndexIsFoundInBothScopesOnceTheFillFinishes() async throws {
        try await atStorePriority {
            let folder = try temporaryFolder()
            defer { try? FileManager.default.removeItem(at: folder) }
            let url = folder.appending(path: "Mail.sqlite")
            try writeSmallV5Store(at: url)

            let store = try MailStore(url: url)
            // Until the fill runs, nothing stored before the index is found.
            #expect(try store.search("creosote").isEmpty)
            try await store.fillSearchIndex()

            #expect(try store.search("creosote").map(\.id) == ["t1"])
            #expect(try store.search("sam tester").map(\.id) == ["t1"])
            #expect(try store.search("cleo").map(\.id) == ["t3"])
            // FR-28: the archived thread is absent from the default search. FR-29: with everything stored, it appears.
            #expect(try store.search("rhubarb").isEmpty)
            #expect(try store.search("hedge ditch rhubarb", scope: .everythingStored).map(\.id) == ["t2"])
            #expect(try store.search("pennick", scope: .everythingStored).map(\.id) == ["t2"])
            #expect(try store.search("secateurs", scope: .everythingStored).isEmpty)
            // The rest of the store is as it was, the fill is no longer owed, and the index has one row per message.
            #expect(try store.historyID() == nil && store.hasSynced())  // v8 owes a full sync (decision 0064)
            let after = try counts(store.reader)
            #expect(after.index == 3 && after.distinct == 3 && after.messages == 3 && !after.owed)
            // A second fill does nothing, and the index keeps in step from here.
            try await store.fillSearchIndex()
            #expect(try counts(store.reader).index == 3)
            try store.apply(SyncBatch(deletedMessageIDs: ["m1"]))
            #expect(try store.search("creosote").isEmpty)
        }
    }

    /// A fill stopped partway, as when the app is killed, keeps the batches it wrote; with the store closed and opened
    /// again, the next fill carries on and ends with exactly one index row per message.
    @Test func anInterruptedFillCarriesOnAfterReopeningAndEndsWithOneRowPerMessage() async throws {
        try await atStorePriority {
            let folder = try temporaryFolder()
            defer { try? FileManager.default.removeItem(at: folder) }
            let url = folder.appending(path: "Mail.sqlite")
            try writeLargeV5Store(at: url, count: 250)

            do {
                // Migrates the file.
                _ = try MailStore(url: url)
                // One batch of the fill, then it stops: what `fillSearchIndex` writes first, for the lowest rowids.
                let pool = try DatabasePool(path: url.path(percentEncoded: false))
                let rows = try await pool.read { db in
                    try SearchIndex.pendingRows(after: .min, limit: MailStore.fillBatchSize, db)
                }
                try await pool.write { db in try SearchIndex.writeIfStillMissing(rows, db) }
                let partway = try counts(pool)
                #expect(partway.index == MailStore.fillBatchSize && partway.messages == 250 && partway.owed)
                try pool.close()
            }

            let reopened = try MailStore(url: url)
            #expect(try counts(reopened.reader).index == MailStore.fillBatchSize)
            try await reopened.fillSearchIndex()
            let after = try counts(reopened.reader)
            #expect(after.index == 250 && after.distinct == 250 && after.messages == 250 && !after.owed)
            // Every message's row is its own: each issue number finds its one thread.
            for n in [0, 99, 100, 249] {
                #expect(try reopened.search("issue\(n)").map(\.id) == ["t\(n)"], "issue\(n)")
            }
        }
    }

    /// Mail that `apply` writes while the fill is owed, even between a batch's read and its write, is indexed once,
    /// from what `apply` wrote: the fill skips a message that has a row or is gone.
    @Test func mailAppliedDuringTheFillIsIndexedOnce() async throws {
        try await atStorePriority {
            let folder = try temporaryFolder()
            defer { try? FileManager.default.removeItem(at: folder) }
            let url = folder.appending(path: "Mail.sqlite")
            try writeLargeV5Store(at: url, count: 20)
            let store = try MailStore(url: url)

            // The fill works out a batch...
            let pool = try DatabasePool(path: url.path(percentEncoded: false))
            let rows = try await pool.read { db in try SearchIndex.pendingRows(after: .min, limit: 10, db) }
            #expect(rows.map(\.messageID) == (0..<10).map { "m\($0)" })

            // ...then, before it writes, a sync rewrites a message in that batch and one after it, deletes one in it, and
            // adds a new one.
            let rewritten = Fixtures.message("m3", thread: "t3", minutes: 0, subject: "Issue 3, corrected")
            let later = Fixtures.message("m15", thread: "t15", minutes: 0, subject: "Issue 15, corrected")
            let added = Fixtures.message("new1", thread: "new", minutes: 1, subject: "Plot inspection")
            try store.apply(SyncBatch(
                messages: [rewritten, later, added],
                deletedMessageIDs: ["m5"],
                bodyParts: [
                    "m3": [MessagePart(partID: "0", mimeType: "text/plain", text: "Marrows", size: 7)],
                    "m15": [MessagePart(partID: "0", mimeType: "text/plain", text: "Parsnips", size: 8)],
                ]))
            #expect(try counts(store.reader).index == 3)

            try await pool.write { db in try SearchIndex.writeIfStillMissing(rows, db) }
            try pool.close()
            try await store.fillSearchIndex()

            let after = try counts(store.reader)
            #expect(after.messages == 20)
            #expect(after.index == 20 && after.distinct == 20 && !after.owed)
            // The rewritten messages are indexed from what `apply` wrote, not from the batch worked out before it.
            #expect(try store.search("marrows").map(\.id) == ["t3"])
            #expect(try store.search("issue3").isEmpty)
            #expect(try store.search("parsnips").map(\.id) == ["t15"])
            #expect(try store.search("issue15").isEmpty)
            #expect(try store.search("issue5").isEmpty)
            #expect(try store.search("inspection").map(\.id) == ["new"])
        }
    }

    /// A store that ran v6 when v6 still filled the index (every message has a row) gets v7's marker if it holds
    /// mail; the fill then finds nothing to write and clears it.
    @Test func aStoreAlreadyIndexedByV6NeedsNoFill() async throws {
        try await atStorePriority {
            let folder = try temporaryFolder()
            defer { try? FileManager.default.removeItem(at: folder) }
            let url = folder.appending(path: "Mail.sqlite")
            try writeSmallV5Store(at: url)
            do {
                let queue = try DatabaseQueue(path: url.path(percentEncoded: false))
                try Schema.migrator.migrate(queue, upTo: Schema.v6)
                // As v6 did before PILLAR-149.
                try await queue.write { db in
                    for id in try String.fetchAll(db, sql: "SELECT id FROM message") {
                        try SearchIndex.reindex(messageID: id, db)
                    }
                }
                try queue.close()
            }
            let store = try MailStore(url: url)
            #expect(try counts(store.reader).owed)
            try await store.fillSearchIndex()
            let after = try counts(store.reader)
            #expect(after.index == 3 && after.distinct == 3 && !after.owed)
            #expect(try store.search("creosote").map(\.id) == ["t1"])
        }
    }

    /// An empty store owes no fill: a new install, or a store that never held mail.
    @Test func anEmptyStoreOwesNoFill() throws {
        let store = try MailStore.inMemory()
        #expect(try !counts(store.reader).owed)
    }
}
