import Foundation
import GRDB

/// Which stored threads a search looks through.
public enum SearchScope: Sendable, Hashable {
    /// Threads the inbox shows (FR-28). The default.
    case inbox
    /// Every stored thread, archived ones too, except those whose every message is in Trash or Spam (FR-29's
    /// store half, for the All Mail switch).
    case everythingStored
}

/// The full-text index over stored mail (migrations v6 and v7, decisions 0056 and 0059): one row per message, in FTS5
/// `messageSearch`, whose rowid is the message row's rowid. Its columns are the subject, the sender's name and
/// address, the To and Cc names and addresses, and the body text: the `text/plain` parts and the `text/html`
/// parts turned to text (`HTMLText`). Attachments are never indexed.
///
/// `MailStore.apply` reindexes every message it writes or whose body parts it replaces, in the same transaction; a
/// trigger deletes a message's row whenever the message row goes, cascades included. So the index has at most one
/// row per message, and one for every message written since v6. Mail stored before v6 is indexed after launch, by
/// `MailStore.fillSearchIndex` (migration v7); until it finishes, search answers from what is indexed so far.
///
/// The tokenizer is `unicode61` with `remove_diacritics 2`: words are runs of letters and digits, matched without
/// case or accents. It has no dictionary for languages written without spaces, such as Chinese and Japanese: a run of
/// those characters between spaces or punctuation is one word, which a search finds by its start only.
enum SearchIndex {
    static let table = "messageSearch"

    static func createTable(_ db: Database) throws {
        try db.execute(sql: """
            CREATE VIRTUAL TABLE \(table) USING fts5(
              subject, sender, recipients, body,
              tokenize = 'unicode61 remove_diacritics 2'
            )
            """)
        try db.execute(sql: """
            CREATE TRIGGER message_search_delete AFTER DELETE ON \(Schema.Table.message)
            BEGIN
              DELETE FROM \(table) WHERE rowid = old.rowid;
            END
            """)
        // Serves the search over everything stored (`searchSQL`) with no sort, as the inbox index does the inbox's.
        try db.create(index: "thread_on_lastMessageDate_id", on: Schema.Table.thread, columns: ["lastMessageDate", "id"])
    }

    /// Indexes nothing: empties the table, which is new and empty when migration v6 runs. Don't call it to index
    /// mail; `MailStore.fillSearchIndex` does that. It keeps the name v6, which can't change once shipped, calls:
    /// v6 once indexed every stored message here, on the thread that opens the store at launch, which for a few
    /// thousand HTML mails could outlast the launch watchdog (PILLAR-149, decision 0059). Migration v7 now records
    /// the fill as owed (`Schema.Table.searchIndexFill`), and `MailStore.fillSearchIndex` does it after launch.
    static func indexAll(_ db: Database) throws {
        try db.execute(sql: "DELETE FROM \(table)")
    }

    /// One message's index row, worked out but not yet written.
    struct PendingRow {
        var rowID: Int64
        var messageID: String
        var subject: String
        var sender: String
        var recipients: String
        var body: String
    }

    /// Replaces the index row of message `messageID` with one made from what the store holds now. Does nothing for a
    /// message the store lacks: the delete trigger has already removed its row.
    static func reindex(messageID: String, _ db: Database) throws {
        guard let row = try pendingRow(messageID: messageID, db) else { return }
        try write(row, db)
    }

    /// The index row message `messageID` would get from what the store holds now, or nil when the store lacks it.
    /// Only reads, so the fill can work rows out in a read transaction, HTML and all, and write them in a short one.
    private static func pendingRow(messageID: String, _ db: Database) throws -> PendingRow? {
        guard let row = try Row.fetchOne(db, sql: """
            SELECT rowid, subject, fromName, fromAddress, toAddresses, ccAddresses
            FROM \(Schema.Table.message) WHERE id = ?
            """, arguments: [messageID]) else { return nil }
        let parts = try Row.fetchAll(db, sql: """
            SELECT mimeType, filename, attachmentId, text FROM \(Schema.Table.messagePart)
            WHERE messageId = ? ORDER BY position
            """, arguments: [messageID])
        let decoder = JSONDecoder()
        var recipients: [String] = []
        for column in ["toAddresses", "ccAddresses"] {
            let json: String = row[column]
            for address in (try? decoder.decode([EmailAddress].self, from: Data(json.utf8))) ?? [] {
                recipients += [address.name, address.address]
            }
        }
        let fromName: String = row["fromName"], fromAddress: String = row["fromAddress"]
        return PendingRow(
            rowID: row["rowid"], messageID: messageID,
            subject: normalized(row["subject"]),
            sender: normalized(fromName + " " + fromAddress),
            recipients: normalized(recipients.joined(separator: " ")),
            body: normalized(bodyText(parts)))
    }

