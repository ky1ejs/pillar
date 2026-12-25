import GRDB

/// The index of every address in stored mail (migration `Schema.recipientIndex`, decision 0093), which compose's
/// recipient suggestions read (PILLAR-206).
///
/// `recipientAddress` holds one row for each place a stored message names an address: its sender (`from`), and every
/// entry of its To (`to`), Cc (`cc`) and Reply-To (`replyTo`). Each row has the address folded to lower case, which
/// makes an address one entry whatever its case; the domain after its last `@`; the name the message gave it,
/// trimmed and possibly empty; and the message's date. A message names an address in one role once.
///
/// `recipientName` is an FTS5 index of the rows' names, with the same rowids, kept by triggers, so a prefix match
/// on a word of a name is an FTS5 prefix query. A prefix match on the address or the domain is a range over the
/// `(address, internalDate)` or `(domain)` index.
///
/// What a suggestion's ranking needs is worked out from those rows by one query, grouped by address:
/// - the newest non-empty name: the name of the newest row with one;
/// - the mail the account sent naming it in To or Cc, and the newest of those: the rows in `to` or `cc` whose message
///   has the `SENT` label or was sent from a sendable address (`MailStore.fetchSendableAddresses`'s rule),
///   counted by message;
/// - the newest stored mail naming it at all: the newest row's date.
/// Whether mail was sent is read from the message's labels and the send-as table when the query runs, so a
/// relabel, or a new send-as listing, needs no write here.
///
/// `MailStore.apply` rewrites a message's rows in the transaction that writes the message; a message's rows go with
/// it by the foreign key's cascade, and the trigger takes their names out of `recipientName`. The migration fills
/// the rows for mail already stored with one statement over the message rows' headers (`indexAll`).
///
/// Case is folded by SQLite's `lower`, which folds ASCII letters only: an address that differs in the case of a
/// letter outside ASCII is two entries. Every path folds the same way, since every row is written through `insertSQL`.
enum RecipientIndex {
    static let table = "recipientAddress"
    static let nameTable = "recipientName"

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

    /// Writes the rows of every stored message, from their stored headers. Run once, by the migration, on empty
    /// tables.
    static func indexAll(_ db: Database) throws {
        func list(_ role: String, _ column: String) -> String {
            """
            SELECT m.id AS messageId, '\(role)' AS role, json_extract(j.value, '$.name') AS name,
                   json_extract(j.value, '$.address') AS address, m.internalDate AS internalDate
            FROM \(Schema.Table.message) m, json_each(m.\(column)) j
            """
        }
        try db.execute(sql: insertSQL(source: """
            SELECT m.id AS messageId, 'from' AS role, m.fromName AS name, m.fromAddress AS address,
                   m.internalDate AS internalDate
            FROM \(Schema.Table.message) m
            UNION ALL \(list("to", "toAddresses"))
            UNION ALL \(list("cc", "ccAddresses"))
            UNION ALL \(list("replyTo", "replyToAddresses"))
            """))
    }

    /// Replaces the rows of `message`, which the caller has just written to the store, with ones made from its
    /// headers, one insert per address. Both statements are cached on the connection, since `apply` runs them for
    /// every message it writes: one statement reading the message's JSON back, as `indexAll` does, cost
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
    /// `internalDate`, skipping an empty address. Every row is written through here, so the migration and `apply`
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
