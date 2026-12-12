import GRDB

/// Keeps a `thread` row's summary columns in step with its messages. Every write that changes a thread's
/// messages or their labels calls `refresh` in the same transaction.
enum ThreadSummary {
    /// Joins sender names in the `senderNames` column. A control character no display name contains; one that
    /// did would have it removed.
    static let separator: Character = "\u{1F}"

    static func joinSenderNames(_ names: [String]) -> String {
        names.map { $0.filter { $0 != separator } }.joined(separator: String(separator))
    }

    static func splitSenderNames(_ joined: String) -> [String] {
        joined.isEmpty ? [] : joined.split(separator: separator, omittingEmptySubsequences: false).map(String.init)
    }

    /// Makes sure the thread row exists, so a message can reference it.
    static func ensureThread(_ threadID: String, _ db: Database) throws {
        try db.execute(
            sql: "INSERT INTO \(Schema.Table.thread) (id) VALUES (?) ON CONFLICT (id) DO NOTHING",
            arguments: [threadID])
    }

    /// Recomputes the thread's summary from its messages, or deletes the thread when it has none left.
    static func refresh(_ threadID: String, _ db: Database) throws {
        let rows = try Row.fetchAll(db, sql: """
            SELECT subject, snippet, fromName, fromAddress, internalDate
            FROM \(Schema.Table.message)
            WHERE threadId = ?
            ORDER BY internalDate, id
            """, arguments: [threadID])
        guard let first = rows.first, let last = rows.last else {
            try db.execute(sql: "DELETE FROM \(Schema.Table.thread) WHERE id = ?", arguments: [threadID])
            return
        }

        var senderNames: [String] = []
        for row in rows {
            let name = EmailAddress(name: row["fromName"], address: row["fromAddress"]).displayName
            if !senderNames.contains(name) { senderNames.append(name) }
        }

        let flags = try Row.fetchOne(db, sql: """
            SELECT
              EXISTS (SELECT 1 FROM \(Schema.Table.messageLabel) ml JOIN \(Schema.Table.message) m ON m.id = ml.messageId
                      WHERE m.threadId = ?1 AND ml.labelId = ?2) AS isUnread,
              EXISTS (SELECT 1 FROM \(Schema.Table.messageLabel) ml JOIN \(Schema.Table.message) m ON m.id = ml.messageId
                      WHERE m.threadId = ?1 AND ml.labelId = ?3) AS isInInbox
            """, arguments: [threadID, Label.unreadID, Label.inboxID])

        try db.execute(sql: """
            UPDATE \(Schema.Table.thread)
            SET subject = ?, snippet = ?, senderNames = ?, lastMessageDate = ?, messageCount = ?,
                isUnread = ?, isInInbox = ?
            WHERE id = ?
            """, arguments: [
                first["subject"] as String,
                last["snippet"] as String,
                joinSenderNames(senderNames),
                last["internalDate"] as Int64,
                rows.count,
                flags?["isUnread"] as Bool? ?? false,
                flags?["isInInbox"] as Bool? ?? false,
                threadID,
            ])
    }
}
