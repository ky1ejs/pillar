import GRDB

/// The store's migrations. Add a new migration for every schema change; never edit one that has shipped.
enum Schema {
    /// Names of the tables, used by the records and the raw SQL in this module.
    enum Table {
        static let thread = "thread"
        static let message = "message"
        static let messageLabel = "messageLabel"
        static let messagePart = "messagePart"
        static let label = "label"
        static let syncState = "syncState"
        static let fullSyncProgress = "fullSyncProgress"
        static let fullSyncListedThread = "fullSyncListedThread"
        static let sendAs = "sendAs"
        static let finishedSync = "finishedSync"
        static let searchIndexFill = "searchIndexFill"
        static let textRedecode = "textRedecode"
        static let outbox = "outbox"
        static let outgoingSend = "outgoingSend"
        static let snooze = "snooze"
        static let openedDomain = "openedDomain"
        static let iconHost = "iconHost"
        static let companyLogo = "companyLogo"
        static let inboxLookup = "inboxLookup"
        static let homePage = "homePage"
    }

    /// The name of the first migration, for tests that build a database as it was before later ones.
    static let v1 = "v1: threads, messages, labels, sync state"
    static let v2 = "v2: full sync progress"
    static let v3 = "v3: message part content id, disposition and inline bytes"
    /// The name of the fourth migration, which adds the send-as table.
    static let v4 = "v4: send-as addresses"

    static let v5 = "v5: a finished sync survives migration v3"
    static let v6 = "v6: full-text search index"
    static let v7 = "v7: search index filled after launch"
    static let v8 = "v8: mail decoded before the charset fixes is fetched again"

    static let v9 = "v9: durable archive outbox"
    static let v10 = "v10: durable outgoing mail"
    static let v11 = "v11: refuse outgoing mail"
    static let v12 = "v12: settle outgoing mail"
    static let v14 = "v14: trash and label outbox"
    static let archiveRetry = "v13: archive replay recovery"
    static let recipientIndex = "recipient index: every address in stored mail"
    static let senderDomains = "sender domains: each message's DMARC verdict and the domains opened"
    static let recipientRanking = "recipient ranking: one row per address, with its sends"
    static let domainIcons = "domain icons: what each opened domain answered"
    static let iconHosts = "domain icons: what each host answered, for the domains below it"
    static let companyLogos = "company logos: whether each main domain has published one"
    static let recipientNameTableDropped = "recipient index: drop the name table the lookup no longer reads"
    static let recipientRankingBatches = "recipient ranking: rebuilt in batches"
    static let inboxLookups = "company pictures: the lookups of each main domain made for mail in the inbox"
    static let logoRecordsMissing = "company logos: on how many days each main domain had no record"
    static let homePages = "company pictures: what each main domain's home page gave"
    static let lookupsAgain = "company pictures: a main domain without one is looked up again"
    static let logosReadAgain = "company pictures: the logos an earlier reader refused are asked for again"
    static let largerIcons = "company pictures: an icon that a home page named is looked for at a larger size, once"
    static let logosReadOnceMore = "company pictures: the logos refused for gradients, strokes or gzip are asked for again"

    /// Brings `writer` up to date. A store that has not yet run v3 is migrated to v2 first, so that, if it holds a
    /// history id (a finished sync), `finishedSync` records that before v3 drops the id. The record and the
    /// migrations v3 and later are separate transactions, so a stop between them leaves the record and v3 still to run.
    static func migrate(_ writer: any DatabaseWriter) throws {
        let migrator = Self.migrator
        let applied = try writer.read { try migrator.appliedIdentifiers($0) }
        if !applied.contains(v3) {
            try migrator.migrate(writer, upTo: v2)
            try writer.write { db in
                let hadSynced = try String.fetchOne(
                    db, sql: "SELECT historyId FROM \(Table.syncState) WHERE id = 1") != nil
                if hadSynced { try recordFinishedSync(db) }
            }
        }
        try migrator.migrate(writer)
    }

    private static func recordFinishedSync(_ db: Database) throws {
        try createFinishedSync(db)
        try db.execute(sql: "INSERT OR IGNORE INTO \(Table.finishedSync) (id) VALUES (1)")
    }

