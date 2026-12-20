import Foundation
import GRDB

/// Which stored threads a search looks through.
// periphery:ignore - the search screen (PILLAR-136) passes it; until then only the tests do
public enum SearchScope: Sendable, Hashable {
    /// Threads the inbox shows (FR-28). The default.
    case inbox
    /// Every stored thread, archived ones too, except those whose every message is in Trash or Spam (FR-29's
    /// store half, for the All Mail switch).
    case everythingStored
}

/// The full-text index over stored mail (migration v6, decision 0056): one row per message, in the FTS5 table
/// `messageSearch`, whose rowid is the message row's rowid. Its columns are the subject, the sender's name and
/// address, the To and Cc names and addresses, and the body text: the `text/plain` parts, or else the `text/html`
/// parts turned to text (`HTMLText`). Attachments are never indexed.
///
/// `MailStore.apply` reindexes every message it writes or whose body parts it replaces, in the same transaction; a
/// trigger deletes a message's row whenever the message row goes, cascades included. So the index always has one
/// row per message.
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

    /// Indexes every stored message afresh, as migration v6 does for mail stored before it.
    static func indexAll(_ db: Database) throws {
        try db.execute(sql: "DELETE FROM \(table)")
        let ids = try String.fetchAll(db, sql: "SELECT id FROM \(Schema.Table.message)")
        for id in ids { try reindex(messageID: id, db) }
    }

    /// Replaces the index row of message `messageID` with one made from what the store holds now. Does nothing for a
    /// message the store lacks: the delete trigger has already removed its row. Migration v6 runs it too, so it reads
    /// only columns that exist at v6; a later migration that changes them must index with code of its own.
    static func reindex(messageID: String, _ db: Database) throws {
        guard let row = try Row.fetchOne(db, sql: """
            SELECT rowid, subject, fromName, fromAddress, toAddresses, ccAddresses
            FROM \(Schema.Table.message) WHERE id = ?
            """, arguments: [messageID]) else { return }
        let rowID: Int64 = row["rowid"]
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
        try db.execute(sql: "DELETE FROM \(table) WHERE rowid = ?", arguments: [rowID])
        try db.execute(sql: "INSERT INTO \(table) (rowid, subject, sender, recipients, body) VALUES (?, ?, ?, ?, ?)",
                       arguments: [
                           rowID,
                           normalized(row["subject"]),
                           normalized(fromName + " " + fromAddress),
                           normalized(recipients.joined(separator: " ")),
                           normalized(bodyText(parts)),
                       ])
    }

    /// The body as the index holds it: the message's own `text/plain` parts, or, when it has none, its `text/html`
    /// parts turned to text. A part with a filename or an attachment id is an attachment, never the body.
    private static func bodyText(_ parts: [Row]) -> String {
        let body = parts.filter { ($0["filename"] as String?) == nil && ($0["attachmentId"] as String?) == nil }
        func texts(_ type: String) -> [String] {
            body.filter { ($0["mimeType"] as String) == type }.compactMap { $0["text"] as String? }
        }
        let plain = texts("text/plain")
        if !plain.isEmpty { return plain.joined(separator: "\n") }
        return texts("text/html").map(HTMLText.plainText(fromHTML:)).joined(separator: "\n")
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
            arguments: StatementArguments([query]) + StatementArguments(ThreadSummary.hiddenLabelIDs)
                + StatementArguments([limit]))
    }

    /// The search query for `scope`. Bind the match query, `ThreadSummary.hiddenLabelIDs` and the limit.
    ///
    /// It walks the threads newest first, by `thread_on_isInInbox_lastMessageDate_id` for the inbox or
    /// `thread_on_lastMessageDate_id` for everything stored, and stops at `limit` matches, so it never sorts. Each
    /// thread's messages are checked against the matching rowids, which SQLite reads from the index once and keeps,
    /// with a Bloom filter. The `+` keeps SQLite from looking each thread's messages up by those rowids instead,
    /// one lookup per matching message for every thread walked: 276 ms, in a copy of the performance fixture on the
    /// mac studio's own SQLite, for a word in all its 55,000 messages. On the simulator this way takes about 7 ms for
    /// that word and about 10 ms for a rare one, which walks all 50,000 threads (`SearchPerformanceTests`). A test
    /// asserts the plan.
    static func searchSQL(_ scope: SearchScope) -> String {
        let scopeCondition = switch scope {
        case .inbox: "t.isInInbox = 1 AND "
        case .everythingStored: ""
        }
        return """
            SELECT t.id, t.subject, t.snippet, t.senderNames, t.lastMessageDate, t.messageCount, t.isUnread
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
