import GRDB

/// The index of every address in stored mail (migration `Schema.recipientIndex`, decision 0093), which compose's
/// recipient suggestions read (PILLAR-206).
///
/// `recipientAddress` holds one row for each place a stored message names an address: its sender (`from`), and every
/// entry of its To (`to`), Cc (`cc`) and Reply-To (`replyTo`). Each row has the address folded to lower case, which
/// makes an address one entry whatever its case; the domain after its last `@`; the name the message gave it,
/// trimmed and possibly empty; and the message's date. A message names an address in one role once.
///
/// A prefix match on the address or the domain is a range over the `(address, internalDate)` or `(domain)` index; a
/// prefix match on a word of a name is an FTS5 prefix query on the ranking's `recipientPersonNameIndex`. 0093's own
/// FTS5 index of every row's name, `recipientName`, is dropped by migration `Schema.recipientNameTableDropped`, since
/// nothing read it once the lookup matched names through the ranking (decision 0140).
///
/// What a suggestion's ranking reads is not worked out from these rows when the lookup runs, as decision 0093 first
/// planned: each row's `isSend` and the per-address `recipientPerson` and `recipientPersonName` tables hold it, kept
/// by triggers, so a relabel of `SENT` or `DRAFT`, or a change of the sendable addresses, writes the rows whose
/// answer changes (the "Ranking" extension below, decision 0103).
///
/// `MailStore.apply` rewrites a message's rows in the transaction that writes the message; a message's rows go with
/// it by the foreign key's cascade. Mail stored before the
/// migration is indexed after launch by `MailStore.fillRecipientIndex`, in batches that each keep what they wrote
/// (`fillNextBatch`), as the search index is (decision 0059); until it finishes, the index answers from what is
/// filled so far.
///
/// Case is folded by SQLite's `lower`, which folds ASCII letters only: an address that differs in the case of a
/// letter outside ASCII is two entries. Every path folds the same way, since every row is written through `insertSQL`.
enum RecipientIndex {
    static let table = "recipientAddress"
    /// 0093's FTS5 index of every row's name, which `createTables` makes and `dropNameTable` drops.
    static let nameTable = "recipientName"
    /// One row (id 1) while the fill of mail stored before the index owes rows (`recordFillOwed`).
    static let fillTable = "recipientIndexFill"

    static func createTables(_ db: Database) throws {
        try db.create(table: table) { t in
            t.column("messageId", .text).notNull().references(Schema.Table.message, onDelete: .cascade)
            t.column("role", .text).notNull().check { ["from", "to", "cc", "replyTo"].contains($0) }
            t.column("address", .text).notNull().check { length($0) > 0 }
            t.column("domain", .text).notNull()
            t.column("name", .text).notNull()
            // Milliseconds since 1970, the message's `internalDate`.
            t.column("internalDate", .integer).notNull()
            t.uniqueKey(["messageId", "role", "address"])
        }
        // An address's rows, newest last: what the ranking reads for each address, and the address prefix match.
        try db.create(index: "\(table)_on_address_internalDate", on: table, columns: ["address", "internalDate"])
        try db.create(index: "\(table)_on_domain", on: table, columns: ["domain"])
        try db.execute(sql: """
            CREATE VIRTUAL TABLE \(nameTable) USING fts5(name, tokenize = 'unicode61 remove_diacritics 2')
            """)
        try db.execute(sql: """
            CREATE TRIGGER \(table)_name_insert AFTER INSERT ON \(table) WHEN new.name <> ''
            BEGIN
              INSERT INTO \(nameTable) (rowid, name) VALUES (new.rowid, new.name);
            END
            """)
        try db.execute(sql: """
            CREATE TRIGGER \(table)_name_delete AFTER DELETE ON \(table) WHEN old.name <> ''
            BEGIN
              DELETE FROM \(nameTable) WHERE rowid = old.rowid;
            END
            """)
    }