    private static func createFinishedSync(_ db: Database) throws {
        try db.create(table: Table.finishedSync, options: .ifNotExists) { t in
            t.primaryKey("id", .integer).check { $0 == 1 }
        }
    }

    static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()

        migrator.registerMigration(v1) { db in
            // One row per Gmail thread. The columns after id summarise the thread's messages; the store
            // recomputes them in the transaction that changes the messages (ThreadSummary), so the inbox list
            // is a read of this table alone.
            try db.create(table: Table.thread) { t in
                t.primaryKey("id", .text).check { length($0) > 0 }
                t.column("subject", .text).notNull().defaults(to: "")
                t.column("snippet", .text).notNull().defaults(to: "")
                // Sender display names in order, joined by ThreadSummary.separator.
                t.column("senderNames", .text).notNull().defaults(to: "")
                // Milliseconds since 1970, like Gmail's internalDate.
                t.column("lastMessageDate", .integer).notNull().defaults(to: 0)
                t.column("messageCount", .integer).notNull().defaults(to: 0)
                t.column("isUnread", .boolean).notNull().defaults(to: false)
                t.column("isInInbox", .boolean).notNull().defaults(to: false)
            }
            // Serves the inbox query (InboxThread.inboxSQL) with no sort, including its id tie-break.
            try db.create(index: "thread_on_isInInbox_lastMessageDate_id", on: Table.thread,
                          columns: ["isInInbox", "lastMessageDate", "id"])

            try db.create(table: Table.message) { t in
                t.primaryKey("id", .text).check { length($0) > 0 }
                t.column("threadId", .text).notNull().indexed()
                    .references(Table.thread, onDelete: .cascade)
                t.column("internalDate", .integer).notNull()
                t.column("snippet", .text).notNull()
                t.column("subject", .text).notNull()
                t.column("fromName", .text).notNull()
                t.column("fromAddress", .text).notNull()
                // JSON arrays of {name, address}.
                t.column("toAddresses", .jsonText).notNull()
                t.column("ccAddresses", .jsonText).notNull()
                t.column("replyToAddresses", .jsonText).notNull()
                t.column("rfc822MessageId", .text)
                t.column("inReplyTo", .text)
                t.column("referencesHeader", .text)
            }

            // A message's label ids. No foreign key to label: Gmail's system labels can arrive on messages
            // before the label list is synced.
            try db.create(table: Table.messageLabel) { t in
                t.column("messageId", .text).notNull().references(Table.message, onDelete: .cascade)
                t.column("labelId", .text).notNull()
                t.primaryKey(["messageId", "labelId"])
            }
            try db.create(index: "messageLabel_on_labelId", on: Table.messageLabel, columns: ["labelId"])

            // Body parts, stored once the body is fetched.
            try db.create(table: Table.messagePart) { t in
                t.column("messageId", .text).notNull().references(Table.message, onDelete: .cascade)
                t.column("partId", .text).notNull()
                t.column("position", .integer).notNull()
                t.column("mimeType", .text).notNull()
                t.column("filename", .text)
                t.column("text", .text)
                t.column("attachmentId", .text)
                t.column("size", .integer).notNull()
                t.primaryKey(["messageId", "partId"])
            }

            try db.create(table: Table.label) { t in
                t.primaryKey("id", .text).check { length($0) > 0 }
                t.column("name", .text).notNull()
                t.column("kind", .text).notNull().check { [Label.Kind.system.rawValue, Label.Kind.user.rawValue].contains($0) }
            }

            // A single row (id 1) holding the Gmail history id that the next incremental sync starts from.
            try db.create(table: Table.syncState) { t in
                t.primaryKey("id", .integer).check { $0 == 1 }
                t.column("historyId", .text).notNull().check { length($0) > 0 }
            }
        }

        migrator.registerMigration(v2) { db in
            // A single row (id 1) while a full sync is unfinished: the history id it took before listing, and the
            // `threads.list` page token to list next. A null token means the listing is done and the history
            // replay is still owed. No row means no full sync is under way.
            try db.create(table: Table.fullSyncProgress) { t in
                t.primaryKey("id", .integer).check { $0 == 1 }
                t.column("startHistoryId", .text).notNull().check { length($0) > 0 }
                t.column("pageToken", .text).check { $0 == nil || length($0) > 0 }
            }
            // The ids of the threads the unfinished full sync has listed, on every page it has committed. Keyed by
            // thread id, so the end-of-listing reconcile looks each stored inbox thread up by key.
            try db.create(table: Table.fullSyncListedThread, options: .withoutRowID) { t in
                t.primaryKey("threadId", .text).check { length($0) > 0 }
            }
        }

