import Foundation
import GRDB
import Testing
@testable import PillarStore

/// One address as the recipient index answers for it, worked out by `RecipientIndexTests.summaries`.
struct RecipientSummary: Equatable {
    var address: String
    var name: String
    var sentCount: Int
    var lastSent: Int64?
    var lastSeen: Int64
}

extension MailStore {
    /// Every address in the recipient index with what PILLAR-206's ranking needs, by the one query decision 0093
    /// gives, with drafts left out of the sends as decision 0103 narrows it, ordered by address. The app's read of
    /// it, ranked, is `RecipientLookup` (decision 0103).
    func recipientSummaries() throws -> [RecipientSummary] {
        try reader.read { db in
            try Row.fetchAll(db, sql: """
                SELECT r.address,
                  (SELECT n.name FROM recipientAddress n WHERE n.address = r.address AND n.name <> ''
                   ORDER BY n.internalDate DESC, n.rowid DESC LIMIT 1) AS name,
                  COUNT(DISTINCT CASE WHEN r.role IN ('to', 'cc')
                    AND NOT EXISTS (SELECT 1 FROM messageLabel d
                                    WHERE d.messageId = r.messageId AND d.labelId = 'DRAFT')
                    AND (
                      EXISTS (SELECT 1 FROM messageLabel l WHERE l.messageId = r.messageId AND l.labelId = 'SENT')
                      OR lower(m.fromAddress) IN (SELECT lower(address) FROM sendAs
                                                  WHERE isPrimary = 1 OR verificationStatus = 'accepted'))
                    THEN r.messageId END) AS sentCount,
                  MAX(CASE WHEN r.role IN ('to', 'cc')
                    AND NOT EXISTS (SELECT 1 FROM messageLabel d
                                    WHERE d.messageId = r.messageId AND d.labelId = 'DRAFT')
                    AND (
                      EXISTS (SELECT 1 FROM messageLabel l WHERE l.messageId = r.messageId AND l.labelId = 'SENT')
                      OR lower(m.fromAddress) IN (SELECT lower(address) FROM sendAs
                                                  WHERE isPrimary = 1 OR verificationStatus = 'accepted'))
                    THEN r.internalDate END) AS lastSent,
                  MAX(r.internalDate) AS lastSeen
                FROM recipientAddress r JOIN message m ON m.id = r.messageId
                GROUP BY r.address
                ORDER BY r.address
                """).map { row in
                RecipientSummary(address: row["address"], name: row["name"] ?? "", sentCount: row["sentCount"],
                                 lastSent: row["lastSent"], lastSeen: row["lastSeen"])
            }
        }
    }

    /// The addresses whose index rows match `sql`, a condition on `recipientAddress r`, each once, in order.
    func recipientAddresses(where sql: String, _ arguments: StatementArguments = []) throws -> [String] {
        try reader.read { db in
            try String.fetchAll(db, sql: """
                SELECT DISTINCT r.address FROM recipientAddress r WHERE \(sql) ORDER BY r.address
                """, arguments: arguments)
        }
    }

    /// The index's rows, and the names the name match reads: each name an address was given, once
    /// (`recipientPersonNameIndex`).
    func recipientRowCounts() throws -> (rows: Int, names: Int) {
        try reader.read { db in
            (try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM recipientAddress") ?? -1,
             try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM recipientPersonNameIndex") ?? -1)
        }
    }

    /// A condition for `recipientAddresses(where:)`: the row's address was given a name matching the FTS5 query
    /// bound to it, by the name match the lookup reads.
    static let nameMatches = """
        r.address IN (SELECT n.address FROM recipientPersonNameIndex f JOIN recipientPersonName n ON n.id = f.rowid
                      WHERE recipientPersonNameIndex MATCH ?)
        """
}

/// The index of every address in stored mail (`RecipientIndex`, decision 0093). Every address is on example.com.
@Suite(.timeLimit(.minutes(10)))
struct RecipientIndexTests {
    static let ada = EmailAddress(name: "Ada Fernsby", address: "ada@example.com")
    static let me = EmailAddress(name: "Sam Tester", address: "sam@example.com")