    /// Drops `createTables`'s name index and the two triggers that keep it, which nothing reads since the lookup
    /// matches names through `recipientPersonNameIndex` (decision 0140). Run once, by migration
    /// `Schema.recipientNameTableDropped`.
    static func dropNameTable(_ db: Database) throws {
        try db.execute(sql: """
            DROP TRIGGER \(table)_name_insert;
            DROP TRIGGER \(table)_name_delete;
            DROP TABLE \(nameTable);
            """)
    }

    /// Records the fill of mail already stored as owed, when there is any: the rowids of the messages stored now,
    /// which `fillNextBatch` works through after launch. Run once, by the migration, which writes no row itself.
    static func recordFillOwed(_ db: Database) throws {
        try db.create(table: fillTable) { t in
            t.primaryKey("id", .integer).check { $0 == 1 }
            // The fill has indexed every stored message up to this rowid, and owes those after it up to `untilRowID`.
            t.column("afterRowID", .integer).notNull()
            t.column("untilRowID", .integer).notNull()
        }
        try db.execute(sql: """
            INSERT INTO \(fillTable) (id, afterRowID, untilRowID)
            SELECT 1, low - 1, high FROM (SELECT min(rowid) AS low, max(rowid) AS high FROM \(Schema.Table.message))
            WHERE high IS NOT NULL
            """)
    }

    /// Indexes the next `limit` messages the fill owes, lowest rowid first, from their stored headers, and records
    /// how far it got, all in the caller's write transaction. Returns true when the fill owes nothing more, having
    /// cleared its record. A message `apply` wrote meanwhile already has its rows, from the same headers, and the
    /// insert skips each row it already has; a deleted one is no longer there to index.
    static func fillNextBatch(limit: Int, _ db: Database) throws -> Bool {
        guard let fill = try Row.fetchOne(db, sql: "SELECT afterRowID, untilRowID FROM \(fillTable)") else {
            return true
        }
        let after: Int64 = fill["afterRowID"]
        guard let end = try Int64.fetchOne(db, sql: """
            SELECT max(rowid) FROM (
              SELECT rowid FROM \(Schema.Table.message) WHERE rowid > ? AND rowid <= ? ORDER BY rowid LIMIT ?
            )
            """, arguments: [after, fill["untilRowID"] as Int64, limit]) else {
            try db.execute(sql: "DELETE FROM \(fillTable)")
            return true
        }
        try index(rowIDsAfter: after, through: end, db)
        try db.execute(sql: "UPDATE \(fillTable) SET afterRowID = ?", arguments: [end])
        return false
    }

    /// Writes the rows of the stored messages with a rowid above `after` and up to `end`, from their stored headers,
    /// with one statement: it reads no body part and makes no Swift call per message.
    static func index(rowIDsAfter after: Int64, through end: Int64, _ db: Database) throws {
        func list(_ role: String, _ column: String) -> String {
            """
            SELECT m.id AS messageId, '\(role)' AS role, json_extract(j.value, '$.name') AS name,
                   json_extract(j.value, '$.address') AS address, m.internalDate AS internalDate
            FROM \(Schema.Table.message) m, json_each(m.\(column)) j WHERE m.rowid > :after AND m.rowid <= :end
            """
        }
        try db.execute(sql: insertSQL(source: """
            SELECT m.id AS messageId, 'from' AS role, m.fromName AS name, m.fromAddress AS address,
                   m.internalDate AS internalDate
            FROM \(Schema.Table.message) m WHERE m.rowid > :after AND m.rowid <= :end
            UNION ALL \(list("to", "toAddresses"))
            UNION ALL \(list("cc", "ccAddresses"))
            UNION ALL \(list("replyTo", "replyToAddresses"))
            """), arguments: ["after": after, "end": end])
    }