        migrator.registerMigration(v3) { db in
            // What inline images and attachments need from a part (FR-24, FR-27): its Content-ID without the angle
            // brackets, which an HTML part's `cid:` links name; whether its Content-Disposition is `inline`; and the
            // bytes of a part Gmail sent inside the message (`body.data`, with no attachment id), which can't be
            // fetched by an attachment id later. Text body parts keep only their decoded text.
            try db.alter(table: Table.messagePart) { t in
                t.add(column: "contentId", .text)
                t.add(column: "isInline", .boolean).notNull().defaults(to: false)
                t.add(column: "inlineData", .blob)
            }
            // Parts stored before this migration lack those. Dropping the history id, and any unfinished full sync,
            // makes the next sync a full one from the start, which stores every inbox thread whole again, its parts
            // decoded afresh. The mail stays on screen meanwhile; nothing else is deleted.
            try db.execute(sql: "DELETE FROM \(Table.syncState)")
            try db.execute(sql: "DELETE FROM \(Table.fullSyncProgress)")
            try db.execute(sql: "DELETE FROM \(Table.fullSyncListedThread)")
        }

        migrator.registerMigration(v4) { db in
            // The account's send-as addresses as `settings.sendAs.list` last returned them, one row each, in
            // Gmail's order. Every entry is kept, verified or not; `MailStore.sendableAddresses()` filters.
            try db.create(table: Table.sendAs) { t in
                t.primaryKey("address", .text).check { length($0) > 0 }
                t.column("displayName", .text).notNull().defaults(to: "")
                t.column("isPrimary", .boolean).notNull().defaults(to: false)
                t.column("isDefault", .boolean).notNull().defaults(to: false)
                // Gmail's `verificationStatus`, such as `accepted` or `pending`; null when it names none, as for the
                // primary address.
                t.column("verificationStatus", .text)
                t.column("position", .integer).notNull()
            }
        }

        migrator.registerMigration(v5) { db in
            // One row when a sync had finished before v3 dropped the history id (see `migrate`), so a synced, empty
            // inbox still reads as synced until the full sync v3 owes has run. Stores that never ran v3 with a
            // history id get the table empty.
            try createFinishedSync(db)
        }

        migrator.registerMigration(v6) { db in
            // The full-text index over stored mail (FR-28 to FR-30, `SearchIndex`), filled here for the mail stored
            // before it. From here `MailStore.apply` keeps it in step, in the transaction that changes the messages.
            try SearchIndex.createTable(db)
            try SearchIndex.indexAll(db)
        }

        migrator.registerMigration(v7) { db in
            // One row (id 1) while the search index owes rows for mail stored before it. v6 no longer fills the
            // index (`SearchIndex.indexAll` says why); `MailStore.fillSearchIndex` does, after launch, and deletes
            // the row when every message has one. A store that ran v6 when it still filled the index gets the row too
            // if it holds mail, and the fill's one pass finds nothing to do. Nothing here reads a message's parts.
            // v6's own comment, "filled here for the mail stored before it", is out of date: v6 fills nothing now
            // (decision 0059).
            try db.create(table: Table.searchIndexFill) { t in
                t.primaryKey("id", .integer).check { $0 == 1 }
            }
            try db.execute(sql: """
                INSERT INTO \(Table.searchIndexFill) (id) SELECT 1 WHERE EXISTS (SELECT 1 FROM \(Table.message))
                """)
        }

