import Foundation
import GRDB
import Testing
@testable import PillarStore

/// How compose's recipient lookup ranks the people it finds (`RecipientLookup`, decision 0103): the people the
/// account emailed first, by how often and then how lately, then everyone else by their newest mail. Every date is
/// fixed, a whole number of minutes after `Fixtures.start`; every address is on example.com.
@Suite(.timeLimit(.minutes(1)))
struct RecipientRankingTests {
    static let me = Fixtures.me
    static let alias = EmailAddress(name: "Sam at Work", address: "sam.alias@example.com")
    static let pendingAlias = EmailAddress(name: "Sam Pending", address: "sam.pending@example.com")
    static let mara = EmailAddress(name: "Mara Lind", address: "mara@example.com")
    static let mabel = EmailAddress(name: "Mabel Ortiz", address: "mabel@example.com")
    static let milo = EmailAddress(name: "Milo Grant", address: "milo@example.com")
    static let mina = EmailAddress(name: "Mina Holt", address: "mina@example.com")
    static let bruno = Fixtures.bruno

    static func message(
        _ id: String, minutes: Double, from: EmailAddress, to: [EmailAddress] = [me], cc: [EmailAddress] = [],
        replyTo: [EmailAddress] = [], labels: Set<String> = [Label.inboxID]
    ) -> Message {
        Message(
            id: id, threadID: "t-\(id)", internalDate: Fixtures.start.addingTimeInterval(minutes * 60),
            labelIDs: labels, snippet: "",
            headers: MessageHeaders(subject: "Weekend plans", from: from, to: to, cc: cc, replyTo: replyTo))
    }

    /// Mail sent by the account, with Gmail's `SENT` label.
    static func sent(_ id: String, minutes: Double, to: [EmailAddress], cc: [EmailAddress] = []) -> Message {
        message(id, minutes: minutes, from: me, to: to, cc: cc, labels: [Label.sentID])
    }

    /// A store with the account's send-as list: Sam's primary address, an accepted alias and a pending one.
    static func store(_ messages: [Message]) throws -> MailStore {
        let store = try MailStore.inMemory()
        try store.replaceSendAs([
            SendAsAddress(address: me.address, displayName: me.name, isPrimary: true, isDefault: true),
            SendAsAddress(address: alias.address, displayName: alias.name, verificationStatus: "accepted"),
            SendAsAddress(address: pendingAlias.address, displayName: pendingAlias.name, verificationStatus: "pending"),
        ])
        try store.apply(SyncBatch(messages: messages))
        return store
    }

    static func addresses(_ store: MailStore, _ text: String) async throws -> [String] {
        try await store.recipientSuggestions(matching: text).map(\.address)
    }

    // MARK: Every address in stored mail