    /// Replaces the rows of `message`, which the caller has just written to the store, with ones made from its
    /// headers, one insert per address. Both statements are cached on the connection, since `apply` runs them for
    /// every message it writes: one statement reading the message's JSON back, as the fill does, cost
    /// `apply` about 80 µs a message more, most of it in setting up the statement's four selects.
    static func reindex(_ message: Message, _ db: Database) throws {
        try db.cachedStatement(sql: "DELETE FROM \(table) WHERE messageId = ?").execute(arguments: [message.id])
        let insert = try db.cachedStatement(sql: rowInsertSQL)
        let date = message.internalDate.millisecondsSince1970
        func add(_ role: String, _ addresses: [EmailAddress]) throws {
            for entry in addresses {
                try insert.execute(arguments: [message.id, role, entry.name, entry.address, date])
            }
        }
        try add("from", [message.headers.from])
        try add("to", message.headers.to)
        try add("cc", message.headers.cc)
        try add("replyTo", message.headers.replyTo)
    }

    private static let rowInsertSQL = insertSQL(
        source: "SELECT ? AS messageId, ? AS role, ? AS name, ? AS address, ? AS internalDate")

    /// Inserts a row for each row of `source`, a select of `messageId`, `role`, `name`, `address` and
    /// `internalDate`, skipping an empty address. Every row is written through here, so the fill and `apply`
    /// trim, fold case and split off the domain the same way.
    private static func insertSQL(source: String) -> String {
        """
        INSERT OR IGNORE INTO \(table) (messageId, role, address, domain, name, internalDate)
        SELECT messageId, role, address,
               CASE WHEN instr(address, '@') > 0
                    THEN substr(address, length(rtrim(address, replace(address, '@', ''))) + 1) ELSE '' END,
               name, internalDate
        FROM (
          SELECT messageId, role, lower(trim(coalesce(address, ''))) AS address,
                 trim(coalesce(name, '')) AS name, internalDate
          FROM (\(source))
        )
        WHERE address <> ''
        """
    }
}

// MARK: Ranking

/// One row per address of the recipient index, with what compose's ranking reads (migration
/// `Schema.recipientRanking`, decision 0103), so a lookup ranks the matching addresses without reading their rows.
///
/// - `recipientAddress.isSend` is 1 on the row that counts a message as a send to its address: a `to` or `cc` row
///   whose message has no `DRAFT` label, since a draft wasn't sent, and has the `SENT` label or is from a sendable
///   address (the primary address or an accepted alias, `MailStore.fetchSendableAddresses`'s rule, compared without
///   case), and of a message naming the address in both To and Cc only the first row. `sendSQL` is that rule, the one
///   place it is written.
/// - `recipientPerson` holds each address once: its domain, how many index rows name it, how many messages sent to
///   it (`sentCount`, the rows with `isSend`), the newest of those (`lastSent`) and the newest message naming it at
///   all (`lastSeen`). An address with no row left has no person.
/// - `recipientPersonName` holds each name an address was given once, with how many rows gave it, and
///   `recipientPersonNameIndex`, an FTS5 index of those names with the same rowids, serves the name match.
///
/// Triggers keep them in step with every write of the index: a row's insert counts it and works out its `isSend`, a
/// change of `isSend` moves the address's sends, and a delete, by `apply`'s rewrite of a message or by the cascade
/// of a deleted message, takes it out. A `SENT` or `DRAFT` label added or removed works out its message's rows
/// again; a change of the sendable addresses works out every row again (`MailStore.replaceSendAs`, `resyncSends`).
/// Rows stored before the migration are ranked after launch by `rebuildNextRankingBatch`, a batch per write
/// transaction, which the migration records as owed (decision 0140).
extension RecipientIndex {
    static let personTable = "recipientPerson"
    static let personNameTable = "recipientPersonName"
    static let personNameIndex = "recipientPersonNameIndex"
    /// One row (id 1) while the rows stored before the ranking are owed a rebuild (`rebuildNextRankingBatch`), with
    /// how far it got: `sendsAfterRowID`, the rowid up to which every row's `isSend` was worked out again, null once
    /// all were, and `afterAddress`, the address up to which every address was ranked afresh.
    static let rankingFillTable = "recipientRankingFill"