        migrator.registerMigration(v8) { db in
            // Text parts keep only their decoded text, so mail stored before the charset fixes (decision 0060) can't
            // be decoded again from the store. Dropping the history id, and any unfinished full sync, makes the
            // next sync a full one, which stores every inbox thread whole again with its text decoded afresh, as
            // v3 did for the part fields (decision 0064). The mail stays on screen meanwhile and nothing is
            // deleted, so the attachment cache is untouched. A finished sync is recorded first (decision 0055), so
            // an empty synced inbox doesn't read as a first sync; a store with no history id never finished one.
            try createFinishedSync(db)
            try db.execute(sql: """
                INSERT OR IGNORE INTO \(Table.finishedSync) (id)
                SELECT 1 WHERE EXISTS (SELECT 1 FROM \(Table.syncState))
                """)
            try db.execute(sql: "DELETE FROM \(Table.syncState)")
            try db.execute(sql: "DELETE FROM \(Table.fullSyncProgress)")
            try db.execute(sql: "DELETE FROM \(Table.fullSyncListedThread)")
            // The full sync fetches only the threads Gmail lists in the inbox again, so every message holding a
            // decoded text part is listed here as owing a new decoding. Storing a message's parts afresh, by any
            // sync, takes it off the list (`replaceBodyParts`), and a deleted message goes with it. Once the full
            // sync is done, `SyncEngine.redecodeStoredText` fetches whatever is left, whatever its labels.
            try db.create(table: Table.textRedecode, options: .withoutRowID) { t in
                t.primaryKey("messageId", .text).references(Table.message, onDelete: .cascade)
            }
            try db.execute(sql: """
                INSERT INTO \(Table.textRedecode) (messageId)
                SELECT DISTINCT messageId FROM \(Table.messagePart) WHERE text IS NOT NULL
                """)
        }

        migrator.registerMigration(v9) { db in
            try db.create(table: Table.outbox) { t in
                // SQLite allocates the sequence in the writer transaction, even if calls share a timestamp.
                t.autoIncrementedPrimaryKey("sequence")
                t.column("id", .text).notNull().unique()
                t.column("accountId", .text).notNull().check { length($0) > 0 }
                t.column("kind", .text).notNull()
                // Keep the targets even if sync deletes the cached thread or its messages before replay.
                t.column("threadId", .text).notNull()
                t.column("messageIds", .jsonText).notNull()
            }
            try db.create(index: "outbox_on_accountId_kind_sequence", on: Table.outbox,
                          columns: ["accountId", "kind", "sequence"])
        }

        migrator.registerMigration(v10) { db in
            try db.create(table: Table.outgoingSend) { t in
                t.autoIncrementedPrimaryKey("sequence")
                t.column("draftId", .text).notNull().unique()
                t.column("messageId", .text).notNull().unique()
                // Gmail thread IDs are independent of the cached conversation's lifetime.
                t.column("threadId", .text)
                t.column("mime", .blob).notNull()
            }
        }

        migrator.registerMigration(v11) { db in
            try db.alter(table: Table.outgoingSend) { t in
                t.add(column: "refused", .boolean).notNull().defaults(to: false)
            }
        }

        migrator.registerMigration(v12) { db in
            try db.execute(sql: "ALTER TABLE \(Table.outgoingSend) RENAME COLUMN refused TO outcome")
            try db.execute(sql: "UPDATE \(Table.outgoingSend) SET mime = X'' WHERE outcome = 1")
        }

        migrator.registerMigration(v14) { db in
            try db.alter(table: Table.outbox) { t in
                t.add(column: "triageLabel", .text).notNull().defaults(to: Label.inboxID)
                t.add(column: "triageAdd", .boolean).notNull().defaults(to: false)
                t.add(column: "triageStarted", .boolean).notNull().defaults(to: false)
            }
            // Pending archives written by older builds may already have made a Gmail request.
            try db.execute(sql: "UPDATE \(Table.outbox) SET triageStarted = 1")
            try db.create(index: "outbox_on_threadId_sequence", on: Table.outbox, columns: ["threadId", "sequence"])
        }

        migrator.registerMigration("v14-trash-snapshot: newest visible message at queue time") { db in
            try db.alter(table: Table.outbox) { t in
                t.add(column: "trashSnapshotDate", .integer)
            }
        }

        migrator.registerMigration(archiveRetry) { db in
            try db.alter(table: Table.outbox) { t in
                t.add(column: "archiveAttempts", .integer).notNull().defaults(to: 0)
                t.add(column: "archiveRetryAt", .double)
                t.add(column: "archiveParked", .boolean).notNull().defaults(to: false)
            }
        }

        migrator.registerMigration("v17: queued send address") { db in
            try db.alter(table: Table.outgoingSend) { t in
                t.add(column: "fromAddress", .text)
            }
            // Older builds could mark an ambiguous attempt refused after a search miss.
            try db.execute(sql: "UPDATE \(Table.outgoingSend) SET outcome = 0 WHERE outcome = 1")
        }