    /// Milliseconds since 1970 of `Fixtures.start` plus `minutes`, as the store keeps `internalDate`.
    static func millis(_ minutes: Double) -> Int64 {
        Fixtures.start.addingTimeInterval(minutes * 60).millisecondsSince1970
    }

    static func message(
        _ id: String, minutes: Double, from: EmailAddress = ada, to: [EmailAddress] = [], cc: [EmailAddress] = [],
        replyTo: [EmailAddress] = [], labels: Set<String> = [Label.inboxID]
    ) -> Message {
        Message(
            id: id, threadID: "t-\(id)", internalDate: Fixtures.start.addingTimeInterval(minutes * 60),
            labelIDs: labels, snippet: "",
            headers: MessageHeaders(subject: "Allotment rota", from: from, to: to, cc: cc, replyTo: replyTo))
    }

    private func summary(_ store: MailStore, _ address: String) throws -> RecipientSummary? {
        try store.recipientSummaries().first { $0.address == address }
    }

    // MARK: What is indexed

    @Test func indexesTheSenderAndEveryToCcAndReplyToAddress() throws {
        let store = try MailStore.inMemory()
        try store.apply(SyncBatch(messages: [Self.message(
            "m1", minutes: 1, from: Self.ada,
            to: [EmailAddress(name: "Tomas Brill", address: "tomas@example.com")],
            cc: [EmailAddress(name: "Una Corrie", address: "una@example.com")],
            replyTo: [EmailAddress(name: "Allotment Rota", address: "rota@lists.example.com")])]))
        let summaries = try store.recipientSummaries()
        #expect(summaries.map(\.address) == [
            "ada@example.com", "rota@lists.example.com", "tomas@example.com", "una@example.com",
        ])
        #expect(summaries.map(\.name) == ["Ada Fernsby", "Allotment Rota", "Tomas Brill", "Una Corrie"])
        #expect(summaries.allSatisfy { $0.lastSeen == Self.millis(1) && $0.sentCount == 0 && $0.lastSent == nil })
    }

    @Test func anAddressInTwoCasesIsOneEntry() throws {
        let store = try MailStore.inMemory()
        try store.apply(SyncBatch(messages: [
            Self.message("m1", minutes: 1, to: [EmailAddress(name: "Vera Holt", address: "Vera.Holt@Example.com")]),
            Self.message("m2", minutes: 2, to: [EmailAddress(name: "", address: "vera.holt@example.COM")],
                         cc: [EmailAddress(name: "", address: "VERA.HOLT@EXAMPLE.COM")]),
        ]))
        let vera = try #require(try summary(store, "vera.holt@example.com"))
        #expect(vera == RecipientSummary(address: "vera.holt@example.com", name: "Vera Holt", sentCount: 0,
                                         lastSent: nil, lastSeen: Self.millis(2)))
        #expect(try store.recipientSummaries().count == 2)
    }

    @Test func theNameIsTheNewestNonEmptyOne() throws {
        let store = try MailStore.inMemory()
        let address = "wren@example.com"
        try store.apply(SyncBatch(messages: [
            Self.message("m1", minutes: 1, to: [EmailAddress(name: "Wren Ashdown", address: address)]),
            Self.message("m3", minutes: 3, to: [EmailAddress(name: "Wren A.", address: address)]),
            // Newest, but with no name: the name before it stands.
            Self.message("m4", minutes: 4, cc: [EmailAddress(name: "  ", address: address)]),
            // Stored last but older: it doesn't replace the newer name.
            Self.message("m2", minutes: 2, to: [EmailAddress(name: "W. Ashdown", address: address)]),
        ]))
        let wren = try #require(try summary(store, address))
        #expect(wren.name == "Wren A.")
        #expect(wren.lastSeen == Self.millis(4))
    }

    @Test func countsMailTheAccountSentByLabelOrSendableAddressWithItsNewestDate() throws {
        let store = try MailStore.inMemory()
        try store.replaceSendAs([
            SendAsAddress(address: "sam@example.com", isPrimary: true),
            SendAsAddress(address: "Allotments@Example.com", verificationStatus: SendAsAddress.acceptedStatus),
            SendAsAddress(address: "pending@example.com", verificationStatus: "pending"),
        ])
        let yan = EmailAddress(name: "Yan Moss", address: "yan@example.com")
        try store.apply(SyncBatch(messages: [
            // Sent, by the label, to Yan in To.
            Self.message("s1", minutes: 10, from: EmailAddress(name: "", address: "other@example.com"), to: [yan],
                         labels: ["SENT"]),
            // Sent from the primary address, to Yan in Cc, no SENT label.
            Self.message("s2", minutes: 20, from: Self.me, cc: [yan], labels: []),
            // Sent from an accepted alias, in another case, naming Yan in both To and Cc: one mail.
            Self.message("s3", minutes: 30, from: EmailAddress(name: "", address: "allotments@example.com"),
                         to: [yan], cc: [yan], labels: []),
            // From an unverified alias: not sent by the account.
            Self.message("p1", minutes: 40, from: EmailAddress(name: "", address: "pending@example.com"), to: [yan]),
            // Sent, but Yan only in Reply-To: not counted.
            Self.message("s4", minutes: 50, from: Self.me, replyTo: [yan], labels: ["SENT"]),
            // Received from Yan: seen, not sent.
            Self.message("r1", minutes: 60, from: yan, to: [Self.me]),
        ]))
        let summary = try #require(try summary(store, "yan@example.com"))
        #expect(summary == RecipientSummary(address: "yan@example.com", name: "Yan Moss", sentCount: 3,
                                            lastSent: Self.millis(30), lastSeen: Self.millis(60)))
    }

    @Test func aRelabelChangesTheSentCountInTheSameWrite() throws {
        let store = try MailStore.inMemory()
        let zia = EmailAddress(name: "Zia Penrose", address: "zia@example.com")
        try store.apply(SyncBatch(messages: [Self.message("m1", minutes: 5, from: Self.ada, to: [zia], labels: [])]))
        #expect(try summary(store, "zia@example.com")?.sentCount == 0)

        try store.apply(SyncBatch(labelChanges: [LabelChange(messageID: "m1", added: ["SENT"])]))
        #expect(try summary(store, "zia@example.com")?.sentCount == 1)
        #expect(try summary(store, "zia@example.com")?.lastSent == Self.millis(5))

        try store.apply(SyncBatch(labelChanges: [LabelChange(messageID: "m1", removed: ["SENT"])]))
        #expect(try summary(store, "zia@example.com")?.sentCount == 0)
        #expect(try summary(store, "zia@example.com")?.lastSent == nil)
    }

    @Test func holdsWhatAPrefixMatchOnANameWordTheAddressAndTheDomainNeeds() throws {
        let store = try MailStore.inMemory()
        try store.apply(SyncBatch(messages: [Self.message(
            "m1", minutes: 1, from: EmailAddress(name: "Orla Fenwick-Dunn", address: "orla.f@garden.example.com"),
            to: [EmailAddress(name: "Pip Élan", address: "pip@sheds.example.com"),
                 EmailAddress(name: "", address: "weird\"@name@studio.example.com")])]))

        // A word of the name, by its start, ignoring case and accents.
        func byName(_ prefix: String) throws -> [String] {
            try store.recipientAddresses(
                where: MailStore.nameMatches, [prefix])
        }
        #expect(try byName("\"dun\"*") == ["orla.f@garden.example.com"])
        #expect(try byName("\"ela\"*") == ["pip@sheds.example.com"])
        #expect(try byName("\"fen\"*") == ["orla.f@garden.example.com"])
        // The address by its start, served by the address index.
        #expect(try store.recipientAddresses(where: "r.address >= ? AND r.address < ?", ["orla.", "orla/"])
            == ["orla.f@garden.example.com"])
        // The domain after the last @, by its start.
        #expect(try store.recipientAddresses(where: "r.domain >= ? AND r.domain < ?", ["sheds", "sheet"])
            == ["pip@sheds.example.com"])
        #expect(try store.recipientAddresses(where: "r.domain = ?", ["studio.example.com"]) == ["weird\"@name@studio.example.com"])
    }

    /// A store written while 0093's own name index was kept loses it and its two triggers when it opens, keeps every
    /// row, and still matches names, the ones stored before and after, through the ranking's name index.
    @Test func theMigrationDropsTheUnusedNameTable() throws {
        let queue = try DatabaseQueue()
        let migrations = Schema.migrator.migrations
        let index = try #require(migrations.firstIndex(of: Schema.recipientNameTableDropped))
        try Schema.migrator.migrate(queue, upTo: migrations[index - 1])
        func insertMessage(_ id: String, _ rowID: Int64, from name: String, _ address: String) throws {
            try queue.write { db in
                try db.execute(sql: """
                    INSERT OR IGNORE INTO thread (id, subject, isInInbox, messageCount, lastMessageDate)
                      VALUES ('t1', 'Rota', 1, 1, 1);
                    INSERT INTO message (rowid, id, threadId, internalDate, snippet, subject, fromName, fromAddress,
                      toAddresses, ccAddresses, replyToAddresses)
                    VALUES (?, ?, 't1', ?, '', 'Rota', ?, ?, '[]', '[]', '[]');
                    """, arguments: [rowID, id, rowID, name, address])
                try RecipientIndex.index(rowIDsAfter: rowID - 1, through: rowID, db)
            }
        }
        try insertMessage("m1", 1, from: "Orla Fenwick", "orla@example.com")
        #expect(try queue.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM recipientName") } == 1)

        try Schema.migrator.migrate(queue)
        let (tableKept, triggers, rows) = try queue.read { db in
            (try db.tableExists(RecipientIndex.nameTable),
             try String.fetchAll(db, sql: """
                SELECT name FROM sqlite_master WHERE type = 'trigger' AND name LIKE 'recipientAddress_name_%'
                """),
             try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM recipientAddress"))
        }
        #expect(!tableKept)
        #expect(triggers == [])
        #expect(rows == 1)
        // A row written after it has nothing to write to the dropped table, and both names match.
        try insertMessage("m2", 2, from: "Orla Pike", "orla.pike@example.com")
        let found = try queue.read { db in
            try RecipientLookup.suggestions(matching: "orla", limit: 8, db).map(\.address).sorted()
        }
        #expect(found == ["orla.pike@example.com", "orla@example.com"])
    }

    @Test func applyWritesTheRowsTheFillWrites() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "Store.sqlite")
        let store = try MailStore(url: url)
        try store.apply(SyncBatch(messages: [
            Self.message("m1", minutes: 1, from: EmailAddress(name: " Ada Fernsby ", address: " Ada@Example.COM "),
                         to: [EmailAddress(name: "", address: "x@y@Sub.Example.com"), EmailAddress(address: "")],
                         cc: [Self.me, Self.me], replyTo: [EmailAddress(name: "Rota", address: "noat")]),
            Self.message("m2", minutes: 2, to: [Fixtures.bruno], cc: [Fixtures.cleo]),
        ]))
        let sql = "SELECT messageId, role, address, domain, name, internalDate FROM recipientAddress ORDER BY 1, 2, 3"
        let applied = try store.reader.read { db in try Row.fetchAll(db, sql: sql) }

        // The same messages indexed afresh by the fill's statement, on a connection of its own.
        let queue = try DatabaseQueue(path: url.path(percentEncoded: false))
        let migrated = try queue.write { db in
            try db.execute(sql: "DELETE FROM recipientAddress")
            try RecipientIndex.index(rowIDsAfter: .min, through: .max, db)
            return try Row.fetchAll(db, sql: sql)
        }
        try queue.close()

        #expect(applied.count == 7)
        #expect(applied == migrated)
        let from = try #require(applied.first { $0["messageId"] == "m1" && $0["role"] == "from" })
        #expect(from["address"] == "ada@example.com")
        #expect(from["domain"] == "example.com")
        #expect(from["name"] == "Ada Fernsby")
        #expect(applied.contains { $0["address"] == "x@y@sub.example.com" && $0["domain"] == "sub.example.com" })
        #expect(applied.contains { $0["address"] == "noat" && $0["domain"] == "" })
    }

    // MARK: In step with the store

    @Test func deletingTheOnlyMessageNamingAnAddressRemovesIt() throws {
        let store = try MailStore.inMemory()
        let address = EmailAddress(name: "Quentin Hale", address: "quentin@example.com")
        try store.apply(SyncBatch(messages: [
            Self.message("m1", minutes: 1, cc: [address]),
            Self.message("m2", minutes: 2, to: [Self.me]),
        ]))
        #expect(try summary(store, "quentin@example.com") != nil)

        try store.apply(SyncBatch(deletedMessageIDs: ["m1"]))
        #expect(try summary(store, "quentin@example.com") == nil)
        #expect(try store.recipientSummaries().map(\.address) == ["ada@example.com", "sam@example.com"])
        #expect(try store.recipientAddresses(
            where: MailStore.nameMatches, ["quentin"]) == [])
    }

    @Test func replacingAMessageReplacesItsAddresses() throws {
        let store = try MailStore.inMemory()
        try store.apply(SyncBatch(messages: [Self.message(
            "m1", minutes: 1, to: [EmailAddress(name: "Rhea Old", address: "rhea@example.com")])]))
        try store.apply(SyncBatch(messages: [Self.message(
            "m1", minutes: 1, to: [EmailAddress(name: "Silas New", address: "silas@example.com")])]))

        #expect(try store.recipientSummaries().map(\.address) == ["ada@example.com", "silas@example.com"])
        let counts = try store.recipientRowCounts()
        #expect(counts.rows == 2)
        #expect(counts.names == 2)
        #expect(try store.recipientAddresses(
            where: MailStore.nameMatches, ["rhea"]) == [])
    }

    @Test func eraseAllLeavesTheIndexEmpty() throws {
        let store = try MailStore.inMemory()
        try store.apply(SyncBatch(messages: [
            Self.message("m1", minutes: 1, to: [Self.me], cc: [Fixtures.bruno]),
            Self.message("m2", minutes: 2, from: Fixtures.cleo, replyTo: [Self.ada]),
        ]))
        #expect(try store.recipientRowCounts().rows == 5)

        try store.eraseAll()
        let counts = try store.recipientRowCounts()
        #expect(counts.rows == 0)
        #expect(counts.names == 0)
    }

    @Test func aFailingBatchLeavesTheIndexAsItWas() throws {
        let store = try MailStore.inMemory()
        try store.apply(SyncBatch(messages: [Self.message("m1", minutes: 1, to: [Self.me])]))
        var bad = Self.message("m2", minutes: 2, to: [Fixtures.bruno])
        bad.id = ""
        #expect(throws: (any Error).self) {
            try store.apply(SyncBatch(messages: [Self.message("m3", minutes: 3, to: [Fixtures.cleo]), bad]))
        }
        #expect(try store.recipientSummaries().map(\.address) == ["ada@example.com", "sam@example.com"])
    }

    // MARK: Mail stored before the index

    @Test func mailStoredBeforeTheMigrationIsIndexedByTheFill() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "Before.sqlite")

        func writeStore() throws {
            let queue = try DatabaseQueue(path: url.path(percentEncoded: false))
            try Schema.migrator.migrate(queue, upTo: MigrationFixture.beforeRecipientIndex)
            try queue.write { db in
                #expect(try !db.tableExists("recipientAddress"))
                try db.execute(sql: """
                    INSERT INTO thread (id, subject, isInInbox, messageCount, lastMessageDate) VALUES ('t1', 'Rota', 1, 2, 2);
                    INSERT INTO message (id, threadId, internalDate, snippet, subject, fromName, fromAddress,
                      toAddresses, ccAddresses, replyToAddresses)
                    VALUES ('m1', 't1', 1, '', 'Rota', 'Sam Tester', 'sam@example.com',
                            '[{"name":"Tilly Marsh","address":"Tilly@Example.com"}]', '[]', '[]'),
                           ('m2', 't1', 2, '', 'Re: Rota', 'Tilly Marsh', 'tilly@example.com',
                            '[{"name":"Sam Tester","address":"sam@example.com"}]',
                            '[{"name":"","address":"ulla@example.com"}]',
                            '[{"name":"Rota List","address":"rota@lists.example.com"}]');
                    INSERT INTO messageLabel (messageId, labelId) VALUES ('m1', 'SENT'), ('m2', 'INBOX');
                    """)
            }
            try queue.close()
        }
        try writeStore()

        try await atStorePriority {
            let store = try MailStore(url: url)
            // The migration only records the fill as owed; the fill after launch writes the rows.
            #expect(try store.recipientRowCounts().rows == 0)
            #expect(try store.recipientFillIsOwed())
            try await store.fillRecipientIndex()
            #expect(try !store.recipientFillIsOwed())
            #expect(try store.recipientSummaries() == [
                RecipientSummary(address: "rota@lists.example.com", name: "Rota List", sentCount: 0, lastSent: nil,
                                 lastSeen: 2),
                RecipientSummary(address: "sam@example.com", name: "Sam Tester", sentCount: 0, lastSent: nil,
                                 lastSeen: 2),
                RecipientSummary(address: "tilly@example.com", name: "Tilly Marsh", sentCount: 1, lastSent: 1,
                                 lastSeen: 2),
                RecipientSummary(address: "ulla@example.com", name: "", sentCount: 0, lastSent: nil, lastSeen: 2),
            ])
            // From here, writes keep it: a new message joins the rows the fill wrote.
            try store.apply(SyncBatch(messages: [Self.message("m3", minutes: 1, to: [Fixtures.bruno])]))
            #expect(try self.summary(store, "bruno@example.com")?.name == "Bruno Quill")
            #expect(try self.summary(store, "tilly@example.com")?.sentCount == 1)
        }
    }
}