    /// An address that is only ever in a message's To or Cc, never a sender, is found, by its address, its domain
    /// and its name.
    @Test func anAddressOnlyInToOrCcIsFound() async throws {
        let store = try Self.store([
            Self.message("m1", minutes: 1, from: Self.bruno, to: [Self.me, Self.mara], cc: [Self.milo]),
        ])
        #expect(try await Self.addresses(store, "mara") == ["mara@example.com"])
        #expect(try await Self.addresses(store, "grant") == ["milo@example.com"])
        #expect(try await store.recipientSuggestions(matching: "milo@") == [
            RecipientSuggestion(name: "Milo Grant", address: "milo@example.com"),
        ])
        #expect(try await Self.addresses(store, "example.com")
            == ["mara@example.com", "milo@example.com", "bruno@example.com", "sam@example.com"].sorted())
    }

    /// So is an address only ever in a Reply-To.
    @Test func anAddressOnlyInReplyToIsFound() async throws {
        let store = try Self.store([Self.message("m1", minutes: 1, from: Self.bruno, replyTo: [Self.mina])])
        #expect(try await Self.addresses(store, "mina") == ["mina@example.com"])
    }

    // MARK: The emailed first

    /// Mara, emailed once long ago, comes before Mabel and Milo, who wrote since and were never emailed.
    @Test func anEmailedAddressComesBeforeEveryOneNeverEmailed() async throws {
        let store = try Self.store([
            Self.sent("s1", minutes: 1, to: [Self.mara]),
            Self.message("m2", minutes: 20, from: Self.mabel),
            Self.message("m3", minutes: 30, from: Self.milo),
        ])
        #expect(try await Self.addresses(store, "m")
            == ["mara@example.com", "milo@example.com", "mabel@example.com"])
    }

    /// Cc counts as emailed, as To does.
    @Test func ccOfSentMailCountsAsEmailed() async throws {
        let store = try Self.store([
            Self.sent("s1", minutes: 1, to: [Self.bruno], cc: [Self.mara]),
            Self.message("m2", minutes: 20, from: Self.mabel),
        ])
        #expect(try await Self.addresses(store, "ma") == ["mara@example.com", "mabel@example.com"])
    }

    /// Mail from a sendable address counts as sent with no `SENT` label: the primary address and the accepted
    /// alias, in any case; mail from the pending alias doesn't.
    @Test func mailFromASendableAddressCountsAsSent() async throws {
        let store = try Self.store([
            Self.message("a1", minutes: 1, from: Self.me, to: [Self.mara]),
            Self.message("a2", minutes: 2, from: EmailAddress(name: "", address: "SAM.ALIAS@example.com"),
                         to: [Self.milo]),
            Self.message("a3", minutes: 3, from: Self.pendingAlias, to: [Self.mina]),
            Self.message("m4", minutes: 40, from: Self.mabel),
        ])
        #expect(try await Self.addresses(store, "m")
            == ["milo@example.com", "mara@example.com", "mabel@example.com", "mina@example.com"])
    }

    /// A draft from the primary address wasn't sent, so its To and Cc aren't emailed; once Gmail sends it, taking
    /// `DRAFT` off and putting `SENT` on, they are.
    @Test func aDraftIsNotASendUntilItIsSent() async throws {
        let store = try Self.store([
            Self.message("d1", minutes: 1, from: Self.me, to: [Self.mara], cc: [Self.mina], labels: [Label.draftID]),
            Self.message("m2", minutes: 20, from: Self.milo),
        ])
        #expect(try await Self.addresses(store, "m")
            == ["milo@example.com", "mara@example.com", "mina@example.com"])
        try store.apply(SyncBatch(labelChanges: [
            LabelChange(messageID: "d1", added: [Label.sentID], removed: [Label.draftID]),
        ]))
        #expect(try await Self.addresses(store, "m")
            == ["mara@example.com", "mina@example.com", "milo@example.com"])
    }

    /// Being the sender or the Reply-To of sent mail isn't being emailed, and nor is being in the To of mail
    /// received.
    @Test func onlyToAndCcOfSentMailCount() async throws {
        let store = try Self.store([
            Self.message("s1", minutes: 1, from: Self.mara, to: [Self.bruno], replyTo: [Self.milo],
                         labels: [Label.sentID]),
            Self.message("m2", minutes: 2, from: Self.bruno, to: [Self.mabel]),
            Self.message("m3", minutes: 3, from: Self.mina),
        ])
        // Only Bruno was emailed; the rest by their newest mail: Mina and Sam (in m3's To) at 3, then by address.
        #expect(try await Self.addresses(store, "example")
            == ["bruno@example.com", "mina@example.com", "sam@example.com", "mabel@example.com",
                "mara@example.com", "milo@example.com"])
    }

    // MARK: Among the emailed

    /// Milo, emailed three times, comes before Mara, emailed twice, though Mara's last send is the newer.
    @Test func moreSendsRankHigher() async throws {
        let store = try Self.store([
            Self.sent("s1", minutes: 1, to: [Self.milo]),
            Self.sent("s2", minutes: 2, to: [Self.milo]),
            Self.sent("s3", minutes: 3, to: [Self.milo]),
            Self.sent("s4", minutes: 10, to: [Self.mara]),
            Self.sent("s5", minutes: 11, to: [Self.mara]),
        ])
        #expect(try await Self.addresses(store, "m") == ["milo@example.com", "mara@example.com"])
    }

    /// An address in both the To and the Cc of one sent message was emailed once.
    @Test func oneMessageIsOneSendWhateverItsRoles() async throws {
        let store = try Self.store([
            Self.sent("s1", minutes: 1, to: [Self.mara], cc: [Self.mara]),
            Self.sent("s2", minutes: 2, to: [Self.milo]),
        ])
        // One send each: the newer send, Milo's, first.
        #expect(try await Self.addresses(store, "m") == ["milo@example.com", "mara@example.com"])
    }

    /// For equal counts the newer send ranks higher, whatever mail came from either since.
    @Test func forEqualCountsTheNewerSendRanksHigher() async throws {
        let store = try Self.store([
            Self.sent("s1", minutes: 1, to: [Self.milo]),
            Self.sent("s2", minutes: 5, to: [Self.mara]),
            Self.sent("s3", minutes: 6, to: [Self.milo]),
            Self.sent("s4", minutes: 7, to: [Self.mara]),
            // Milo wrote last, which doesn't move him above Mara's newer send.
            Self.message("m5", minutes: 50, from: Self.milo),
        ])
        #expect(try await Self.addresses(store, "m") == ["mara@example.com", "milo@example.com"])
    }

    // MARK: Among the rest

    @Test func amongTheRestTheNewerMailRanksHigher() async throws {
        let store = try Self.store([
            Self.message("m1", minutes: 1, from: Self.milo),
            Self.message("m2", minutes: 2, from: Self.bruno, to: [Self.mara]),
            Self.message("m3", minutes: 3, from: Self.mabel),
            Self.message("m4", minutes: 4, from: Self.bruno, cc: [Self.milo]),
        ])
        #expect(try await Self.addresses(store, "m")
            == ["milo@example.com", "mabel@example.com", "mara@example.com"])
    }

    /// Addresses the rules can't tell apart come in address order, the same on every call.
    @Test func theOrderIsTheSameOnEveryCall() async throws {
        let store = try Self.store([
            Self.message("m1", minutes: 1, from: Self.bruno, to: [Self.milo, Self.mina, Self.mara, Self.mabel]),
            Self.sent("s2", minutes: 2, to: [Self.milo, Self.mara]),
        ])
        let first = try await Self.addresses(store, "m")
        #expect(first == ["mara@example.com", "milo@example.com", "mabel@example.com", "mina@example.com"])
        for _ in 0..<5 {
            #expect(try await Self.addresses(store, "m") == first)
        }
    }

    /// The limit keeps the highest ranked, so an emailed address is listed though eight newer senders match.
    @Test func theLimitKeepsTheHighestRanked() async throws {
        var messages = (1...10).map {
            Self.message("m\($0)", minutes: Double(100 + $0),
                         from: EmailAddress(name: "Mo \($0)", address: "mo\($0)@example.com"))
        }
        messages.append(Self.sent("s1", minutes: 1, to: [Self.mara]))
        let store = try Self.store(messages)
        let found = try await Self.addresses(store, "m")
        #expect(found.count == 8)
        #expect(found.first == "mara@example.com")
        #expect(Array(found.dropFirst()) == (4...10).reversed().map { "mo\($0)@example.com" })
    }

    // MARK: Following the store

    /// Whether mail was sent is read as the lookup runs: a `SENT` label added later makes its To emailed, and
    /// taking it off undoes that.
    @Test func aRelabelMovesAnAddress() async throws {
        let store = try Self.store([
            Self.message("m1", minutes: 1, from: Self.bruno, to: [Self.mara]),
            Self.message("m2", minutes: 2, from: Self.milo),
        ])
        #expect(try await Self.addresses(store, "m") == ["milo@example.com", "mara@example.com"])
        try store.apply(SyncBatch(labelChanges: [LabelChange(messageID: "m1", added: [Label.sentID])]))
        #expect(try await Self.addresses(store, "m") == ["mara@example.com", "milo@example.com"])
        try store.apply(SyncBatch(labelChanges: [LabelChange(messageID: "m1", removed: [Label.sentID])]))
        #expect(try await Self.addresses(store, "m") == ["milo@example.com", "mara@example.com"])
    }

    /// A deleted message's addresses are gone from the next lookup, and its sends no longer count.
    @Test func aDeletedMessagesAddressesAreGone() async throws {
        let store = try Self.store([
            Self.sent("s1", minutes: 1, to: [Self.mara]),
            Self.message("m2", minutes: 2, from: Self.milo, cc: [Self.mina]),
            Self.message("m3", minutes: 3, from: Self.mabel),
        ])
        #expect(try await Self.addresses(store, "m")
            == ["mara@example.com", "mabel@example.com", "milo@example.com", "mina@example.com"])
        try store.apply(SyncBatch(deletedMessageIDs: ["m2", "s1"]))
        #expect(try await Self.addresses(store, "m") == ["mabel@example.com"])
        #expect(try await Self.addresses(store, "mina").isEmpty)
    }

    /// A store emptied at sign-out suggests no one.
    @Test func anEmptiedStoreSuggestsNoOne() async throws {
        let store = try Self.store([
            Self.sent("s1", minutes: 1, to: [Self.mara]),
            Self.message("m2", minutes: 2, from: Self.milo),
        ])
        #expect(try await !Self.addresses(store, "m").isEmpty)
        try store.eraseAll()
        #expect(try await Self.addresses(store, "m").isEmpty)
        #expect(try await Self.addresses(store, "example").isEmpty)
    }
    /// Accepting an alias makes the mail sent from it count, and removing it undoes that.
    @Test func aSendAsChangeMovesAnAddress() async throws {
        let store = try Self.store([
            Self.message("p1", minutes: 1, from: Self.pendingAlias, to: [Self.mara]),
            Self.message("m2", minutes: 2, from: Self.milo),
        ])
        #expect(try await Self.addresses(store, "m") == ["milo@example.com", "mara@example.com"])
        try store.replaceSendAs([
            SendAsAddress(address: Self.me.address, displayName: Self.me.name, isPrimary: true, isDefault: true),
            SendAsAddress(address: Self.pendingAlias.address, displayName: "", verificationStatus: "accepted"),
        ])
        #expect(try await Self.addresses(store, "m") == ["mara@example.com", "milo@example.com"])
        try store.replaceSendAs([
            SendAsAddress(address: Self.me.address, displayName: Self.me.name, isPrimary: true, isDefault: true),
        ])
        #expect(try await Self.addresses(store, "m") == ["milo@example.com", "mara@example.com"])
    }

    /// The ranking's one row per address, kept by triggers, always equals what the index's rows give when worked
    /// out from scratch (`recipientSummaries`, decision 0093's query), through every kind of write: new mail, a
    /// message written again with other people, a draft sent, a relabel, a send-as change, and deletes.
    @Test func theRankingAlwaysMatchesTheIndexsRows() throws {
        let store = try Self.store([
            Self.sent("s1", minutes: 1, to: [Self.mara, Self.milo], cc: [Self.mara]),
            Self.sent("s2", minutes: 2, to: [Self.mara]),
            Self.message("m3", minutes: 3, from: Self.milo, cc: [Self.mina], replyTo: [Self.mabel]),
            Self.message("a4", minutes: 4, from: Self.pendingAlias, to: [Self.mabel]),
            Self.message("d5", minutes: 5, from: Self.me, to: [Self.mina], labels: [Label.draftID]),
        ])
        try Self.expectRankingMatchesRows(store)
        // The draft sent, written again with `SENT` in place of `DRAFT`.
        try store.apply(SyncBatch(messages: [Self.sent("d5", minutes: 5, to: [Self.mina])]))
        try Self.expectRankingMatchesRows(store)
        // s2 written again, now to Milo.
        try store.apply(SyncBatch(messages: [Self.sent("s2", minutes: 2, to: [Self.milo], cc: [Self.mina])]))
        try Self.expectRankingMatchesRows(store)
        try store.apply(SyncBatch(labelChanges: [
            LabelChange(messageID: "m3", added: [Label.sentID]), LabelChange(messageID: "s1", removed: [Label.sentID]),
        ]))
        try Self.expectRankingMatchesRows(store)
        try store.replaceSendAs([
            SendAsAddress(address: Self.pendingAlias.address, displayName: "", isPrimary: true, isDefault: true),
        ])
        try Self.expectRankingMatchesRows(store)
        // The newest send to Mina and the newest mail naming Mabel go.
        try store.apply(SyncBatch(deletedMessageIDs: ["s2", "a4"]))
        try Self.expectRankingMatchesRows(store)
        try store.eraseAll()
        try Self.expectRankingMatchesRows(store)
        #expect(try store.reader.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM recipientPersonName") } == 0)
    }

    private static func expectRankingMatchesRows(_ store: MailStore, sourceLocation: SourceLocation = #_sourceLocation) throws {
        let ranked = try store.reader.read { db in
            try Row.fetchAll(db, sql: """
                SELECT address, sentCount, lastSent, lastSeen,
                  (SELECT group_concat(name, '|') FROM (SELECT name FROM recipientPersonName n
                   WHERE n.address = p.address ORDER BY name)) AS names
                FROM recipientPerson p ORDER BY address
                """).map { row in
                RankedAddress(address: row["address"], sentCount: row["sentCount"], lastSent: row["lastSent"],
                              lastSeen: row["lastSeen"], names: row["names"] ?? "")
            }
        }
        let fromRows = try store.recipientSummaries().map { summary in
            let names = try store.reader.read { db in
                try String.fetchOne(db, sql: """
                    SELECT group_concat(name, '|') FROM (SELECT DISTINCT name FROM recipientAddress
                    WHERE address = ? AND name <> '' ORDER BY name)
                    """, arguments: [summary.address]) ?? ""
            }
            return RankedAddress(address: summary.address, sentCount: summary.sentCount, lastSent: summary.lastSent,
                                 lastSeen: summary.lastSeen, names: names)
        }
        #expect(ranked == fromRows, sourceLocation: sourceLocation)
        // The name index holds each address's names once.
        let indexed = try store.reader.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM recipientPersonNameIndex") ?? -1
        }
        #expect(indexed == ranked.map { $0.names.isEmpty ? 0 : $0.names.split(separator: "|").count }.reduce(0, +),
                sourceLocation: sourceLocation)
    }

    private struct RankedAddress: Equatable {
        var address: String
        var sentCount: Int
        var lastSent: Int64?
        var lastSeen: Int64
        var names: String
    }

    /// A store written before the ranking keeps its index rows. Opening it runs the migration, which ranks nothing,
    /// so the lookup answers only from mail written since; the fill after launch ranks every row.
    @Test func mailIndexedBeforeTheRankingIsRankedByTheFill() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "Before.sqlite")
        let migrations = Schema.migrator.migrations
        let index = try #require(migrations.firstIndex(of: Schema.recipientRanking))
        do {
            let queue = try DatabaseQueue(path: url.path(percentEncoded: false))
            try Schema.migrator.migrate(queue, upTo: migrations[index - 1])
            try await queue.write { db in
                try db.execute(sql: """
                    INSERT INTO sendAs (address, displayName, isPrimary, isDefault, verificationStatus, position)
                    VALUES ('sam@example.com', 'Sam Tester', 1, 1, NULL, 0);
                    INSERT INTO thread (id, subject, isInInbox, messageCount, lastMessageDate) VALUES ('t1', 'Plans', 1, 2, 2);
                    INSERT INTO message (id, threadId, internalDate, snippet, subject, fromName, fromAddress,
                      toAddresses, ccAddresses, replyToAddresses)
                    VALUES ('m1', 't1', 60000, '', 'Plans', 'Sam Tester', 'sam@example.com',
                            '[{"name":"Mara Lind","address":"mara@example.com"}]', '[]', '[]'),
                           ('m2', 't1', 120000, '', 'Plans', 'Milo Grant', 'milo@example.com',
                            '[{"name":"Sam Tester","address":"sam@example.com"}]', '[]', '[]');
                    INSERT INTO messageLabel (messageId, labelId) VALUES ('m2', 'INBOX');
                    DELETE FROM recipientIndexFill;
                    """)
                try RecipientIndex.index(rowIDsAfter: 0, through: Int64.max, db)
            }
            try queue.close()
        }

        try await atStorePriority {
            let store = try MailStore(url: url)
            #expect(try await Self.addresses(store, "m").isEmpty)
            // Mail written before the fill is ranked meanwhile.
            try store.apply(SyncBatch(messages: [Self.message("m3", minutes: 3, from: Self.mabel)]))
            #expect(try await Self.addresses(store, "m") == ["mabel@example.com"])
            try await store.fillRecipientIndex()
            #expect(try await Self.addresses(store, "m")
                == ["mara@example.com", "mabel@example.com", "milo@example.com"])
            try Self.expectRankingMatchesRows(store)
        }
    }

    // MARK: The rebuild in batches

    /// A store file with the account's send-as list and `messages`, and a second connection to it, which waits for
    /// the store's writer rather than failing, for a test to step the rebuild through.
    private static func fileStore(_ messages: [Message], in folder: URL) throws -> (MailStore, DatabaseQueue) {
        let url = folder.appending(path: "Mail.sqlite")
        let store = try MailStore(url: url)
        try store.replaceSendAs([
            SendAsAddress(address: me.address, displayName: me.name, isPrimary: true, isDefault: true),
            SendAsAddress(address: alias.address, displayName: alias.name, verificationStatus: "accepted"),
        ])
        try store.apply(SyncBatch(messages: messages))
        var configuration = Configuration()
        configuration.busyMode = .timeout(10)
        return (store, try DatabaseQueue(path: url.path(percentEncoded: false), configuration: configuration))
    }

    private static func temporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// Leaves the ranking as a store indexed before the ranking's migration has it: every row's `isSend` 0, no
    /// person and no name, and the rebuild owed from the start.
    private static func oweRebuild(_ queue: DatabaseQueue) throws {
        try queue.write { db in
            try db.execute(sql: """
                UPDATE recipientAddress SET isSend = 0;
                DELETE FROM recipientPersonName;
                DELETE FROM recipientPerson;
                INSERT INTO recipientRankingFill (id) VALUES (1);
                """)
        }
    }

    private static func rankingBatchIsOwed(_ store: MailStore) throws -> Bool {
        try store.reader.read { try Bool.fetchOne($0, sql: "SELECT EXISTS (SELECT 1 FROM recipientRankingFill)") }
            ?? false
    }

    static let rebuildMail = [
        sent("s1", minutes: 1, to: [mara, milo], cc: [mara]),
        sent("s2", minutes: 2, to: [mara, bruno]),
        message("m3", minutes: 3, from: milo, cc: [mina], replyTo: [mabel]),
        message("a4", minutes: 4, from: alias, to: [mabel, mina]),
        message("d5", minutes: 5, from: me, to: [mina], labels: [Label.draftID]),
        message("m6", minutes: 6, from: bruno, to: [me, mara]),
    ]

    /// The rebuild, a batch per transaction, ends with the ranking the rows give, whatever its batch size: with
    /// one row a batch every address and every row is a batch of its own, and with more the batches split the
    /// rows and the addresses in other places. It owes nothing once done.
    @Test(arguments: [1, 2, 3, 7, 5_000])
    func theRebuildInBatchesRanksEveryRow(limit: Int) throws {
        let folder = try Self.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (store, queue) = try Self.fileStore(Self.rebuildMail, in: folder)
        defer { try? queue.close() }
        try Self.oweRebuild(queue)
        #expect(try store.reader.read { try RecipientLookup.suggestions(matching: "m", limit: 8, $0) }.isEmpty)

        var batches = 0
        while try !queue.write({ try RecipientIndex.rebuildNextRankingBatch(limit: limit, $0) }) {
            batches += 1
            #expect(batches < 100)
        }
        #expect(try !Self.rankingBatchIsOwed(store))
        try Self.expectRankingMatchesRows(store)
        let rows = try store.reader.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM recipientAddress") } ?? 0
        if limit == 1 { #expect(batches > rows) }
        #expect(try queue.write { try RecipientIndex.rebuildNextRankingBatch(limit: limit, $0) })
    }

    /// Writes between the rebuild's batches, of every kind, to addresses it has ranked and to ones it hasn't yet,
    /// end with the ranking the rows give.
    @Test func writesBetweenTheRebuildsBatchesKeepTheRanking() throws {
        let folder = try Self.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (store, queue) = try Self.fileStore(Self.rebuildMail, in: folder)
        defer { try? queue.close() }
        try Self.oweRebuild(queue)

        let writes: [() throws -> Void] = [
            { try store.apply(SyncBatch(messages: [Self.sent("s7", minutes: 7, to: [Self.mina], cc: [Self.bruno])])) },
            { try store.apply(SyncBatch(labelChanges: [LabelChange(messageID: "m3", added: [Label.sentID])])) },
            { try store.apply(SyncBatch(messages: [Self.sent("d5", minutes: 5, to: [Self.mina, Self.mabel])])) },
            { try store.apply(SyncBatch(deletedMessageIDs: ["s2"])) },
            { try store.replaceSendAs([
                SendAsAddress(address: Self.me.address, displayName: Self.me.name, isPrimary: true, isDefault: true),
            ]) },
            { try store.apply(SyncBatch(messages: [Self.message("m3", minutes: 3, from: Self.mabel, to: [Self.milo])])) },
            { try store.apply(SyncBatch(labelChanges: [LabelChange(messageID: "s1", removed: [Label.sentID])])) },
            { try store.apply(SyncBatch(deletedMessageIDs: ["m6"])) },
        ]
        var next = 0
        while try !queue.write({ try RecipientIndex.rebuildNextRankingBatch(limit: 2, $0) }) {
            if next < writes.count {
                try writes[next]()
                next += 1
            }
        }
        #expect(next == writes.count)
        try Self.expectRankingMatchesRows(store)
        // Writes after it keep it too.
        try store.apply(SyncBatch(messages: [Self.sent("s8", minutes: 8, to: [Self.milo])]))
        try Self.expectRankingMatchesRows(store)
    }

    /// A sign-out partway through the rebuild empties the store and the ranking and owes no more of it, so the
    /// fill after it does nothing, and mail stored after it is ranked as it is written. Stopped once in each pass:
    /// working out the sends, and ranking the people.
    @Test(arguments: [1, 12])
    func aSignOutDuringTheRebuildEmptiesTheStore(batchesBefore: Int) async throws {
        let folder = try Self.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        // All of it at the store's priority, so no read here waits on a store queue made at a lower one.
        try await atStorePriority {
            let (store, queue) = try Self.fileStore(Self.rebuildMail, in: folder)
            defer { try? queue.close() }
            try Self.oweRebuild(queue)
            for _ in 0..<batchesBefore {
                #expect(try await !queue.write { try RecipientIndex.rebuildNextRankingBatch(limit: 2, $0) })
            }
            let pass = try await store.reader.read {
                try Int64.fetchOne($0, sql: "SELECT sendsAfterRowID FROM recipientRankingFill")
            }
            // One batch in, the sends are still being worked out; twelve in, the people are being ranked.
            #expect((pass != nil) == (batchesBefore == 1))

            try store.eraseAll()
            #expect(try !Self.rankingBatchIsOwed(store))
            try Self.expectRankingMatchesRows(store)
            #expect(try await store.reader.read {
                try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM recipientPerson")
            } == 0)
            try await store.fillRecipientIndex()
            #expect(try await Self.addresses(store, "m").isEmpty)
            try store.apply(SyncBatch(messages: [Self.sent("s9", minutes: 9, to: [Self.mara])]))
            #expect(try await Self.addresses(store, "m") == ["mara@example.com"])
            try Self.expectRankingMatchesRows(store)
        }
    }

    /// A sign-out while the fill after launch is rebuilding the ranking waits for one batch, not the whole
    /// rebuild, and either way leaves the store and the ranking empty with nothing owed.
    @Test func aSignOutBesideTheFillLeavesTheStoreEmpty() async throws {
        let folder = try Self.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        try await atStorePriority {
            let (store, queue) = try Self.fileStore(Self.rebuildMail, in: folder)
            try Self.oweRebuild(queue)
            try queue.close()
            async let fill: Void = store.fillRecipientIndex()
            try store.eraseAll()
            try await fill
            #expect(try !Self.rankingBatchIsOwed(store))
            #expect(try store.recipientFillIsOwed() == false)
            try Self.expectRankingMatchesRows(store)
            #expect(try await Self.addresses(store, "m").isEmpty)
        }
    }

    /// A store whose rebuild was owed before the rebuild ran in batches starts it from the first row and the
    /// first address after the migration that records its progress.
    @Test func aRebuildOwedBeforeTheBatchesStartsFromTheBeginning() throws {
        let queue = try DatabaseQueue()
        let migrations = Schema.migrator.migrations
        let index = try #require(migrations.firstIndex(of: Schema.recipientRankingBatches))
        try Schema.migrator.migrate(queue, upTo: migrations[index - 1])
        try queue.write { db in try db.execute(sql: "INSERT INTO recipientRankingFill (id) VALUES (1)") }
        try Schema.migrator.migrate(queue)
        let owed = try #require(try queue.read { db in
            try Row.fetchOne(db, sql: "SELECT id, sendsAfterRowID, afterAddress FROM recipientRankingFill")
        })
        #expect(owed["id"] as Int64 == 1)
        #expect(owed["sendsAfterRowID"] as Int64? == 0)
        #expect(owed["afterAddress"] as String == "")
        // With no row in the index, the rebuild works through both passes and clears it.
        while try !queue.write({ try RecipientIndex.rebuildNextRankingBatch(limit: 10, $0) }) {}
        #expect(try queue.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM recipientRankingFill") } == 0)
    }
}