    /// Whether the index row `row` (a table name or alias, or `new` in a trigger) counts its message as a send to
    /// its address, as 1 or 0.
    static func sendSQL(_ row: String) -> String {
        """
        CASE WHEN \(row).role IN ('to', 'cc')
          AND NOT EXISTS (SELECT 1 FROM \(Schema.Table.messageLabel) d
                          WHERE d.messageId = \(row).messageId AND d.labelId = '\(Label.draftID)')
          AND (EXISTS (SELECT 1 FROM \(Schema.Table.messageLabel) l
                       WHERE l.messageId = \(row).messageId AND l.labelId = '\(Label.sentID)')
               OR (SELECT lower(m.fromAddress) FROM \(Schema.Table.message) m WHERE m.id = \(row).messageId)
                  IN (SELECT lower(address) FROM \(Schema.Table.sendAs)
                      WHERE isPrimary = 1 OR verificationStatus = '\(SendAsAddress.acceptedStatus)'))
          AND \(row).rowid = (SELECT min(s.rowid) FROM \(table) s
                              WHERE s.messageId = \(row).messageId AND s.address = \(row).address
                                AND s.role IN ('to', 'cc'))
        THEN 1 ELSE 0 END
        """
    }

    static func createRanking(_ db: Database) throws {
        try db.alter(table: table) { t in
            t.add(column: "isSend", .integer).notNull().defaults(to: 0)
        }
        // An address's sends, newest last, for its `lastSent` when its newest send goes.
        try db.execute(sql: """
            CREATE INDEX \(table)_on_address_internalDate_sends ON \(table) (address, internalDate) WHERE isSend = 1
            """)
        try db.create(table: personTable) { t in
            t.primaryKey("address", .text)
            t.column("domain", .text).notNull()
            t.column("rowCount", .integer).notNull()
            t.column("sentCount", .integer).notNull()
            // Milliseconds since 1970; null while no message was sent to the address.
            t.column("lastSent", .integer)
            t.column("lastSeen", .integer).notNull()
        }
        try db.create(index: "\(personTable)_on_domain", on: personTable, columns: ["domain"])
        try db.create(table: personNameTable) { t in
            t.autoIncrementedPrimaryKey("id")
            t.column("address", .text).notNull()
            t.column("name", .text).notNull()
            t.column("rowCount", .integer).notNull()
            t.uniqueKey(["address", "name"])
        }
        try db.execute(sql: """
            CREATE VIRTUAL TABLE \(personNameIndex) USING fts5(name, tokenize = 'unicode61 remove_diacritics 2');
            CREATE TRIGGER \(personNameTable)_insert AFTER INSERT ON \(personNameTable)
            BEGIN
              INSERT INTO \(personNameIndex) (rowid, name) VALUES (new.id, new.name);
            END;
            CREATE TRIGGER \(personNameTable)_delete AFTER DELETE ON \(personNameTable)
            BEGIN
              DELETE FROM \(personNameIndex) WHERE rowid = old.id;
            END;

            CREATE TRIGGER \(table)_person_insert AFTER INSERT ON \(table)
            BEGIN
              INSERT INTO \(personTable) (address, domain, rowCount, sentCount, lastSent, lastSeen)
                VALUES (new.address, new.domain, 1, 0, NULL, new.internalDate)
                ON CONFLICT (address) DO UPDATE SET rowCount = rowCount + 1, lastSeen = max(lastSeen, excluded.lastSeen);
              INSERT INTO \(personNameTable) (address, name, rowCount) SELECT new.address, new.name, 1 WHERE new.name <> ''
                ON CONFLICT (address, name) DO UPDATE SET rowCount = rowCount + 1;
              UPDATE \(table) SET isSend = 1 WHERE rowid = new.rowid AND new.role IN ('to', 'cc') AND \(sendSQL("new")) = 1;
            END;

            CREATE TRIGGER \(table)_person_send AFTER UPDATE OF isSend ON \(table) WHEN new.isSend <> old.isSend
            BEGIN
              UPDATE \(personTable) SET sentCount = sentCount + new.isSend - old.isSend,
                lastSent = CASE WHEN new.isSend = 1 THEN max(coalesce(lastSent, new.internalDate), new.internalDate)
                  ELSE (SELECT max(s.internalDate) FROM \(table) s WHERE s.address = new.address AND s.isSend = 1) END
              WHERE address = new.address;
            END;

            CREATE TRIGGER \(table)_person_delete AFTER DELETE ON \(table)
            WHEN EXISTS (SELECT 1 FROM \(personTable) WHERE address = old.address)
            BEGIN
              UPDATE \(personTable) SET rowCount = rowCount - 1, sentCount = sentCount - old.isSend,
                lastSent = CASE WHEN old.isSend = 1 AND old.internalDate >= lastSent
                  THEN (SELECT max(s.internalDate) FROM \(table) s WHERE s.address = old.address AND s.isSend = 1)
                  ELSE lastSent END,
                lastSeen = CASE WHEN old.internalDate >= lastSeen
                  THEN coalesce((SELECT max(s.internalDate) FROM \(table) s WHERE s.address = old.address), lastSeen)
                  ELSE lastSeen END
              WHERE address = old.address;
              DELETE FROM \(personTable) WHERE address = old.address AND rowCount <= 0;
              UPDATE \(personNameTable) SET rowCount = rowCount - 1
                WHERE old.name <> '' AND address = old.address AND name = old.name;
              DELETE FROM \(personNameTable) WHERE old.name <> '' AND address = old.address AND name = old.name
                AND rowCount <= 0;
            END;

            CREATE TRIGGER \(Schema.Table.messageLabel)_send_insert AFTER INSERT ON \(Schema.Table.messageLabel)
            WHEN new.labelId IN ('\(Label.sentID)', '\(Label.draftID)')
            BEGIN
              \(resyncSQL(messageID: "new.messageId"));
            END;
            CREATE TRIGGER \(Schema.Table.messageLabel)_send_delete AFTER DELETE ON \(Schema.Table.messageLabel)
            WHEN old.labelId IN ('\(Label.sentID)', '\(Label.draftID)')
            BEGIN
              \(resyncSQL(messageID: "old.messageId"));
            END;
            """)
        try db.create(table: rankingFillTable) { t in
            t.primaryKey("id", .integer).check { $0 == 1 }
        }
        try db.execute(sql: "INSERT INTO \(rankingFillTable) (id) SELECT 1 WHERE EXISTS (SELECT 1 FROM \(table))")
    }