/// A store written before the recipient index, for the fill's tests: the migration before it, and `count`
/// messages, each from `sender(n)` to `to(n)`, written straight into the tables.
enum MigrationFixture {
    static let beforeRecipientIndex = "v21: durable snooze and service delivery"

    static func sender(_ n: Int) -> String { "sender\(n)@example.com" }
    static func recipient(_ n: Int) -> String { "recipient\(n)@studio.example.com" }

    static func writeStore(at url: URL, count: Int) throws {
        let queue = try DatabaseQueue(path: url.path(percentEncoded: false))
        try Schema.migrator.migrate(queue, upTo: beforeRecipientIndex)
        try queue.write { db in
            try db.execute(sql: """
                INSERT INTO thread (id, subject, isInInbox, messageCount, lastMessageDate) VALUES ('t1', 'Rota', 1, ?, ?)
                """, arguments: [count, count])
            for n in 0..<count {
                try db.execute(sql: """
                    INSERT INTO message (id, threadId, internalDate, snippet, subject, fromName, fromAddress,
                      toAddresses, ccAddresses, replyToAddresses)
                    VALUES (?, 't1', ?, '', 'Rota', ?, ?, ?, '[]', '[]')
                    """, arguments: [
                        "m\(n)", n, "Sender \(n)", sender(n),
                        "[{\"name\":\"Recipient \(n)\",\"address\":\"\(recipient(n))\"}]",
                    ])
            }
        }
        try queue.close()
    }
}