    private static func write(_ row: PendingRow, _ db: Database) throws {
        try db.execute(sql: "DELETE FROM \(table) WHERE rowid = ?", arguments: [row.rowID])
        try db.execute(sql: "INSERT INTO \(table) (rowid, subject, sender, recipients, body) VALUES (?, ?, ?, ?, ?)",
                       arguments: [row.rowID, row.subject, row.sender, row.recipients, row.body])
    }

    // MARK: The fill after launch

    /// Whether the index still owes rows for mail stored before it (migration v7's marker).
    static func fillIsOwed(_ db: Database) throws -> Bool {
        try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM \(Schema.Table.searchIndexFill))") ?? false
    }

    /// Works out the index rows of up to `limit` messages that have none, those with the lowest rowids above
    /// `rowID`, in rowid order. Only reads. Empty when no message above `rowID` lacks a row.
    static func pendingRows(after rowID: Int64, limit: Int, _ db: Database) throws -> [PendingRow] {
        let ids = try String.fetchAll(db, sql: """
            SELECT m.id FROM \(Schema.Table.message) m
            WHERE m.rowid > ? AND NOT EXISTS (SELECT 1 FROM \(table) s WHERE s.rowid = m.rowid)
            ORDER BY m.rowid
            LIMIT ?
            """, arguments: [rowID, limit])
        return try ids.compactMap { try pendingRow(messageID: $0, db) }
    }

    /// Writes the rows `pendingRows` worked out, skipping each one the store has moved past since: its message is
    /// gone or its rowid now holds another message (the trigger took the row away, and `apply` indexed the new one),
    /// or it has a row already (`apply` wrote the message or its parts and indexed it from what it wrote). So a
    /// message never gets a second row, nor a row made from text older than its last write.
    static func writeIfStillMissing(_ rows: [PendingRow], _ db: Database) throws {
        for row in rows {
            let current = try String.fetchOne(
                db, sql: "SELECT id FROM \(Schema.Table.message) WHERE rowid = ?", arguments: [row.rowID])
            guard current == row.messageID else { continue }
            let indexed = try Bool.fetchOne(
                db, sql: "SELECT EXISTS (SELECT 1 FROM \(table) WHERE rowid = ?)", arguments: [row.rowID]) ?? false
            guard !indexed else { continue }
            try write(row, db)
        }
    }

    /// Clears migration v7's marker, once no message lacks a row. Run in a write transaction, so no write can slip
    /// in between the check and the clear.
    static func finishFillIfDone(_ db: Database) throws -> Bool {
        let missing = try Bool.fetchOne(db, sql: """
            SELECT EXISTS (
              SELECT 1 FROM \(Schema.Table.message) m
              WHERE NOT EXISTS (SELECT 1 FROM \(table) s WHERE s.rowid = m.rowid)
            )
            """) ?? false
        if !missing { try db.execute(sql: "DELETE FROM \(Schema.Table.searchIndexFill)") }
        return !missing
    }

    /// The body as the index holds it: the message's own `text/plain` parts and its `text/html` parts turned to
    /// text, both, so the words the thread shows (the HTML when there is any) are found even when the plain part is
    /// a stub. A part with a filename or an attachment id is an attachment, never the body.
    private static func bodyText(_ parts: [Row]) -> String {
        let body = parts.filter { ($0["filename"] as String?) == nil && ($0["attachmentId"] as String?) == nil }
        func texts(_ type: String) -> [String] {
            body.filter { ($0["mimeType"] as String) == type }.compactMap { $0["text"] as String? }
        }
        return (texts("text/plain") + texts("text/html").map(HTMLText.plainText(fromHTML:))).joined(separator: "\n")
    }

    /// Text in one Unicode form, so an accent typed as a separate combining mark matches one stored precomposed.
    private static func normalized(_ text: String) -> String {
        text.precomposedStringWithCanonicalMapping
    }

    /// The FTS5 query for what the user typed, or nil when it holds no word. The text is split into words at every
    /// character that isn't a letter, a digit or a combining mark, so quotes, `*`, `-`, `:`, brackets and other
    /// punctuation never reach FTS5. Each word is passed as a quoted string with a prefix star, so `NEAR`, `AND`,
    /// `OR` and `NOT` are words like any other; FTS5 needs every one to match.
    static func matchQuery(_ text: String) -> String? {
        var words: [String] = []
        var word = String.UnicodeScalarView()
        var hasLetterOrDigit = false
        func endWord() {
            if hasLetterOrDigit { words.append(String(word)) }
            word = String.UnicodeScalarView()
            hasLetterOrDigit = false
        }
        for scalar in normalized(text).unicodeScalars {
            switch scalar.properties.generalCategory {
            case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
                 .decimalNumber, .letterNumber, .otherNumber:
                word.append(scalar)
                hasLetterOrDigit = true
            case .nonspacingMark, .spacingMark, .enclosingMark:
                word.append(scalar)
            default:
                endWord()
            }
        }
        endWord()
        guard !words.isEmpty else { return nil }
        // A word holds no quote, so quoting it needs no escaping.
        return words.map { "\"\($0)\"*" }.joined(separator: " ")
    }

    /// Matching threads in `scope`, newest message first, each once. A thread matches when a message it shows (not
    /// in Trash or Spam, and not a draft, as `ThreadSummary.hiddenLabelIDs` says) matches every word.
    static func search(_ text: String, scope: SearchScope, limit: Int, _ db: Database) throws -> [InboxThread] {
        guard let query = matchQuery(text), limit > 0 else { return [] }
        return try InboxThread.fetchAll(
            db, sql: searchSQL(scope),
            arguments: StatementArguments(ThreadSummary.hiddenLabelIDs) + StatementArguments([query])
                + StatementArguments(ThreadSummary.hiddenLabelIDs)
                + StatementArguments([limit]))
    }

    /// The search query for `scope`. Bind hidden labels for the row scope, then the match query, hidden labels and limit.
    ///
    /// It walks the threads newest first, by `thread_on_isInInbox_lastMessageDate_id` for the inbox or
    /// `thread_on_lastMessageDate_id` for everything stored, and stops at `limit` matches, so it never sorts. Each
    /// thread's messages are checked against the matching rowids, which SQLite reads from the index once and keeps,
    /// with a Bloom filter. The `+` keeps SQLite from looking each thread's messages up by those rowids instead,
    /// one lookup per matching message for every thread walked: 276 ms, in a copy of the performance fixture on the
    /// mac studio's own SQLite, for a word in all its 55,000 messages. On the simulator this way takes about 8 ms for
    /// that word and about 11 ms for a rare one, which walks all 50,000 threads (`SearchPerformanceTests`). A test
    /// asserts the plan.
    static func searchSQL(_ scope: SearchScope) -> String {
        let scopeCondition = switch scope {
        case .inbox: "t.isInInbox = 1 AND "
        case .everythingStored: ""
        }
        return """
            SELECT t.id, t.subject, t.snippet, t.senderNames, t.lastMessageDate, t.messageCount, t.isUnread,
                   \(InboxThread.visibleMessageIDsSQL(thread: "t"))
            FROM \(Schema.Table.thread) t
            WHERE \(scopeCondition)EXISTS (
              SELECT 1 FROM \(Schema.Table.message) m
              WHERE m.threadId = t.id
                AND +m.rowid IN (SELECT rowid FROM \(table) WHERE \(table) MATCH ?)
                AND \(ThreadSummary.shownMessageCondition(alias: "m"))
            )
            ORDER BY t.lastMessageDate DESC, t.id DESC
            LIMIT ?
            """
    }
}