        migrator.registerMigration("v18: outgoing send retry") { db in
            try db.alter(table: Table.outgoingSend) { t in
                t.add(column: "queueRevision", .integer).notNull().defaults(to: 0)
                t.add(column: "rateLimitCount", .integer).notNull().defaults(to: 0)
                t.add(column: "retryAt", .double)
            }
        }

        migrator.registerMigration("v20: group receipts from one bulk action") { db in
            try db.alter(table: Table.outbox) { t in
                t.add(column: "bulkActionID", .text)
            }
        }

        migrator.registerMigration("v21: durable snooze and service delivery") { db in
            try db.alter(table: Table.outbox) { t in
                t.add(column: "snoozeEdit", .boolean).notNull().defaults(to: false)
            }
            try db.create(table: Table.snooze) { t in
                t.column("threadId", .text).notNull()
                t.column("accountId", .text).notNull()
                t.column("editId", .text).notNull().unique()
                t.column("returnAt", .double)
                t.column("gmailDelivered", .boolean).notNull().defaults(to: false)
                t.column("serviceDelivered", .boolean).notNull().defaults(to: false)
                t.column("attempts", .integer).notNull().defaults(to: 0)
                t.column("retryAt", .double)
                t.column("refreshOwed", .boolean).notNull().defaults(to: false)
                t.primaryKey(["accountId", "threadId"])
            }
        }

        migrator.registerMigration(recipientIndex) { db in
            // Every address in stored mail, for compose's recipient suggestions (`RecipientIndex`, decision 0093).
            // Nothing here reads a message: mail already stored is indexed after launch, in batches, by
            // `MailStore.fillRecipientIndex` (`RecipientIndexFillTests`), which this records as owed. From here
            // `MailStore.apply` keeps the index in step.
            try RecipientIndex.createTables(db)
            try RecipientIndex.recordFillOwed(db)
        }

        migrator.registerMigration("v23: refresh superseded snooze overlays") { db in
            try db.alter(table: Table.snooze) { t in
                t.add(column: "keepAfterRefresh", .boolean).notNull().defaults(to: false)
            }
        }

        migrator.registerMigration(senderDomains) { db in
            // Whether Gmail found a DMARC pass for the message's From domain (`DMARCVerdict`, decision 0099). Null for
            // mail stored before this, whose header is asked for after a sync if it is in the inbox
            // (`SyncEngine.startVerdictBackfill`, decision 0132), or as its thread opens
            // (`ThreadFetcher.fetchMissingVerdicts`).
            try db.alter(table: Table.message) { t in
                t.add(column: "dmarcVerdict", .text)
            }
            // The verified company domains whose mail was opened, each with when it first was, in milliseconds since
            // 1970. Written only by `MailStore.recordOpenedDomains`.
            try db.create(table: Table.openedDomain, options: .withoutRowID) { t in
                t.primaryKey("domain", .text).check { length($0) > 0 }
                t.column("openedAt", .integer).notNull()
            }
        }

        migrator.registerMigration(recipientRanking) { db in
            // One row per address in the recipient index, with what compose's ranking reads, kept by triggers
            // (`RecipientIndex.createRanking`, decision 0103). Nothing here reads the index's rows: the rows stored
            // already are ranked after launch by `MailStore.fillRecipientIndex`, which this records as owed.
            try RecipientIndex.createRanking(db)
        }

        migrator.registerMigration(domainIcons) { db in
            // When the domain was last asked for its icon, in milliseconds since 1970, and what came of it, a
            // `DomainIconResult` (decision 0106). Both null for a domain never asked, as those recorded before this
            // are: the next open of their mail asks.
            try db.alter(table: Table.openedDomain) { t in
                t.add(column: "iconAskedAt", .integer)
                t.add(column: "iconResult", .text)
            }
        }