extension MailStore {
    func recipientFillIsOwed() throws -> Bool {
        try reader.read { db in
            try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM recipientIndexFill)") ?? false
        }
    }
}

/// The fill after launch of mail stored before the recipient index (`MailStore.fillRecipientIndex`, decision 0093).
@Suite(.timeLimit(.minutes(10)))
struct RecipientIndexFillTests {
    private func temporaryStoreURL() throws -> (folder: URL, url: URL) {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return (folder, folder.appending(path: "Mail.sqlite"))
    }

    /// A fill stopped partway, as when the app is killed, keeps the batches it wrote, and the index answers from
    /// them; with the store closed and opened again, the next fill carries on and ends with each message's rows once.
    @Test func aFillStoppedPartwayCarriesOnAfterReopening() async throws {
        let (folder, url) = try temporaryStoreURL()
        defer { try? FileManager.default.removeItem(at: folder) }
        let count = MailStore.recipientFillBatchSize * 2 + 50
        try MigrationFixture.writeStore(at: url, count: count)

        try await atStorePriority {
            do {
                // Migrates the file.
                _ = try MailStore(url: url)
                // One batch of the fill, then it stops: what `fillRecipientIndex` writes first.
                let pool = try DatabasePool(path: url.path(percentEncoded: false))
                let done = try await pool.write { db in
                    try RecipientIndex.fillNextBatch(limit: MailStore.recipientFillBatchSize, db)
                }
                #expect(!done)
                try pool.close()
                let store = try MailStore(url: url)
                #expect(try store.recipientRowCounts().rows == 2 * MailStore.recipientFillBatchSize)
                #expect(try store.recipientFillIsOwed())
                // What is filled so far answers: the first batch's addresses, not the rest's.
                let first = try store.recipientAddresses(where: "r.address = ?", [MigrationFixture.recipient(0)])
                #expect(first == [MigrationFixture.recipient(0)])
                let last = try store.recipientAddresses(
                    where: "r.address = ?", [MigrationFixture.recipient(count - 1)])
                #expect(last == [])
            }

            let reopened = try MailStore(url: url)
            #expect(try reopened.recipientRowCounts().rows == 2 * MailStore.recipientFillBatchSize)
            try await reopened.fillRecipientIndex()
            #expect(try !reopened.recipientFillIsOwed())
            let counts = try reopened.recipientRowCounts()
            #expect(counts.rows == 2 * count)
            #expect(counts.names == 2 * count)
            let summaries = try reopened.recipientSummaries()
            #expect(summaries.count == 2 * count)
            for n in [0, MailStore.recipientFillBatchSize - 1, MailStore.recipientFillBatchSize, count - 1] {
                #expect(summaries.contains { $0.address == MigrationFixture.recipient(n) }, "recipient\(n)")
                #expect(summaries.contains { $0.address == MigrationFixture.sender(n) }, "sender\(n)")
            }
            // A fill once done does nothing more.
            try await reopened.fillRecipientIndex()
            #expect(try reopened.recipientRowCounts().rows == 2 * count)
        }
    }

