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
    }

    static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()

        migrator.registerMigration("v1: threads, messages, labels, sync state") { db in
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

        return migrator
    }
}