        migrator.registerMigration(iconHosts) { db in
            // Each host asked for an icon, for every domain at or below it (decision 0109): when it was last asked, in
            // milliseconds since 1970, and what came of it, a `DomainIconResult`. Until the host answers, that is
            // `notFound` if DNS didn't find it (decision 0131), and otherwise null.
            try db.create(table: Table.iconHost, options: .withoutRowID) { t in
                t.primaryKey("host", .text).check { length($0) > 0 }
                t.column("askedAt", .integer).notNull()
                t.column("result", .text)
            }
            // `iconAskedAt` and `iconResult` are now about the walk up from the domain, and `iconHost` is the host whose
            // icon it ended at. Before this, a domain's own host was the only one asked. An icon it gave stays. A
            // domain without one walks at its next open, and its own host's answer spares that a request.
            try db.alter(table: Table.openedDomain) { t in
                t.add(column: "iconHost", .text)
            }
            try db.execute(sql: """
                INSERT INTO iconHost (host, askedAt, result)
                  SELECT domain, iconAskedAt, iconResult FROM openedDomain WHERE iconAskedAt IS NOT NULL;
                UPDATE openedDomain SET iconHost = domain WHERE iconResult = 'icon';
                UPDATE openedDomain SET iconAskedAt = NULL, iconResult = NULL WHERE iconResult = 'noIcon';
                """)
        }

        migrator.registerMigration(companyLogos) { db in
            // Each main domain asked for the logo it publishes (decision 0135): when it was last asked, in milliseconds
            // since 1970, and whether it has one the app can show. Null until that is known.
            try db.create(table: Table.companyLogo, options: .withoutRowID) { t in
                t.primaryKey("domain", .text).check { length($0) > 0 }
                t.column("askedAt", .integer).notNull()
                t.column("hasLogo", .boolean)
            }
        }

        migrator.registerMigration(recipientNameTableDropped) { db in
            // 0093's FTS5 index of every recipient index row's name, which nothing reads since the lookup matches
            // names through the ranking's `recipientPersonNameIndex` (decision 0148).
            try RecipientIndex.dropNameTable(db)
        }

        migrator.registerMigration(recipientRankingBatches) { db in
            // How far the ranking's rebuild after launch got, so it runs in batches (decision 0148).
            try RecipientIndex.recordRankingProgress(db)
        }

        migrator.registerMigration(inboxLookups) { db in
            // Each main domain looked up with none of its mail opened (decision 0157): when it last was, in milliseconds
            // since 1970, and how many times, which is limited.
            try db.create(table: Table.inboxLookup, options: .withoutRowID) { t in
                t.primaryKey("domain", .text).check { length($0) > 0 }
                t.column("askedAt", .integer).notNull()
                t.column("tries", .integer).notNull()
            }
        }

        migrator.registerMigration(logoRecordsMissing) { db in
            // On how many days DNS said that the main domain has no logo record (decision 0155). `inboxLookup.tries` can't
            // tell: it counts lookups of any outcome, and none that an open made.
            try db.alter(table: Table.companyLogo) { t in
                t.add(column: "daysWithoutRecord", .integer).notNull().defaults(to: 0)
            }
        }

        migrator.registerMigration(homePages) { db in
            // Each main domain whose home page was asked for the icon it names (decision 0161): when it last was, in
            // milliseconds since 1970, and what came of it, a `DomainIconResult`, as in `iconHost`. `daysWithoutIcon` has on how
            // many days the page came but the icon it names failed.
            try db.create(table: Table.homePage, options: .withoutRowID) { t in
                t.primaryKey("domain", .text).check { length($0) > 0 }
                t.column("askedAt", .integer).notNull()
                t.column("result", .text)
                t.column("daysWithoutIcon", .integer).notNull().defaults(to: 0)
            }
            // On how many days a request for the logo got no answer, which holds the page back only so long.
            try db.alter(table: Table.companyLogo) { t in
                t.add(column: "daysWithoutAnswer", .integer).notNull().defaults(to: 0)
            }
            // A company kept as having no icon is asked once more. One that has had all three of its lookups for the inbox
            // gets one back for that.
            try db.execute(sql: """
                UPDATE inboxLookup SET tries = 2
                WHERE tries > 2 AND domain IN (SELECT host FROM iconHost WHERE result = 'noIcon')
                """)
        }