    /// Mail that `apply` writes, replaces or deletes while the fill is owed keeps the rows `apply` gives it: the fill
    /// adds no second row for a message `apply` wrote, nor any for one it deleted, and new mail isn't the fill's.
    @Test func writesDuringTheFillKeepTheirRows() async throws {
        let (folder, url) = try temporaryStoreURL()
        defer { try? FileManager.default.removeItem(at: folder) }
        try MigrationFixture.writeStore(at: url, count: 3)

        try await atStorePriority {
            let store = try MailStore(url: url)
            try store.apply(SyncBatch(
                messages: [
                    RecipientIndexTests.message("m1", minutes: 1, to: [Fixtures.bruno]),
                    RecipientIndexTests.message("m9", minutes: 9, to: [Fixtures.cleo]),
                ],
                deletedMessageIDs: ["m2"]))
            try await store.fillRecipientIndex()

            #expect(try store.recipientSummaries().map(\.address) == [
                "ada@example.com", "bruno@example.com", "cleo@example.com",
                MigrationFixture.recipient(0), MigrationFixture.sender(0),
            ].sorted())
            // m0's two rows, m1's and m9's two each (Ada and the one in To).
            #expect(try store.recipientRowCounts().rows == 6)
        }
    }

    /// A store with no mail owes no fill.
    @Test func anEmptyStoreOwesNoFill() throws {
        let (folder, url) = try temporaryStoreURL()
        defer { try? FileManager.default.removeItem(at: folder) }
        try MigrationFixture.writeStore(at: url, count: 0)
        let store = try MailStore(url: url)
        #expect(try !store.recipientFillIsOwed())
    }
}