    /// Works out `isSend` again for the `to` and `cc` rows of the message `messageID` (an SQL expression), or of
    /// every message when nil, writing only the rows that change, whose trigger moves their address's sends.
    private static func resyncSQL(messageID: String?) -> String {
        """
        UPDATE \(table) SET isSend = \(sendSQL(table))
        WHERE \(messageID.map { "messageId = \($0) AND " } ?? "")role IN ('to', 'cc') AND isSend <> \(sendSQL(table))
        """
    }

    /// Works out every row's `isSend` again, after the sendable addresses changed.
    static func resyncSends(_ db: Database) throws {
        try db.execute(sql: resyncSQL(messageID: nil))
    }

    /// Adds the rebuild's progress to its record (migration `Schema.recipientRankingBatches`). A rebuild owed
    /// from before starts at the first row and the first address.
    static func recordRankingProgress(_ db: Database) throws {
        try db.alter(table: rankingFillTable) { t in
            t.add(column: "sendsAfterRowID", .integer).defaults(to: 0)
            t.add(column: "afterAddress", .text).notNull().defaults(to: "")
        }
    }

    /// Does the next batch of the ranking's rebuild, when the migration recorded it owed, in the caller's write
    /// transaction, and records how far it got. Returns true when nothing more is owed, having cleared the record.
    ///
    /// Rows written since the migration are already ranked by the triggers; the rebuild replaces what the ranking
    /// holds with the same rule worked out over every row, in two passes, so that no transaction reads more than
    /// about `limit` rows (decision 0140):
    /// - first every row's `isSend`, `limit` rows by rowid at a time. A row the pass already did is kept right by the
    ///   triggers, as a new row is; the `isSend` trigger's change to a person not yet ranked afresh is replaced by
    ///   the second pass.
    /// - then the people, from `limit` rows by address at a time and every other row of the last address, so a
    ///   batch holds every row of each address it ranks: each address's person and names are deleted and written
    ///   again from its rows. An address ranked afresh is kept right by the triggers from then on; one not yet
    ///   ranked afresh answers the lookup from what the triggers wrote. The last batch also deletes the people
    ///   after the last address, which have no row.
    ///
    /// One address's rows are never split across batches, so a batch can read more than `limit` rows when one
    /// address has more: the account's own address, in the To of most mail it receives, is the largest.
    static func rebuildNextRankingBatch(limit: Int, _ db: Database) throws -> Bool {
        guard let owed = try Row.fetchOne(db, sql: "SELECT sendsAfterRowID, afterAddress FROM \(rankingFillTable)") else {
            return true
        }
        if let after: Int64 = owed["sendsAfterRowID"] {
            let end = try Int64.fetchOne(db, sql: """
                SELECT max(rowid) FROM (SELECT rowid FROM \(table) WHERE rowid > ? ORDER BY rowid LIMIT ?)
                """, arguments: [after, limit])
            if let end {
                try db.execute(sql: """
                    UPDATE \(table) SET isSend = \(sendSQL(table))
                    WHERE rowid > ? AND rowid <= ? AND role IN ('to', 'cc') AND isSend <> \(sendSQL(table))
                    """, arguments: [after, end])
            }
            try db.execute(sql: "UPDATE \(rankingFillTable) SET sendsAfterRowID = ?", arguments: [end])
            return false
        }
        let after: String = owed["afterAddress"]
        // The address of the `limit`th row after `after`, or the last address when fewer rows are left.
        let end = try String.fetchOne(db, sql: """
            SELECT address FROM \(table) WHERE address > ? ORDER BY address LIMIT 1 OFFSET ?
            """, arguments: [after, limit - 1])
            ?? String.fetchOne(db, sql: "SELECT max(address) FROM \(table) WHERE address > ?", arguments: [after])
        guard let end else {
            try db.execute(sql: "DELETE FROM \(personNameTable) WHERE address > ?", arguments: [after])
            try db.execute(sql: "DELETE FROM \(personTable) WHERE address > ?", arguments: [after])
            try db.execute(sql: "DELETE FROM \(rankingFillTable)")
            return true
        }
        let range: StatementArguments = [after, end]
        try db.execute(sql: "DELETE FROM \(personNameTable) WHERE address > ? AND address <= ?", arguments: range)
        try db.execute(sql: "DELETE FROM \(personTable) WHERE address > ? AND address <= ?", arguments: range)
        try db.execute(sql: """
            INSERT INTO \(personTable) (address, domain, rowCount, sentCount, lastSent, lastSeen)
            SELECT address, min(domain), count(*), sum(isSend), max(CASE WHEN isSend = 1 THEN internalDate END),
                   max(internalDate)
            FROM \(table) WHERE address > ? AND address <= ? GROUP BY address
            """, arguments: range)
        try db.execute(sql: """
            INSERT INTO \(personNameTable) (address, name, rowCount)
            SELECT address, name, count(*) FROM \(table) WHERE address > ? AND address <= ? AND name <> ''
            GROUP BY address, name
            """, arguments: range)
        try db.execute(sql: "UPDATE \(rankingFillTable) SET afterAddress = ?", arguments: [end])
        return false
    }

    /// Empties the ranking ahead of deleting every message, so the delete trigger, which runs only for an address
    /// that has a person, does nothing per row.
    static func eraseRanking(_ db: Database) throws {
        try db.execute(sql: """
            DELETE FROM \(personNameTable);
            DELETE FROM \(personTable);
            DELETE FROM \(rankingFillTable);
            """)
    }
}
