import GRDB

/// Keeps a `thread` row's summary columns in step with its messages. Every write that changes a thread's
/// messages or their labels calls `refresh` in the same transaction.
enum ThreadSummary {
    /// Messages with any of these labels are left out of a thread's inbox row (count, subject, snippet, date,
    /// senders, unread, in inbox) and its message list (`MailStore.threadMessages(id:)`):
    /// - `TRASH`: Gmail deletes a message by adding this label, so a deleted reply stays in its thread.
    /// - `SPAM`: spam is never shown as part of a conversation.
    /// - `DRAFT`: drafts belong to compose, a later goal. Until then they are not shown and not counted.
    /// The messages stay stored, so a later Trash, Spam or Drafts view can read them.
    static let hiddenLabelIDs = [Label.trashID, Label.spamID, Label.draftID]

    /// A condition, for `message` aliased as `alias`, that holds for messages a thread shows. Bind
    /// `hiddenLabelIDs` to its placeholders.
    static func shownMessageCondition(alias: String) -> String {
        let placeholders = hiddenLabelIDs.map { _ in "?" }.joined(separator: ", ")
        return """
            NOT EXISTS (SELECT 1 FROM \(Schema.Table.messageLabel) hidden
                        WHERE hidden.messageId = \(alias).id AND hidden.labelId IN (\(placeholders)))
            """
    }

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

    /// Recomputes the thread's summary from the messages it shows, or deletes the thread when it has no messages
    /// stored at all. A thread whose messages are all hidden keeps its row, with an empty summary, out of the
    /// inbox.
    static func refresh(_ threadID: String, _ db: Database) throws {
        let stored = try Int.fetchOne(
            db, sql: "SELECT COUNT(*) FROM \(Schema.Table.message) WHERE threadId = ?", arguments: [threadID]) ?? 0
        guard stored > 0 else {
            try db.execute(sql: "DELETE FROM \(Schema.Table.thread) WHERE id = ?", arguments: [threadID])
            return
        }

        let hidden = StatementArguments(hiddenLabelIDs)
        let rows = try Row.fetchAll(db, sql: """
            SELECT m.subject, m.snippet, m.fromName, m.fromAddress, m.internalDate
            FROM \(Schema.Table.message) m
            WHERE m.threadId = ? AND \(shownMessageCondition(alias: "m"))
            ORDER BY m.internalDate, m.id
            """, arguments: StatementArguments([threadID]) + hidden)

        var senderNames: [String] = []
        for row in rows {
            let name = EmailAddress(name: row["fromName"], address: row["fromAddress"]).displayName
            if !senderNames.contains(name) { senderNames.append(name) }
        }

        let flags = try Row.fetchOne(db, sql: """
            SELECT
              EXISTS (SELECT 1 FROM \(Schema.Table.messageLabel) ml JOIN \(Schema.Table.message) m ON m.id = ml.messageId
                      WHERE m.threadId = ? AND ml.labelId = ? AND \(shownMessageCondition(alias: "m"))) AS isUnread,
              EXISTS (SELECT 1 FROM \(Schema.Table.messageLabel) ml JOIN \(Schema.Table.message) m ON m.id = ml.messageId
                      WHERE m.threadId = ? AND ml.labelId = ? AND \(shownMessageCondition(alias: "m"))) AS isInInbox
            """, arguments: StatementArguments([threadID, Label.unreadID]) + hidden
                + StatementArguments([threadID, Label.inboxID]) + hidden)

        try db.execute(sql: """
            UPDATE \(Schema.Table.thread)
            SET subject = ?, snippet = ?, senderNames = ?, lastMessageDate = ?, messageCount = ?,
                isUnread = ?, isInInbox = ?
            WHERE id = ?
            """, arguments: [
                rows.first?["subject"] as String? ?? "",
                rows.last?["snippet"] as String? ?? "",
                joinSenderNames(senderNames),
                rows.last?["internalDate"] as Int64? ?? 0,
                rows.count,
                flags?["isUnread"] as Bool? ?? false,
                flags?["isInInbox"] as Bool? ?? false,
                threadID,
            ])
    }
}