/// On the store `InboxPerformanceTests` builds (55,000 messages), written before the recipient index: opening it,
/// which runs the migration, stays under a second, since the migration indexes no message, and the fill after launch
/// then indexes every message. As in `InboxPerformanceTests`, the second is processor time as the quiet Mac Studio would
/// take it, and the migrations' work has a limit of about three times what it took on 2026-12-29: 205 statements, and 86
/// steps and 19 pages a message. Most of that is SQLite's check of foreign keys after each migration, so each new one
/// adds some; indexing the messages took 563 steps each. Nested in `InboxPerformanceTests`, which is serialized, so its
/// fixture build doesn't run beside the others'.
extension InboxPerformanceTests {
    @Suite struct RecipientIndexPerformanceTests {
        static let limit = 1_000.0

        @Test func theMigrationStaysUnder1SecondAndTheFillIndexes55000StoredMessages() async throws {
            let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let messages = InboxPerformanceTests.messages()
            let clock = ContinuousClock()

            let url = folder.appending(path: "Before.sqlite")
            func writeStore() throws {
                let pool = try DatabasePool(path: url.path(percentEncoded: false))
                try Schema.migrator.migrate(pool, upTo: MigrationFixture.beforeRecipientIndex)
                try pool.write { db in try FastFixture.insert(messages, db, indexRecipients: false) }
                try pool.writeWithoutTransaction { db in try db.execute(sql: "PRAGMA wal_checkpoint(TRUNCATE)") }
                try pool.close()
            }
            try writeStore()

            var time = try QuietTime()
            for sample in 0..<3 {
                let copy = folder.appending(path: "Sample\(sample).sqlite")
                try FileManager.default.copyItem(at: url, to: copy)
                _ = try time.measure { try MailStore(url: copy) }
            }
            let counter = StoreWorkCounter()
            try counter.open(url).close()
            let work = counter.work
            let limit = StoreWork(statements: 600, steps: 240 * messages.count, pages: 54 * messages.count)
            let store = try MailStore(url: url)
            #expect(try store.recipientRowCounts().rows == 0, "the migration indexed messages")
            #expect(try store.recipientFillIsOwed())

            // At the store's priority, as `atStorePriority` runs a test's body.
            let fill = try await Task.detached(priority: .userInitiated) {
                let started = clock.now
                try await store.fillRecipientIndex()
                return clock.now - started
            }.value
            let timing = "PillarStore recipient index, \(messages.count) messages: opening the store written before it, which runs the migrations, \(work), limit \(limit); \(time.samples), limit \(Self.limit); the fill after launch \(ms(fill))"
            print(timing)
            Attachment.record(timing, named: "recipient-index-timing.txt")

            let summaries = try store.recipientSummaries()
            // The fixture's four people, each a sender and Sam in every To.
            #expect(summaries.map(\.address) == [
                "ada@example.com", "bruno@example.com", "cleo@example.com", "sam@example.com",
            ])
            #expect(summaries.first?.name == "Ada Fernsby")
            #expect(try store.recipientRowCounts().rows == 2 * messages.count)
            #expect(try !store.recipientFillIsOwed())
            #expect(work.isWithin(limit), "the migrations ran \(work), over \(limit)")
            #expect(time.milliseconds < Self.limit, "opening the store took \(time.samples)")
        }
    }
}

private func ms(_ duration: Duration) -> String {
    let (seconds, attoseconds) = duration.components
    return String(format: "%.1f ms", Double(seconds) * 1_000 + Double(attoseconds) / 1e15)
}