        migrator.registerMigration(lookupsAgain) { db in
            // A main domain that gave no picture is looked up again after 30 days (decision 0174). Each one without a picture
            // starts afresh now, whatever was asked of it and when: no lookup is noted, and what it answered is old. Only main
            // domains are in `inboxLookup` and `companyLogo`. `iconHost` and `homePage` also hold hosts below one, whose rows
            // stay as they are.
            // `askedAgainAt` has when the logo of one kept as having none was last asked for, while that has no answer.
            try db.alter(table: Table.companyLogo) { $0.add(column: "askedAgainAt", .integer) }
            try db.execute(sql: """
                CREATE TEMP TABLE withoutPicture AS
                  SELECT domain FROM (SELECT domain FROM inboxLookup UNION SELECT domain FROM companyLogo)
                  WHERE domain NOT IN (SELECT domain FROM companyLogo WHERE hasLogo)
                    AND domain NOT IN (SELECT host FROM iconHost WHERE result = 'icon');
                UPDATE companyLogo SET askedAt = 0 WHERE domain IN (SELECT domain FROM withoutPicture);
                UPDATE iconHost SET askedAt = 0 WHERE host IN (SELECT domain FROM withoutPicture);
                UPDATE homePage SET askedAt = 0 WHERE domain IN (SELECT domain FROM withoutPicture);
                DELETE FROM inboxLookup WHERE domain IN (SELECT domain FROM withoutPicture);
                DROP TABLE withoutPicture;
                """)
        }

        migrator.registerMigration(logosReadAgain, migrate: askAgainForLogos)

        migrator.registerMigration(largerIcons) { db in
            // How many lookups may still look for a larger icon than the one kept (decision 0179), and when the last one was, in
            // milliseconds since 1970. The icons that home pages gave before this get three: their addresses could set a size
            // too small for the avatar. So does a small one that comes later, that lookup included, if the larger size got no
            // answer. The first lookup that gets one sets this to 0. Whether an icon is small is in its file, which this can't
            // read.
            try db.alter(table: Table.homePage) { t in
                t.add(column: "largerIconTries", .integer).notNull().defaults(to: 0)
                // How many of the tries come 30 days after the one before, each a round of its own, and not a day.
                t.add(column: "largerIconTriesLater", .integer).notNull().defaults(to: 0)
                t.add(column: "largerIconAskedAt", .integer)
            }
            try db.execute(sql: """
                UPDATE homePage SET largerIconTries = 3
                WHERE result = 'icon' AND domain IN (SELECT host FROM iconHost WHERE result = 'icon')
                """)
        }

        // For gradients, strokes and gzip (decision 0183).
        migrator.registerMigration(logosReadOnceMore, migrate: askAgainForLogos)

        return migrator
    }

    /// The logo reader takes files it refused before (decisions 0180 and 0183), and a refused logo is kept as none is.
    private static func askAgainForLogos(_ db: Database) throws {
        // Each main domain without a picture starts a round, as in `lookupsAgain`, with nothing noted of a logo asked for
        // again since.
        try db.execute(sql: """
            CREATE TEMP TABLE withoutPicture AS
              SELECT domain FROM (SELECT domain FROM inboxLookup UNION SELECT domain FROM companyLogo)
              WHERE domain NOT IN (SELECT domain FROM companyLogo WHERE hasLogo)
                AND domain NOT IN (SELECT host FROM iconHost WHERE result = 'icon');
            UPDATE companyLogo SET askedAt = 0, askedAgainAt = NULL WHERE domain IN (SELECT domain FROM withoutPicture);
            UPDATE iconHost SET askedAt = 0 WHERE host IN (SELECT domain FROM withoutPicture);
            UPDATE homePage SET askedAt = 0 WHERE domain IN (SELECT domain FROM withoutPicture);
            DELETE FROM inboxLookup WHERE domain IN (SELECT domain FROM withoutPicture);
            DROP TABLE withoutPicture;
            """)
        // One with an icon and no logo has its logo asked for once, as one whose logo never was. Not where DNS has said that
        // there is no record: a refused file had one.
        try db.execute(sql: """
            CREATE TEMP TABLE maybeRefused AS
              SELECT domain FROM companyLogo WHERE NOT hasLogo AND daysWithoutRecord = 0
                AND domain IN (SELECT host FROM iconHost WHERE result = 'icon');
            DELETE FROM companyLogo WHERE domain IN (SELECT domain FROM maybeRefused);
            DELETE FROM inboxLookup WHERE domain IN (SELECT domain FROM maybeRefused);
            DROP TABLE maybeRefused;
            """)
    }
}
