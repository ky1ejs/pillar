import Foundation
import GRDB
import Synchronization

/// The app's local mail store: a SQLite database of threads, messages, labels, the Gmail history id and an
/// unfinished full sync's progress, and an outbox for offline actions.
///
/// Views read it through GRDB value observations (`MailStore.inbox`, `MailStore.threadMessages(id:)`) started on
/// `reader`. The sync engine writes it through `apply(_:)` and the other methods here, each one a
/// single transaction. The store has no network code and no UI.
public final class MailStore: Sendable {
    private let writer: any DatabaseWriter
    /// The app could not open its persistent store. Reads and sync can use memory for this launch,
    /// but account erasure and durable outgoing actions require access to the real database.
    public let isUnavailableFallback: Bool
    /// How many mail-changing transactions this store has run, bumped inside each one. Read by
    /// `writeMark()`, and checked by `apply(_:ifNothingWrittenSince:)` inside its own transaction.
    private let mailWrites = Mutex(0)
    private let outgoingSession = Mutex(0)

    /// Read-only access, for starting observations and one-off reads.
    public var reader: any DatabaseReader { writer }

    private init(writer: any DatabaseWriter, isUnavailableFallback: Bool = false) throws {
        self.writer = writer
        self.isUnavailableFallback = isUnavailableFallback
        try Schema.migrate(writer)
    }

    /// Opens, or creates, the store's database file at `url`, and brings its schema up to date.
    public convenience init(url: URL) throws {
        var configuration = Configuration()
        configuration.label = "PillarStore"
        try self.init(writer: DatabasePool(path: url.path(percentEncoded: false), configuration: configuration))
    }

    /// A store in memory, for tests and previews. Nothing is written to disk.
    public static func inMemory(isUnavailableFallback: Bool = false) throws -> MailStore {
        var configuration = Configuration()
        configuration.label = "PillarStore (memory)"
        return try MailStore(writer: DatabaseQueue(configuration: configuration),
                             isUnavailableFallback: isUnavailableFallback)
    }

    /// Where the app keeps its store: `Application Support/Pillar/Mail.sqlite` in the app's container. Creates
    /// the folder if needed. Its files stay readable after the first unlock, so a background sync can write them
    /// while the phone is locked.
    public static func defaultURL() throws -> URL {
        let folder = try FileManager.default
            .url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appending(path: "Pillar", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        return folder.appending(path: "Mail.sqlite", directoryHint: .notDirectory)
    }

    // MARK: Writes

    /// Applies a batch in one transaction: its messages, body parts, label changes and deletions, then its history
    /// id and its change to the full sync's progress. If any part fails, the transaction rolls back and the store is
    /// as it was before the call.
    ///
    /// Body parts, label changes and deletions for messages the store doesn't have are skipped.
    public func apply(_ batch: SyncBatch) throws {
        try writer.write { db in try write(batch, db) }
    }

    /// Where the store's mail stands: changed by every later mail write. See
    /// `apply(_:ifNothingWrittenSince:)`.
    public func writeMark() -> WriteMark {
        WriteMark(count: mailWrites.withLock { $0 })
    }

    /// Applies `batch` as `apply(_:)` does, but only if no `apply`, `replaceLabels` or `eraseAll` has run since `mark` was taken,
    /// checked in the same transaction. Returns false, writing nothing, if one has.
    ///
    /// For a writer outside the sync engine, such as `ThreadFetcher`, whose copy from Gmail may be older than what a
    /// sync stored while it waited for Gmail's answer: take the mark before the request, and on false fetch again.
    /// It holds for this `MailStore` object only, the one the app's sync engine writes through.
    public func apply(_ batch: SyncBatch, ifNothingWrittenSince mark: WriteMark) throws -> Bool {
        try writer.write { db in
            guard mailWrites.withLock({ $0 }) == mark.count else { return false }
            try write(batch, db)
            return true
        }
    }

    private func write(_ batch: SyncBatch, _ db: Database) throws {
        defer { mailWrites.withLock { $0 += 1 } }
        var touchedThreads = Set<String>()
        var relabelledMessages = Set<String>()
        // Messages whose search index row is rebuilt at the end of the batch: those written and those whose
        // body parts are replaced. A deleted message's row goes with it, by the trigger `SearchIndex` adds.
        var reindexed = Set<String>()

        for message in batch.messages {
            let record = try MessageRecord(message)
            if let previous = try String.fetchOne(
                db, sql: "SELECT threadId FROM \(Schema.Table.message) WHERE id = ?", arguments: [message.id]) {
                touchedThreads.insert(previous)
            }
            try ThreadSummary.ensureThread(message.threadID, db)
            // An upsert, not a replace: a replace deletes the row first and would cascade to its body parts.
            try record.upsert(db)
            try db.execute(
                sql: "DELETE FROM \(Schema.Table.messageLabel) WHERE messageId = ?", arguments: [message.id])
            for labelID in message.labelIDs {
                try insertLabel(labelID, messageID: message.id, db)
            }
            // The message's addresses, for recipient suggestions; its rows go with it if a later step deletes it.
            try RecipientIndex.reindex(message, db)
            touchedThreads.insert(message.threadID)
            reindexed.insert(message.id)
            relabelledMessages.insert(message.id)
        }

        for (messageID, parts) in batch.bodyParts {
            guard try threadID(ofMessage: messageID, db) != nil else { continue }
            try replaceBodyParts(parts, messageID: messageID, db)
            reindexed.insert(messageID)
        }

        for change in batch.labelChanges {
            guard let threadID = try threadID(ofMessage: change.messageID, db) else { continue }
            for labelID in change.removed {
                try db.execute(
                    sql: "DELETE FROM \(Schema.Table.messageLabel) WHERE messageId = ? AND labelId = ?",
                    arguments: [change.messageID, labelID])
            }
            for labelID in change.added {
                try insertLabel(labelID, messageID: change.messageID, db)
            }
            touchedThreads.insert(threadID)
            relabelledMessages.insert(change.messageID)
        }

        for messageID in relabelledMessages {
            try applyQueuedLabels(messageID: messageID, db)
        }

        for messageID in batch.deletedMessageIDs {
            guard let threadID = try threadID(ofMessage: messageID, db) else { continue }
            try db.execute(sql: "DELETE FROM \(Schema.Table.message) WHERE id = ?", arguments: [messageID])
            touchedThreads.insert(threadID)
        }

        for threadID in touchedThreads {
            try ThreadSummary.refresh(threadID, db)
        }

        for messageID in reindexed {
            try SearchIndex.reindex(messageID: messageID, db)
        }

        if let historyID = batch.historyID {
            try db.execute(sql: """
                INSERT INTO \(Schema.Table.syncState) (id, historyId) VALUES (1, ?)
                ON CONFLICT (id) DO UPDATE SET historyId = excluded.historyId
                """, arguments: [historyID])
        }

        switch batch.fullSync {
        case nil:
            break
        case .cleared:
            try clearFullSyncProgress(db)
        case let .listed(progress, threadIDs):
            let stored = try String.fetchOne(
                db, sql: "SELECT startHistoryId FROM \(Schema.Table.fullSyncProgress) WHERE id = 1")
            if stored != progress.startHistoryID { try clearFullSyncProgress(db) }
            try db.execute(sql: """
                INSERT INTO \(Schema.Table.fullSyncProgress) (id, startHistoryId, pageToken) VALUES (1, ?, ?)
                ON CONFLICT (id) DO UPDATE SET startHistoryId = excluded.startHistoryId, pageToken = excluded.pageToken
                """, arguments: [progress.startHistoryID, progress.pageToken])
            for threadID in threadIDs {
                try db.execute(sql: """
                    INSERT INTO \(Schema.Table.fullSyncListedThread) (threadId) VALUES (?) ON CONFLICT DO NOTHING
                    """, arguments: [threadID])
            }
        }
    }

    /// Indexes, for search, the mail stored before the index existed, if migration v7 recorded that as owed, and
    /// clears the record when no message lacks a row. Does nothing once the fill is done. Call it after launch, off
    /// the main thread: on a large store it parses every HTML body and can take many seconds (PILLAR-149).
    ///
    /// It works in batches of `fillBatchSize` messages, lowest rowid first. Each batch's rows are worked out in a
    /// read transaction, which doesn't hold up `apply`, and written in a write transaction of their own, which skips
    /// a message `apply` has indexed, changed or deleted meanwhile. So a fill that stops partway, the app killed or
    /// the store closed, keeps what it wrote, and the next one carries on with the messages still without a row.
    /// Search answers from what is indexed so far. Every transaction runs on GRDB's own queues through its async
    /// `read` and `write`, so the calling task suspends meanwhile and holds no cooperative thread.
    public func fillSearchIndex() async throws {
        // GRDB's queues run at `.userInitiated` (its default `Configuration.qos`), but its async `read` and `write`
        // take and give back a pooled connection at the calling task's priority. From a lower priority task, such as
        // the `.utility` one the app started this from, a read on the main thread could wait on that lower priority
        // thread for a connection: a priority inversion, which the Thread Performance Checker reports and
        // `scripts/test-ios` fails on (decision 0065). So the fill runs at GRDB's own priority, whoever calls it.
        // The batches' work runs on GRDB's queues at that priority either way.
        try await Task.detached(priority: .userInitiated) { [self] in try await fillSearchIndexBatches() }.value
    }

    private func fillSearchIndexBatches() async throws {
        guard try await reader.read(SearchIndex.fillIsOwed) else { return }
        var after = Int64.min
        while true {
            let cursor = after
            let rows = try await reader.read { db in
                try SearchIndex.pendingRows(after: cursor, limit: Self.fillBatchSize, db)
            }
            if let last = rows.last {
                try await writer.write { db in try SearchIndex.writeIfStillMissing(rows, db) }
                after = last.rowID
                continue
            }
            if try await writer.write(SearchIndex.finishFillIfDone) { return }
            // A message below the cursor still lacks a row: start another pass. This terminates because `apply`
            // indexes every message it writes, and `eraseAll` only removes messages, so normal writes cannot add
            // missing rows. If even a pass from the start finds nothing, leave the marker for a later fill.
            guard after != Int64.min else { return }
            after = Int64.min
        }
    }

    /// Indexes, for recipient suggestions, the mail stored before the recipient index existed, if its migration
    /// recorded that as owed (decision 0093), and clears the record when it is done. Does nothing once the fill is
    /// done. Call it after launch, off the main thread, as `fillSearchIndex` is: on a large store with ordinary
    /// headers it takes seconds.
    ///
    /// Each batch of `recipientFillBatchSize` messages is one write transaction that writes their rows and how far
    /// the fill got, so a fill that stops partway keeps what it wrote and the next one carries on after it. The
    /// index answers from what is filled so far. It runs at GRDB's own priority, for the reason `fillSearchIndex`
    /// gives.
    public func fillRecipientIndex() async throws {
        try await Task.detached(priority: .userInitiated) { [self] in
            // The ranking of the rows stored before it (decision 0103) first, a batch per transaction (decision 0148).
            while try await !writer.write({ db in
                try RecipientIndex.rebuildNextRankingBatch(limit: Self.recipientRankingBatchSize, db)
            }) {}
            while try await !writer.write({ db in
                try RecipientIndex.fillNextBatch(limit: Self.recipientFillBatchSize, db)
            }) {}
        }.value
    }

    /// Messages per batch of `fillRecipientIndex`. At about 5 µs an address row on the mac studio's simulator and six
    /// addresses a message, a batch holds the writer for about 15 ms there.
    static let recipientFillBatchSize = 500

    /// Rows per batch of the ranking's rebuild in `fillRecipientIndex` (`RecipientIndex.rebuildNextRankingBatch`).
    static let recipientRankingBatchSize = 5_000

    /// The next batch of stored messages that `SyncEngine.redecodeStoredText` owes a fetch (decision 0064): up to
    /// `limit` ids of messages migration v8 listed whose parts no sync has stored since, whatever their labels.
    /// Empty while the full sync v8 owes hasn't finished (no history id, or a full sync's progress), since that sync
    /// stores the inbox's mail afresh and takes it off the list, and empty when none is left.
    public func messagesToRedecode(limit: Int) async throws -> [String] {
        try await reader.read { db in
            let fullSyncDone = try Bool.fetchOne(db, sql: """
                SELECT EXISTS (SELECT 1 FROM \(Schema.Table.syncState))
                   AND NOT EXISTS (SELECT 1 FROM \(Schema.Table.fullSyncProgress))
                """) ?? false
            guard fullSyncDone else { return [] }
            return try String.fetchAll(db, sql: """
                SELECT messageId FROM \(Schema.Table.textRedecode) ORDER BY messageId LIMIT ?
                """, arguments: [limit])
        }
    }

    /// Takes the messages of one batch of `messagesToRedecode` off the list, in one transaction: each in `parts` that
    /// is still on it gets its parts stored afresh and its search row rebuilt; the rest of `batch` (gone from Gmail)
    /// is left as it was. A message a sync stored meanwhile is already off the list and keeps the sync's parts.
    public func applyRedecoded(_ parts: [String: [MessagePart]], batch: [String]) async throws {
        try await writer.write { db in
            for messageID in batch {
                let owed = try Bool.fetchOne(db, sql: """
                    SELECT EXISTS (SELECT 1 FROM \(Schema.Table.textRedecode) WHERE messageId = ?)
                    """, arguments: [messageID]) ?? false
                guard owed else { continue }
                if let messageParts = parts[messageID] {
                    try self.replaceBodyParts(messageParts, messageID: messageID, db)
                    try SearchIndex.reindex(messageID: messageID, db)
                } else {
                    try db.execute(
                        sql: "DELETE FROM \(Schema.Table.textRedecode) WHERE messageId = ?", arguments: [messageID])
                }
            }
        }
    }

    /// Messages per batch of `fillSearchIndex`. At the 4.5 ms an 80 KB newsletter took to turn to text on the mac
    /// studio, a batch of those takes under half a second there; most mail is much smaller.
    static let fillBatchSize = 100

    private func clearFullSyncProgress(_ db: Database) throws {
        try db.execute(sql: "DELETE FROM \(Schema.Table.fullSyncProgress)")
        try db.execute(sql: "DELETE FROM \(Schema.Table.fullSyncListedThread)")
    }

    /// Replaces the stored labels with `labels`, as `labels.list` returns them, and takes off stored messages every
    /// user label id the listing lacks: Gmail deleted that label, and its messages with it.
    ///
    /// The ids come from the messages' own label rows, not from the labels stored before, so an id that reached a
    /// message without ever being listed, or that an earlier listing left behind, goes too. A system label always
    /// stays, listed or not: one Gmail fixes (`Label.isSystemID`), or one the stored labels call a system label.
    /// Pass only a complete, successful listing: a missing user label means a deleted one.
    public func replaceLabels(_ labels: [Label]) throws {
        let listed = Set(labels.map(\.id))
        try writer.write { db in
            // A stale thread fetch must not restore a user label this listing removes from its messages.
            defer { mailWrites.withLock { $0 += 1 } }
            let storedSystem = try Set(String.fetchAll(
                db, sql: "SELECT id FROM \(Schema.Table.label) WHERE kind = ?",
                arguments: [Label.Kind.system.rawValue]))
            // Read through the labelId index, so a listing costs one pass over the distinct ids, not the rows.
            let onMessages = try String.fetchAll(
                db, sql: "SELECT DISTINCT labelId FROM \(Schema.Table.messageLabel)")
            for id in onMessages where !listed.contains(id) && !storedSystem.contains(id) && !Label.isSystemID(id) {
                try db.execute(sql: "DELETE FROM \(Schema.Table.messageLabel) WHERE labelId = ?", arguments: [id])
            }
            try Label.deleteAll(db)
            for label in labels {
                try label.insert(db)
            }
            try reapplySnoozedMemberships(db)
        }
    }

    /// Replaces the stored send-as addresses with `addresses`, as `settings.sendAs.list` returns them, in one
    /// transaction. Pass only a complete, successful listing: an address it lacks is gone from the account.
    public func replaceSendAs(_ addresses: [SendAsAddress]) throws {
        try writer.write { db in
            let sendable = { Set(try Self.fetchSendableAddresses(db).map { $0.address.lowercased() }) }
            let before = try sendable()
            try db.execute(sql: "DELETE FROM \(Schema.Table.sendAs)")
            for (position, entry) in addresses.enumerated() {
                try db.execute(sql: """
                    INSERT INTO \(Schema.Table.sendAs)
                      (address, displayName, isPrimary, isDefault, verificationStatus, position)
                    VALUES (?, ?, ?, ?, ?, ?)
                    ON CONFLICT (address) DO NOTHING
                    """, arguments: [
                        entry.address, entry.displayName, entry.isPrimary, entry.isDefault,
                        entry.verificationStatus, position,
                    ])
            }
            // Which mail counts as sent depends on the sendable addresses: rank the recipients again when they
            // change (decision 0103).
            if try sendable() != before { try RecipientIndex.resyncSends(db) }
        }
    }

    /// Queues an archive for the current account and takes the thread out of the inbox in the same transaction.
    /// Targets the shown messages with INBOX at the time of the action. An absent or already archived thread
    /// queues nothing.
    @discardableResult
    public func archive(threadID: String, accountID: String) throws -> String? {
        guard !isUnavailableFallback else { throw CocoaError(.fileWriteUnknown) }
        return try queueLabelEdit(threadID: threadID, accountID: accountID, labelID: Label.inboxID, add: false)
    }

    /// Moves the currently visible messages to Trash locally and queues them for delivery.
    public func trash(threadID: String, accountID: String, visibleMessageIDs: Set<String>? = nil) throws -> String? {
        guard !isUnavailableFallback else { throw CocoaError(.fileWriteUnknown) }
        return try queueLabelEdit(
            threadID: threadID, accountID: accountID, labelID: Label.trashID, add: true,
            visibleMessageIDs: visibleMessageIDs)
    }

    /// Edits a user label on the currently visible messages, or moves them back to Inbox.
    public func setLabel(threadID: String, accountID: String, labelID: String, add: Bool) throws -> String? {
        guard !labelID.isEmpty, labelID != Label.localSnoozedID,
              labelID == Label.inboxID || !Label.isSystemID(labelID) else { return nil }
        guard !isUnavailableFallback else { throw CocoaError(.fileWriteUnknown) }
        return try queueLabelEdit(threadID: threadID, accountID: accountID, labelID: labelID, add: add)
    }

    /// Takes `UNREAD` off those of `messageIDs` that are shown and still unread, and queues the edit for delivery. A
    /// message outside `messageIDs`, such as a reply stored since the user saw the thread, stays unread.
    public func markRead(threadID: String, accountID: String, messageIDs: Set<String>) throws -> String? {
        guard !isUnavailableFallback else { throw CocoaError(.fileWriteUnknown) }
        return try queueLabelEdit(
            threadID: threadID, accountID: accountID, labelID: Label.unreadID, add: false,
            visibleMessageIDs: messageIDs)
    }

    /// Applies one bulk action atomically. Each thread keeps its own outbox row and verification receipt.
    public func queueBulkEdit(threadIDs: Set<String>, accountID: String, edit: BulkMailboxEdit) throws -> [String] {
        guard !isUnavailableFallback else { throw CocoaError(.fileWriteUnknown) }
        let labelID: String
        let add: Bool
        var visibleMessageIDs: Set<String>?
        switch edit {
        case .archive:
            (labelID, add) = (Label.inboxID, false)
        case .trash:
            (labelID, add) = (Label.trashID, true)
        case .markRead(let messageIDs):
            (labelID, add, visibleMessageIDs) = (Label.unreadID, false, messageIDs)
        case .markUnread:
            (labelID, add) = (Label.unreadID, true)
        case .label(let id, let addsLabel):
            guard !id.isEmpty, id != Label.localSnoozedID, !Label.isSystemID(id) else { return [] }
            (labelID, add) = (id, addsLabel)
        }
        let bulkActionID = UUID().uuidString
        return try writer.write { db in
            try threadIDs.sorted().compactMap { threadID in
                try queueLabelEdit(threadID: threadID, accountID: accountID, labelID: labelID, add: add,
                                   visibleMessageIDs: visibleMessageIDs, bulkActionID: bulkActionID, db)
            }
        }
    }

    private func queueLabelEdit(threadID: String, accountID: String, labelID: String, add: Bool, visibleMessageIDs: Set<String>? = nil) throws -> String? {
        try writer.write { db in
            try queueLabelEdit(threadID: threadID, accountID: accountID, labelID: labelID, add: add, visibleMessageIDs: visibleMessageIDs, bulkActionID: nil, db)
        }
    }

    private func queueLabelEdit(
        threadID: String, accountID: String, labelID: String, add: Bool, visibleMessageIDs: Set<String>? = nil, bulkActionID: String?, _ db: Database
    ) throws -> String? {
        // Manual label actions can outlive the label list they were opened with.
        if try Label.fetchOne(db, key: labelID)?.isManagedSnoozed == true { return nil }
        var targets = try String.fetchAll(db, sql: """
            SELECT m.id FROM \(Schema.Table.message) m
            WHERE m.threadId = ? AND \(ThreadSummary.shownMessageCondition(alias: "m"))
              AND EXISTS (
                SELECT 1 FROM \(Schema.Table.messageLabel) ml WHERE ml.labelId = ? AND ml.messageId = m.id
              ) != ?
            ORDER BY m.internalDate, m.id
            """, arguments: StatementArguments([threadID]) + StatementArguments(ThreadSummary.hiddenLabelIDs)
                + [labelID, add])
        // Keep the shown targets when an inbox swipe finishes after its summary has changed.
        if let visibleMessageIDs { targets = targets.filter { visibleMessageIDs.contains($0) } }
        guard !targets.isEmpty else { return nil }

        if labelID == Label.inboxID, add {
            let archived = try Set(String.fetchAll(db, sql: """
                SELECT json_each.value FROM \(Schema.Table.outbox), json_each(messageIds)
                WHERE accountId = ? AND threadId = ? AND kind IN ('archive', 'deliveredArchive', 'retiredArchive')
                  AND triageLabel = ? AND triageAdd = 0
                """, arguments: [accountID, threadID, labelID]))
            let restoring = targets.filter { archived.contains($0) }
            // Undo an outstanding archive on its original targets. Other messages, such as sent
            // replies that never carried INBOX, keep their labels.
            if !restoring.isEmpty { targets = restoring }
        }

        let cancelled = try cancelInverseEdits(
            targets, accountID: accountID, threadID: threadID, labelID: labelID, add: add, db)
        let pending = targets.filter { !cancelled.contains($0) }
        let id: String? = pending.isEmpty ? nil : UUID().uuidString
        if let id {
            // Trash targets are all the shown messages, ordered by date.
            let trashSnapshotDate: Int64?
            if labelID == Label.trashID, let newest = targets.last {
                trashSnapshotDate = try Int64.fetchOne(db, sql: """
                    SELECT internalDate FROM \(Schema.Table.message) WHERE id = ?
                    """, arguments: [newest])
            } else {
                trashSnapshotDate = nil
            }
            try db.execute(sql: """
                INSERT INTO \(Schema.Table.outbox)
                    (id, accountId, kind, threadId, messageIds, triageLabel, triageAdd, trashSnapshotDate, bulkActionID)
                VALUES (?, ?, 'archive', ?, ?, ?, ?, ?, ?)
                """, arguments: [id, accountID, threadID, try Self.encodeTargets(pending), labelID, add, trashSnapshotDate, bulkActionID])
        }
        for messageID in targets {
            try editLabel(labelID, messageID: messageID, add: add, db)
        }
        try ThreadSummary.refresh(threadID, db)
        mailWrites.withLock { $0 += 1 }
        return id
    }

    /// Changes the inbox and the local snooze schedule in one transaction, before either network call.
    public func queueSnooze(threadID: String, accountID: String, returnAt: Date?) throws -> String? {
        guard !isUnavailableFallback else { throw CocoaError(.fileWriteUnknown) }
        return try writer.write { db in
            let current = try Row.fetchOne(db, sql: """
                SELECT returnAt FROM \(Schema.Table.snooze) WHERE accountId = ? AND threadId = ?
                """, arguments: [accountID, threadID])
            let seconds = returnAt.map { floor($0.timeIntervalSince1970) }
            let previous: Double? = current?["returnAt"]
            if current != nil, previous == seconds { return nil }
            if returnAt == nil, current == nil { return nil }

            let targets = try String.fetchAll(db, sql: """
                SELECT m.id FROM \(Schema.Table.message) m
                WHERE m.threadId = ? AND \(ThreadSummary.shownMessageCondition(alias: "m"))
                ORDER BY m.internalDate, m.id
                """, arguments: StatementArguments([threadID]) + StatementArguments(ThreadSummary.hiddenLabelIDs))
            if targets.isEmpty, current == nil { return nil }

            // A later snooze intent supersedes undelivered snooze edits. The Gmail worker keeps its
            // mutation lane while an earlier request is in flight, so the new edit always follows it.
            try db.execute(sql: """
                DELETE FROM \(Schema.Table.outbox)
                WHERE accountId = ? AND threadId = ? AND snoozeEdit = 1
                """, arguments: [accountID, threadID])
            let id = UUID().uuidString
            try db.execute(sql: """
                INSERT INTO \(Schema.Table.outbox)
                    (id, accountId, kind, threadId, messageIds, triageLabel, triageAdd, snoozeEdit)
                VALUES (?, ?, 'archive', ?, ?, ?, ?, 1)
                """, arguments: [id, accountID, threadID, try Self.encodeTargets(targets), Label.inboxID, returnAt == nil])
            try db.execute(sql: """
                INSERT INTO \(Schema.Table.snooze) (threadId, accountId, editId, returnAt)
                VALUES (?, ?, ?, ?)
                ON CONFLICT(accountId, threadId) DO UPDATE SET editId = excluded.editId, returnAt = excluded.returnAt,
                    gmailDelivered = 0, serviceDelivered = 0, refreshOwed = 0, keepAfterRefresh = 0,
                    attempts = 0, retryAt = NULL
                """, arguments: [threadID, accountID, id, seconds])
            let snoozedID = try storedSnoozedID(db)
            for messageID in targets {
                try editLabel(Label.inboxID, messageID: messageID, add: returnAt == nil, db)
                try setSnoozedMembership(messageID: messageID, labelID: snoozedID, snoozed: returnAt != nil, db)
            }
            try ThreadSummary.refresh(threadID, db)
            mailWrites.withLock { $0 += 1 }
            return id
        }
    }

    public struct SnoozedConversation: Identifiable, Sendable {
        public let id: String
        public let subject: String?
        public let returnAt: Date
    }

    public static func snoozedConversations(
        accountID: String
    ) -> ValueObservation<ValueReducers.Fetch<[SnoozedConversation]>> {
        ValueObservation.tracking { db in
            try Row.fetchAll(db, sql: """
                SELECT s.threadId, t.subject, s.returnAt
                FROM \(Schema.Table.snooze) s
                LEFT JOIN \(Schema.Table.thread) t ON t.id = s.threadId AND t.messageCount > 0
                WHERE s.accountId = ? AND s.returnAt IS NOT NULL
                ORDER BY s.returnAt, s.threadId
                """, arguments: [accountID]).map { row in
                SnoozedConversation(id: row["threadId"], subject: row["subject"],
                                    returnAt: Date(timeIntervalSince1970: row["returnAt"]))
            }
        }
    }

    public static func snoozeReturnTime(threadID: String, accountID: String) -> ValueObservation<ValueReducers.Fetch<Date?>> {
        ValueObservation.tracking { db in
            try Double.fetchOne(db, sql: """
                SELECT returnAt FROM \(Schema.Table.snooze)
                WHERE threadId = ? AND accountId = ? AND returnAt IS NOT NULL
                """, arguments: [threadID, accountID]).map(Date.init(timeIntervalSince1970:))
        }
    }

    /// Merges one complete service response. The service worker serializes reads with its own sends. Locally
    /// pending edits and cancellations still waiting for Gmail reconciliation take precedence over that response.
    public func reconcileSnoozeSchedules(
        accountID: String, returnTimes: [String: Date], cancellingThreadIDs: Set<String>?
    ) throws {
        try writer.write { db in
            let existing = try Row.fetchAll(db, sql: """
                SELECT s.threadId, s.editId, s.returnAt,
                    s.serviceDelivered AS acknowledged,
                    EXISTS (SELECT 1 FROM \(Schema.Table.outbox) o WHERE o.id = s.editId) AS hasOverlay
                FROM \(Schema.Table.snooze) s WHERE s.accountId = ?
                """, arguments: [accountID])
            var unseen = returnTimes
            for row in existing {
                let threadID: String = row["threadId"]
                let remote = unseen.removeValue(forKey: threadID)
                guard row["acknowledged"] as Bool, let current = row["returnAt"] as Double? else { continue }
                let editID: String = row["editId"]
                if let remote, remote.timeIntervalSince1970 != current {
                    try db.execute(sql: """
                        UPDATE \(Schema.Table.snooze)
                        SET returnAt = ?, refreshOwed = ?, keepAfterRefresh = ?, attempts = 0, retryAt = NULL
                        WHERE editId = ?
                        """, arguments: [remote.timeIntervalSince1970, row["hasOverlay"] as Bool,
                                         row["hasOverlay"] as Bool, editID])
                } else if remote == nil, cancellingThreadIDs?.contains(threadID) == false {
                    // The service has finished an external cancellation or return. Publish the Gmail state
                    // and retire this schedule together, using the same recovery as a local cancellation.
                    try db.execute(sql: """
                        UPDATE \(Schema.Table.snooze) SET refreshOwed = 1, keepAfterRefresh = 0, attempts = 0, retryAt = NULL
                        WHERE editId = ?
                        """, arguments: [editID])
                }
            }
            for (threadID, returnAt) in unseen {
                try db.execute(sql: """
                    INSERT INTO \(Schema.Table.snooze)
                        (threadId, accountId, editId, returnAt, gmailDelivered, serviceDelivered)
                    VALUES (?, ?, ?, ?, 1, 1)
                    """, arguments: [threadID, accountID, UUID().uuidString, returnAt.timeIntervalSince1970])
            }
        }
    }

    /// Eligible schedules have reached Gmail, so an overdue service return can't race a late Gmail snooze.
    public func snoozeServiceIntents(accountID: String) throws -> [SnoozeIntent] {
        try reader.read { db in
            try Row.fetchAll(db, sql: """
                SELECT editId, threadId, returnAt, serviceDelivered, refreshOwed, attempts, retryAt,
                    EXISTS (SELECT 1 FROM \(Schema.Table.outbox) o WHERE o.id = s.editId) AS needsScheduleRefresh
                FROM \(Schema.Table.snooze) s
                WHERE accountId = ? AND gmailDelivered = 1
                ORDER BY retryAt, returnAt, threadId
                """, arguments: [accountID]).map { row in
                SnoozeIntent(id: row["editId"], threadID: row["threadId"],
                             returnAt: (row["returnAt"] as Double?).map(Date.init(timeIntervalSince1970:)),
                             serviceDelivered: row["serviceDelivered"], refreshOwed: row["refreshOwed"],
                             needsScheduleRefresh: row["needsScheduleRefresh"], attempts: row["attempts"],
                             retryAt: (row["retryAt"] as Double?).map(Date.init(timeIntervalSince1970:)))
            }
        }
    }

    public func recordSnoozeServiceDelivery(_ intent: SnoozeIntent, accountID: String, refreshOwed: Bool) throws {
        try writer.write { db in
            try db.execute(sql: """
                UPDATE \(Schema.Table.snooze)
                SET serviceDelivered = 1, refreshOwed = ?, attempts = 0, retryAt = NULL
                WHERE editId = ? AND accountId = ?
                """, arguments: [refreshOwed, intent.id, accountID])
        }
    }

    /// Publishes the returned thread and retires its durable refresh in the same transaction.
    public func reconcileSnoozeReturn(
        _ intent: SnoozeIntent, accountID: String, with batch: SyncBatch, ifNothingWrittenSince mark: WriteMark
    ) throws -> Bool {
        try writer.write { db in
            guard mailWrites.withLock({ $0 }) == mark.count else { return false }
            guard let keep = try Bool.fetchOne(db, sql: """
                SELECT keepAfterRefresh FROM \(Schema.Table.snooze)
                WHERE editId = ? AND accountId = ? AND refreshOwed = 1
                """, arguments: [intent.id, accountID]) else { return true }
            if keep {
                try db.execute(sql: """
                    UPDATE \(Schema.Table.snooze)
                    SET refreshOwed = 0, keepAfterRefresh = 0, attempts = 0, retryAt = NULL WHERE editId = ?
                    """, arguments: [intent.id])
            } else {
                try db.execute(sql: "DELETE FROM \(Schema.Table.snooze) WHERE editId = ?", arguments: [intent.id])
            }
            try requeueTriageAfterSnooze(id: intent.id, accountID: accountID, threadID: intent.threadID, db)
            // The return supersedes the delivered Gmail snooze even if its earlier verification failed.
            try db.execute(sql: """
                DELETE FROM \(Schema.Table.outbox)
                WHERE accountId = ? AND threadId = ? AND kind IN ('deliveredArchive', 'retiredArchive')
                    AND sequence <= (SELECT sequence FROM \(Schema.Table.outbox) WHERE id = ?)
                """, arguments: [accountID, intent.threadID, intent.id])
            try write(batch, db)
            return true
        }
    }

    public func recordSnoozeServiceRetry(_ intent: SnoozeIntent, accountID: String, retryAt: Date) throws {
        try writer.write { db in
            try db.execute(sql: """
                UPDATE \(Schema.Table.snooze) SET attempts = attempts + 1, retryAt = ?
                WHERE editId = ? AND accountId = ?
                """, arguments: [retryAt.timeIntervalSince1970, intent.id, accountID])
        }
    }

    /// Cancel only the overlapping messages of an inverse that has never been claimed. Claimed edits may
    /// already have reached Gmail even if no reply reached the app, so their inverse needs its own delivery.
    private func cancelInverseEdits(
        _ targets: [String], accountID: String, threadID: String, labelID: String, add: Bool, _ db: Database
    ) throws -> Set<String> {
        let rows = try Row.fetchAll(db, sql: """
            SELECT id, messageIds, triageAdd, triageStarted, snoozeEdit FROM \(Schema.Table.outbox)
            WHERE threadId = ? AND accountId = ? AND triageLabel = ? AND kind = 'archive'
            ORDER BY sequence DESC
            """, arguments: [threadID, accountID, labelID])
        var unmatched = Set(targets)
        var cancelled = Set<String>()
        for row in rows {
            let ids = try Self.decodeTargets(row)
            let overlap = unmatched.intersection(ids)
            guard !overlap.isEmpty else { continue }
            unmatched.subtract(overlap)
            let started: Bool = row["triageStarted"] || row["snoozeEdit"]
            let previousAdd: Bool = row["triageAdd"]
            guard !started, add != previousAdd else { continue }

            let remaining = ids.filter { !overlap.contains($0) }
            let id: String = row["id"]
            if remaining.isEmpty {
                try db.execute(sql: "DELETE FROM \(Schema.Table.outbox) WHERE id = ?", arguments: [id])
            } else {
                try db.execute(sql: "UPDATE \(Schema.Table.outbox) SET messageIds = ? WHERE id = ?",
                               arguments: [try Self.encodeTargets(remaining), id])
            }
            cancelled.formUnion(overlap)
        }
        return cancelled
    }

    private static func encodeTargets(_ ids: [String]) throws -> String {
        String(decoding: try JSONEncoder().encode(ids), as: UTF8.self)
    }

    private static func decodeTargets(_ row: Row) throws -> [String] {
        let ids: String = row["messageIds"]
        return try JSONDecoder().decode([String].self, from: Data(ids.utf8))
    }

    private static func queuedArchive(_ row: Row) throws -> QueuedArchive {
        QueuedArchive(id: row["id"], threadID: row["threadId"], messageIDs: try decodeTargets(row),
                      labelID: row["triageLabel"], addsLabel: row["triageAdd"],
                      trashSnapshotDate: row["trashSnapshotDate"], bulkActionID: row["bulkActionID"],
                      attempts: row["archiveAttempts"],
                      retryAt: (row["archiveRetryAt"] as Double?).map(Date.init(timeIntervalSince1970:)),
                      isParked: row["archiveParked"], isSnooze: row["snoozeEdit"])
    }

    /// The current account's pending mailbox edits in enqueue order, oldest first.
    public func pendingArchives(accountID: String) throws -> [QueuedArchive] {
        try reader.read { db in
            try Row.fetchAll(db, sql: """
                SELECT id, threadId, messageIds, triageLabel, triageAdd, trashSnapshotDate,
                       bulkActionID, archiveAttempts, archiveRetryAt, archiveParked, snoozeEdit
                FROM \(Schema.Table.outbox)
                WHERE accountId = ? AND kind = 'archive' ORDER BY sequence
                """, arguments: [accountID]).map(Self.queuedArchive)
        }
    }

    /// Freezes the targets for dispatch. An inverse may have removed or trimmed a row since the replay snapshot.
    public func claimArchives(ids: [String], accountID: String) throws -> [QueuedArchive] {
        try writer.write { db in
            try ids.compactMap { id in
                let row = try Row.fetchOne(db, sql: """
                    UPDATE \(Schema.Table.outbox) SET triageStarted = 1
                    WHERE id = ? AND accountId = ? AND kind = 'archive'
                    RETURNING id, threadId, messageIds, triageLabel, triageAdd, trashSnapshotDate,
                              bulkActionID, archiveAttempts, archiveRetryAt, archiveParked, snoozeEdit
                    """, arguments: [id, accountID])
                return try row.map(Self.queuedArchive)
            }
        }
    }

    /// Records the disposition of a failed attempt without changing its optimistic inbox overlay.
    public func recordArchiveFailure(
        ids: [String], accountID: String, retryAt: Date?
    ) throws {
        try writer.write { db in
            for id in ids {
                try db.execute(sql: """
                    UPDATE \(Schema.Table.outbox)
                    SET archiveAttempts = archiveAttempts + 1, archiveRetryAt = ?, archiveParked = ?
                    WHERE id = ? AND accountId = ? AND kind = 'archive'
                    """, arguments: [retryAt?.timeIntervalSince1970, retryAt == nil, id, accountID])
            }
        }
    }

    public static func parkedArchiveCount(accountID: String) -> ValueObservation<ValueReducers.Fetch<Int>> {
        ValueObservation.tracking { db in
            try Int.fetchOne(db, sql: """
                SELECT COUNT(*) FROM \(Schema.Table.outbox)
                WHERE accountId = ? AND kind = 'archive' AND archiveParked = 1
                """, arguments: [accountID]) ?? 0
        }
    }

    /// Retry is explicit because automatic replay stops after a permanent refusal.
    public func retryParkedArchives(accountID: String) throws {
        try writer.write { db in
            try db.execute(sql: """
                UPDATE \(Schema.Table.outbox)
                SET archiveAttempts = 0, archiveRetryAt = NULL, archiveParked = 0
                WHERE accountId = ? AND kind = 'archive' AND archiveParked = 1
                """, arguments: [accountID])
        }
    }

    /// Retire an intent with no surviving targets. A fresh reconciliation publishes the surviving mail.
    public func retireArchive(id: String, accountID: String) throws {
        try writer.write { db in
            try db.execute(sql: """
                UPDATE \(Schema.Table.outbox) SET kind = 'retiredArchive'
                WHERE id = ? AND accountId = ? AND kind = 'archive'
                """, arguments: [id, accountID])
        }
    }

    /// Records Gmail's acceptance before verification. The overlay still guards against stale sync writes.
    public func markArchivesDelivered(ids: [String], accountID: String, snoozedLabel: Label? = nil) throws {
        try writer.write { db in
            if let snoozedLabel {
                try snoozedLabel.upsert(db)
                try reapplySnoozedMemberships(db)
                mailWrites.withLock { $0 += 1 }
            }
            for id in ids {
                try db.execute(sql: """
                    UPDATE \(Schema.Table.outbox) SET kind = 'deliveredArchive'
                    WHERE id = ? AND accountId = ? AND kind = 'archive'
                    """, arguments: [id, accountID])
                try db.execute(sql: """
                    UPDATE \(Schema.Table.snooze) SET gmailDelivered = 1
                    WHERE editId = ? AND accountId = ?
                    """, arguments: [id, accountID])
            }
        }
    }

    /// The scheduler can overwrite Inbox membership after an overlapping Gmail edit succeeded.
    /// Requeue the original targets in order while retiring the snooze overlay in the same transaction.
    private func requeueTriageAfterSnooze(id: String, accountID: String, threadID: String, _ db: Database) throws {
        try db.execute(sql: """
            UPDATE \(Schema.Table.outbox)
            SET kind = 'archive'
            WHERE accountId = ? AND threadId = ? AND kind = 'deliveredArchive'
              AND triageLabel IN (?, ?)
              AND sequence > (SELECT sequence FROM \(Schema.Table.outbox) WHERE id = ?)
            """, arguments: [accountID, threadID, Label.inboxID, Label.trashID, id])
    }

    /// Delivered or retired archives that need a fresh read after any overlapping snooze work.
    public func archivesAwaitingReconciliation() throws -> [(id: String, accountID: String, threadID: String)] {
        try reader.read { db in
            try Row.fetchAll(db, sql: """
                SELECT o.id, o.accountId, o.threadId FROM \(Schema.Table.outbox) o
                WHERE o.kind IN ('deliveredArchive', 'retiredArchive')
                  AND NOT EXISTS (
                    SELECT 1 FROM \(Schema.Table.snooze) s
                    JOIN \(Schema.Table.outbox) snooze ON snooze.id = s.editId
                    WHERE s.accountId = o.accountId AND s.threadId = o.threadId
                      AND snooze.kind != 'retiredArchive' AND snooze.sequence <= o.sequence
                  )
                ORDER BY o.sequence
                """).map { ($0["id"], $0["accountId"], $0["threadId"]) }
        }
    }

    /// Removes the delivered overlay and publishes the fresh thread in the same transaction.
    /// Returns true when the archive is settled or already gone, and false if the read must be retried.
    public func reconcileArchive(
        id: String, accountID: String, with batch: SyncBatch, ifNothingWrittenSince mark: WriteMark
    ) throws -> Bool {
        try writer.write { db in
            guard mailWrites.withLock({ $0 }) == mark.count else { return false }
            guard let delivery = try Row.fetchOne(db, sql: """
                SELECT threadId, sequence, snoozeEdit FROM \(Schema.Table.outbox)
                WHERE id = ? AND accountId = ? AND kind IN ('deliveredArchive', 'retiredArchive')
                """, arguments: [id, accountID]) else { return true }
            let threadID: String = delivery["threadId"]
            let sequence: Int64 = delivery["sequence"]
            if delivery["snoozeEdit"] == true {
                try requeueTriageAfterSnooze(id: id, accountID: accountID, threadID: threadID, db)
            }
            // The mutation lane dispatches this thread in sequence. A read started after this delivery
            // covers earlier accepted edits too, including any whose separate verification failed.
            try db.execute(sql: """
                DELETE FROM \(Schema.Table.outbox)
                WHERE accountId = ? AND threadId = ? AND sequence <= ? AND kind IN ('deliveredArchive', 'retiredArchive')
                """, arguments: [accountID, threadID, sequence])
            try write(batch, db)
            return true
        }
    }

    /// Identifies the current lifetime of this store's outgoing mail. Sign-out invalidates it before a
    /// prepared send can write into a cleared store.
    public func outgoingSessionMark() -> Int { outgoingSession.withLock { $0 } }

    /// Stores the immutable RFC 5322 message, with any attachment bytes, in the same transaction as its identity.
    /// A manual retry can replace a snapshot only after the previous attempt was durably marked refused.
    public func insertOutgoingSend(
        draftID: UUID, messageID: String, threadID: String?, mime: Data, session: Int,
        fromAddress: String? = nil
    ) throws -> Bool {
        try writer.write { db in
            guard outgoingSession.withLock({ $0 }) == session else { return false }
            try db.execute(sql: """
                INSERT INTO \(Schema.Table.outgoingSend) (draftId, messageId, threadId, mime, fromAddress)
                VALUES (?, ?, ?, ?, ?)
                ON CONFLICT (draftId) DO UPDATE SET
                    messageId = excluded.messageId, threadId = excluded.threadId, mime = excluded.mime,
                    fromAddress = excluded.fromAddress, outcome = 0
                WHERE outcome = 1
                """, arguments: [draftID.uuidString, messageID, threadID, mime, fromAddress])
            return db.changesCount == 1
        }
    }

    /// Removes an outgoing snapshot when the user explicitly discards its draft.
    public func deleteOutgoingSend(draftID: UUID) throws {
        try writer.write { db in
            try db.execute(sql: "DELETE FROM \(Schema.Table.outgoingSend) WHERE draftId = ?",
                           arguments: [draftID.uuidString])
        }
    }

    public enum OutgoingOutcome: Int, Sendable {
        case pending = 0
        case refused = 1
        case delivered = 2
        case queued = 3
        case replayRefused = 4
        case deliveredFromAnother = 5
    }

    public struct OutgoingSend: Sendable {
        public let draftID: UUID
        public let messageID: String
        public let threadID: String?
        public let fromAddress: String?
        public let outcome: OutgoingOutcome
        public let rateLimitCount: Int
        public let retryAt: Date?
        fileprivate let queueRevision: Int
    }

    /// A finite replay pass keeps metadata in memory and loads each message's MIME only when claiming its send.
    public func outgoingSends(session: Int) throws -> [OutgoingSend] {
        try reader.read { db in
            guard outgoingSessionMark() == session else { return [] }
            return try Row.fetchAll(db, sql: """
                SELECT draftId, messageId, threadId, fromAddress, outcome, rateLimitCount, retryAt, queueRevision
                FROM \(Schema.Table.outgoingSend)
                WHERE outcome IN (0, 3) ORDER BY sequence
                """).compactMap { row in
                    guard let id = UUID(uuidString: row["draftId"]),
                          let outcome = OutgoingOutcome(rawValue: row["outcome"]) else { return nil }
                    return OutgoingSend(draftID: id, messageID: row["messageId"], threadID: row["threadId"],
                                        fromAddress: row["fromAddress"], outcome: outcome,
                                        rateLimitCount: row["rateLimitCount"],
                                        retryAt: (row["retryAt"] as Double?).map(Date.init(timeIntervalSince1970:)),
                                        queueRevision: row["queueRevision"])
                }
        }
    }

    /// Once claimed, even a crash before the request is indistinguishable from a lost receipt. Only a proved
    /// pre-dispatch failure can put these bytes back in the queue.
    public func claimOutgoingSend(_ outgoing: OutgoingSend, session: Int) async throws -> Data? {
        try await writer.write { db in
            guard outgoingSessionMark() == session else { return nil }
            try db.execute(sql: """
                UPDATE \(Schema.Table.outgoingSend) SET outcome = 0, queueRevision = queueRevision + 1
                WHERE draftId = ? AND outcome = 3 AND queueRevision = ?
                """, arguments: [outgoing.draftID.uuidString, outgoing.queueRevision])
            guard db.changesCount == 1 else { return nil }
            return try Data.fetchOne(db, sql: "SELECT mime FROM \(Schema.Table.outgoingSend) WHERE draftId = ?",
                                     arguments: [outgoing.draftID.uuidString])
        }
    }

    /// Commits the outcome and releases the bytes when the draft or Gmail has the message.
    /// Only a definitive refusal returned to Compose lets it replace the snapshot.
    public func settleOutgoingSend(
        draftID: UUID, outcome: OutgoingOutcome, session: Int, rateLimitedUntil: Date? = nil
    ) async throws {
        let release = outcome == .refused || outcome == .delivered || outcome == .deliveredFromAnother
        let mime = release ? "X''" : "mime"
        let retryAt = rateLimitedUntil?.timeIntervalSince1970
        let count = retryAt == nil ? 0 : 1
        do {
            try await writer.write { db in
                guard outgoingSessionMark() == session else { return }
                try db.execute(sql: """
                    UPDATE \(Schema.Table.outgoingSend)
                    SET outcome = ?, mime = \(mime), rateLimitCount = rateLimitCount + ?, retryAt = ?
                    WHERE draftId = ? AND outcome = 0
                    """, arguments: [outcome.rawValue, count, retryAt, draftID.uuidString])
            }
        } catch {
            // Keep the same result and MIME retention if the pending row has to be replaced.
            try await writer.write { db in
                guard outgoingSession.withLock({ $0 }) == session else { return }
                try db.execute(sql: """
                    INSERT OR REPLACE INTO \(Schema.Table.outgoingSend)
                        (sequence, draftId, messageId, threadId, mime, outcome, fromAddress,
                         queueRevision, rateLimitCount, retryAt)
                    SELECT sequence, draftId, messageId, threadId, \(mime), ?, fromAddress,
                           queueRevision, rateLimitCount + ?, ?
                    FROM \(Schema.Table.outgoingSend) WHERE draftId = ? AND outcome = 0
                    """, arguments: [outcome.rawValue, count, retryAt, draftID.uuidString])
            }
        }
    }

    public static let outgoingActivity = ValueObservation.tracking { db in
        try Int.fetchAll(db, sql: """
            SELECT DISTINCT outcome FROM \(Schema.Table.outgoingSend) WHERE outcome IN (0, 3, 4, 5)
            """).compactMap(OutgoingOutcome.init(rawValue:))
    }

    /// The durable state of this draft’s send, or nil if it has no snapshot.
    public func outgoingOutcome(draftID: UUID) throws -> OutgoingOutcome? {
        try reader.read { db in
            try Int.fetchOne(db, sql: "SELECT outcome FROM \(Schema.Table.outgoingSend) WHERE draftId = ?",
                             arguments: [draftID.uuidString]).flatMap(OutgoingOutcome.init(rawValue:))
        }
    }

    /// Releases settled records after their draft is gone. Keep the current draft's result for crash recovery.
    public func removeSettledOutgoingSends(keeping draftID: UUID?) throws {
        try writer.write { db in
            try db.execute(sql: """
                DELETE FROM \(Schema.Table.outgoingSend) WHERE outcome IN (1, 2) AND draftId IS NOT ?
                """, arguments: [draftID?.uuidString])
        }
    }

    /// The messages thread `threadID` shows that were stored before the app read Gmail's DMARC result, each with its
    /// sender, oldest first.
    public func messagesWithoutVerdict(inThread threadID: String) throws -> [(id: String, from: EmailAddress)] {
        try reader.read { db in
            try Row.fetchAll(db, sql: """
                SELECT m.id, m.fromName, m.fromAddress FROM \(Schema.Table.message) m
                WHERE m.threadId = ? AND m.dmarcVerdict IS NULL AND \(ThreadSummary.shownMessageCondition(alias: "m"))
                ORDER BY m.internalDate, m.id
                """, arguments: StatementArguments([threadID]) + StatementArguments(ThreadSummary.hiddenLabelIDs))
                .map { ($0["id"], EmailAddress(name: $0["fromName"], address: $0["fromAddress"])) }
        }
    }

    /// The messages inbox threads show that were stored before the app read Gmail's DMARC result, newest first, at
    /// most `limit`, from the one after `last` on (decision 0132). Through GRDB's async `read`, so call it at
    /// `.userInitiated` (decision 0065).
    public func inboxMessagesWithoutVerdict(
        after last: MessageWithoutVerdict?, limit: Int
    ) async throws -> [MessageWithoutVerdict] {
        try await reader.read { db in
            try Row.fetchAll(db, sql: """
                SELECT m.id, m.fromName, m.fromAddress, m.internalDate FROM \(Schema.Table.thread) t
                JOIN \(Schema.Table.message) m ON m.threadId = t.id
                WHERE t.isInInbox = 1 AND m.dmarcVerdict IS NULL AND (m.internalDate, m.id) < (?, ?)
                  AND \(ThreadSummary.shownMessageCondition(alias: "m"))
                ORDER BY m.internalDate DESC, m.id DESC LIMIT ?
                """, arguments: [last?.internalDate ?? .max, last?.id ?? ""]
                    + StatementArguments(ThreadSummary.hiddenLabelIDs) + [limit])
                .map { row in
                    MessageWithoutVerdict(
                        id: row["id"], from: EmailAddress(name: row["fromName"], address: row["fromAddress"]),
                        internalDate: row["internalDate"])
                }
        }
    }

    /// Stores what Gmail's header said about message `messageID`, for mail stored before the app read it. Does nothing
    /// when the message is gone or a sync has stored its verdict meanwhile.
    public func storeVerdict(_ verdict: DMARCVerdict, messageID: String) throws {
        try storeVerdicts([messageID: verdict])
    }

    /// Stores each message's verdict as `storeVerdict` does, in one transaction.
    public func storeVerdicts(_ verdicts: [String: DMARCVerdict]) throws {
        guard !verdicts.isEmpty else { return }
        try writer.write { db in
            for (messageID, verdict) in verdicts {
                try db.execute(sql: """
                    UPDATE \(Schema.Table.message) SET dmarcVerdict = ? WHERE id = ? AND dmarcVerdict IS NULL
                    """, arguments: [verdict.rawValue, messageID])
            }
        }
    }

    /// The senders whose company may be looked up though no mail was opened (decision 0157): of each inbox thread, newest
    /// first, the sender its avatar stands for (decision 0098), if Gmail found a DMARC pass for that message and the
    /// account didn't send it. Each domain comes once, with its newest message. Empty until the account's own addresses
    /// are stored, since its own mail can't be told from others' before that.
    ///
    /// Through GRDB's async `read`, so call it at `.userInitiated` (decision 0065).
    public func verifiedInboxSenders() async throws -> [VerifiedInboxSender] {
        try await reader.read { db in
            guard try !Self.fetchSendableAddresses(db).isEmpty else { return [] }
            var domains = Set<String>()
            return try Row.fetchAll(db, sql: InboxThread.inboxSendersSQL, arguments: [DMARCVerdict.pass.rawValue])
                .compactMap { row in
                    guard let domain = EmailAddress(address: row["fromAddress"]).domain,
                          domains.insert(domain).inserted else { return nil }
                    return VerifiedInboxSender(messageID: row["id"], domain: domain)
                }
        }
    }

    /// Those of `mainDomains` that `claimInboxLookup` or `claimLargerIcon` may allow a lookup of at `date`, in the order given.
    /// This claims nothing: the claims decide as each is asked. Call it as `verifiedInboxSenders` is.
    public func unsettledMainDomains(_ mainDomains: [String], forLogos: Bool, at date: Date) async throws -> [String] {
        guard !isUnavailableFallback else { return [] }
        return try await reader.read { db in
            try mainDomains.filter {
                try Self.dueInboxLookup(db, of: $0, forLogos: forLogos, at: date) != nil
                    || Self.mayHaveLargerIcon(db, $0, at: date)
            }
        }
    }

    /// How many lookups for mail in the inbox a main domain's first round has. Each later round is one.
    private static let inboxLookupLimit = 3

    /// How long after the last of them a new round begins, for a main domain without a picture (decision 0174).
    private static let inboxRoundInterval: TimeInterval = 30 * 24 * 60 * 60

    /// A lookup of a main domain for mail in the inbox that may be made now.
    private struct DueInboxLookup {
        /// What `inboxLookup.tries` is with it. A later round takes all of them at once.
        let tries: Int
        /// It also asks again for each "none" from this time or before.
        let asksAgainUpTo: Date
    }

    /// The one place that says whether `mainDomain` is due a lookup at `date` for mail in the inbox (decision 0174 has the
    /// table of its states). When the last one was and how many there were is in `inboxLookup`, which an open never writes.
    private static func dueInboxLookup(
        _ db: Database, of mainDomain: String, forLogos: Bool, at date: Date
    ) throws -> DueInboxLookup? {
        let state = try db.cachedStatement(sql: """
            SELECT inbox.askedAt AS lookedUpAt, inbox.tries, logo.askedAt AS logoAskedAt, logo.hasLogo, logo.askedAgainAt,
              icon.askedAt AS iconAskedAt, icon.result AS icon, page.askedAt AS pageAskedAt, page.result AS page
            FROM (SELECT ? AS domain) main
            LEFT JOIN \(Schema.Table.inboxLookup) inbox ON inbox.domain = main.domain
            LEFT JOIN \(Schema.Table.companyLogo) logo ON logo.domain = main.domain
            LEFT JOIN \(Schema.Table.iconHost) icon ON icon.host = main.domain
            LEFT JOIN \(Schema.Table.homePage) page ON page.domain = main.domain
            """)
        guard let row = try Row.fetchOne(state, arguments: [mainDomain]) else { return nil }
        let dayBefore = date.addingTimeInterval(-iconRetryInterval)
        let lookedUpAt = (row["lookedUpAt"] as Int64?).map(Date.init(millisecondsSince1970:)), tries = row["tries"] as Int? ?? 0
        let hasLogo: Bool? = row["hasLogo"], logoAskedAt: Int64? = row["logoAskedAt"]
        let icon = (row["icon"] as String?).flatMap(DomainIconResult.init)
        let page = (row["page"] as String?).flatMap(DomainIconResult.init)

        if let lookedUpAt, lookedUpAt > dayBefore { return nil }
        // A company with a picture isn't asked again. An icon from a version that looked for no logos leaves that to ask once.
        guard hasLogo != true, icon != .icon || forLogos && logoAskedAt == nil else { return nil }
        // A later round asks for all of it, but for what an open asked within the day.
        if let lookedUpAt, lookedUpAt <= date.addingTimeInterval(-inboxRoundInterval) {
            return DueInboxLookup(tries: inboxLookupLimit, asksAgainUpTo: dayBefore)
        }
        guard tries < inboxLookupLimit else { return nil }
        // The first round asks for what has no answer, or only one that was as old as a round when it began.
        let old = (lookedUpAt ?? date).addingTimeInterval(-inboxRoundInterval)
        func isToAsk(_ askedAt: Int64?, isAnswered: Bool) -> Bool {
            askedAt.map { $0 <= (isAnswered ? old : dayBefore).millisecondsSince1970 } ?? true
        }
        let logoAskedAgainAt: Int64? = row["askedAgainAt"]
        guard forLogos && isToAsk(logoAskedAgainAt ?? logoAskedAt, isAnswered: hasLogo != nil && logoAskedAgainAt == nil)
                || icon != .icon && isToAsk(row["iconAskedAt"], isAnswered: icon == .noIcon)
                // With no icon at the usual paths, its home page is the last to ask (decision 0161).
                || icon == .noIcon && isToAsk(row["pageAskedAt"], isAnswered: page == .noIcon)
        else { return nil }
        return DueInboxLookup(tries: tries + 1, asksAgainUpTo: old)
    }

    /// Whether `mainDomain` may be looked up at `date` for `messageID`, mail from it in the inbox, with nothing opened
    /// (decision 0157), for its icon or, with `forLogos`, its logo. If so, notes it, and returns the time up to which the
    /// lookup asks again for a "none", to give each claim of the lookup. Nil when it isn't due (`dueInboxLookup`), or
    /// `verifiedInboxSenders` wouldn't give that message now: after sign-out, an archive or a newer message in its thread, and
    /// in the memory store that stands in for one that couldn't be opened.
    public func claimInboxLookup(
        _ mainDomain: String, forInboxMessage messageID: String, forLogos: Bool, at date: Date
    ) throws -> Date? {
        guard !isUnavailableFallback else { return nil }
        return try writer.write { db in
            guard let due = try Self.dueInboxLookup(db, of: mainDomain, forLogos: forLogos, at: date) else { return nil }
            try db.execute(sql: """
                INSERT OR REPLACE INTO \(Schema.Table.inboxLookup) (domain, askedAt, tries)
                SELECT ?, ?, ? WHERE EXISTS (\(InboxThread.inboxSenderSQL))
                """, arguments: [
                    mainDomain, date.millisecondsSince1970, due.tries, messageID, DMARCVerdict.pass.rawValue,
                ])
            return db.changesCount == 1 ? due.asksAgainUpTo : nil
        }
    }

    /// Whether a lookup of `mainDomain` claimed for `messageID` may still make a request: the message still counts as it did
    /// for the claim, or mail from the company has been opened, which allows more.
    public func mayGoOnAsking(_ mainDomain: String, forInboxMessage messageID: String) throws -> Bool {
        try reader.read { db in
            try Bool.fetchOne(
                db, sql: "SELECT EXISTS (\(Self.inboxLookupReasonSQL))",
                arguments: Self.inboxLookupReason(mainDomain, messageID))
        } == true
    }

    private static let inboxLookupReasonSQL = """
        \(InboxThread.inboxSenderSQL)
        UNION ALL
        SELECT 1 FROM \(Schema.Table.openedDomain) WHERE domain = ? OR substr(domain, -length(?) - 1) = '.' || ?
        """

    private static func inboxLookupReason(_ mainDomain: String, _ messageID: String) -> StatementArguments {
        [messageID, DMARCVerdict.pass.rawValue, mainDomain, mainDomain, mainDomain]
    }

    /// Records, as opened on `date`, the From domain of each of `messageIDs` that its thread shows, that Gmail found
    /// a DMARC pass for, that the account didn't send, and whose domain `isShared` doesn't call a shared mailbox's
    /// (decision 0099). A domain keeps the date it was first opened. Call it only when the user has opened the
    /// messages. It reads them in the transaction that writes, so an open that finishes after sign-out has erased the
    /// store records nothing.
    ///
    /// The account sent a message that has the `SENT` label or is from an address it may send from, as
    /// `RecipientIndex` decides it.
    ///
    /// Returns the domains that count, whether or not an earlier open had recorded them.
    @discardableResult
    public func recordOpenedDomains(
        messageIDs: [String], at date: Date, isShared: (String) -> Bool
    ) throws -> Set<String> {
        try writer.write { db in
            let senders = try String.fetchAll(db, sql: """
                SELECT m.fromAddress FROM \(Schema.Table.message) m
                WHERE m.id IN (\(placeholders(messageIDs.count))) AND m.dmarcVerdict = ?
                  AND NOT EXISTS (SELECT 1 FROM \(Schema.Table.messageLabel) sent
                                  WHERE sent.messageId = m.id AND sent.labelId = ?)
                  AND \(ThreadSummary.shownMessageCondition(alias: "m"))
                """, arguments: StatementArguments(messageIDs)
                    + StatementArguments([DMARCVerdict.pass.rawValue, Label.sentID])
                    + StatementArguments(ThreadSummary.hiddenLabelIDs))
            let own = Set(try Self.fetchSendableAddresses(db).map { $0.address.lowercased() })
            var domains = Set<String>()
            for sender in senders where !own.contains(sender.lowercased()) {
                guard let domain = EmailAddress(address: sender).domain, !isShared(domain) else { continue }
                try db.execute(sql: """
                    INSERT INTO \(Schema.Table.openedDomain) (domain, openedAt) VALUES (?, ?) ON CONFLICT DO NOTHING
                    """, arguments: [domain, date.millisecondsSince1970])
                domains.insert(domain)
            }
            return domains
        }
    }

    /// Forgets each opened domain that `isShared` now names, and what the walk from it found, so it shows no icon
    /// (decision 0124). Writes only when there is one.
    public func forgetOpenedDomains(where isShared: (String) -> Bool) throws {
        let shared = try reader.read { db in
            try String.fetchAll(db, sql: "SELECT domain FROM \(Schema.Table.openedDomain)")
        }.filter(isShared)
        guard !shared.isEmpty else { return }
        try writer.write { db in
            for domain in shared {
                try db.execute(sql: "DELETE FROM \(Schema.Table.openedDomain) WHERE domain = ?", arguments: [domain])
            }
        }
    }

    /// The least time between two requests to one host for its icon, and between two walks for one domain, when the
    /// first got no answer (decisions 0106 and 0109).
    private static let iconRetryInterval: TimeInterval = 24 * 60 * 60

    /// Whether a walk for the opened `domain` may look for its icon at `date`. If so, notes it, so no other open
    /// starts one too, and none does within a day. Once `recordIconResult` keeps what a walk found, none ever does.
    /// False for a domain not recorded as opened, as every one is after sign-out, and in the memory store that stands
    /// in for one that couldn't be opened, since that forgets the answer at the next launch.
    public func claimIconRequest(domain: String, at date: Date) throws -> Bool {
        guard !isUnavailableFallback else { return false }
        return try writer.write { db in
            try db.execute(sql: """
                UPDATE \(Schema.Table.openedDomain) SET iconAskedAt = ?
                WHERE domain = ? AND iconResult IS NULL AND (iconAskedAt IS NULL OR iconAskedAt <= ?)
                """, arguments: [
                    date.millisecondsSince1970, domain,
                    date.addingTimeInterval(-Self.iconRetryInterval).millisecondsSince1970,
                ])
            return db.changesCount == 1
        }
    }

    /// Whether the walk from `domain` claimed at `date` may ask `host` for its icon. If so, notes that it is being
    /// asked, so no other walk asks it too, and none does within a day of a request that got no answer.
    public func claimIconHost(_ host: String, forWalkFrom domain: String, claimedAt date: Date) throws -> IconHostClaim {
        try claimIconHost(
            host, at: date, askingAgainUpTo: nil,
            whereExists: "SELECT 1 FROM \(Schema.Table.openedDomain) WHERE domain = ? AND iconAskedAt = ?",
            [domain, date.millisecondsSince1970])
    }

    /// The same for the main domain of the sender of `messageID`, in a lookup that `claimInboxLookup` allowed (decision
    /// 0157) and gave `time`, up to which it asks again for a "none". Refused unless `mayGoOnAsking`, and in the memory store
    /// that stands in for one that couldn't be opened.
    public func claimIconHost(
        _ host: String, forInboxMessage messageID: String, at date: Date, askingAgainUpTo time: Date
    ) throws -> IconHostClaim {
        guard !isUnavailableFallback else { return .refused }
        return try claimIconHost(
            host, at: date, askingAgainUpTo: time, whereExists: Self.inboxLookupReasonSQL,
            Self.inboxLookupReason(host, messageID))
    }

    /// Claims `host` if it may be asked and the query `reason`, which stands for what led to it, finds a row.
    private func claimIconHost(
        _ host: String, at date: Date, askingAgainUpTo time: Date?, whereExists reason: String, _ arguments: StatementArguments
    ) throws -> IconHostClaim {
        try writer.write { db in
            try Self.claim(
                db, table: Schema.Table.iconHost, key: "host", host, at: date,
                askingAgainUpTo: time, whereExists: reason, arguments)
        }
    }

    /// Claims `host` in `table`, `iconHost` or `homePage`, whose `key` column has the host's name.
    private static func claim(
        _ db: Database, table: String, key: String, _ host: String, at date: Date, askingAgainUpTo time: Date?,
        whereExists reason: String, _ arguments: StatementArguments
    ) throws -> IconHostClaim {
        let asked = try Row.fetchOne(
            db, sql: "SELECT askedAt, result FROM \(table) WHERE \(key) = ?", arguments: [host])
        if let asked {
            let result = (asked["result"] as String?).flatMap(DomainIconResult.init), askedAt: Int64 = asked["askedAt"]
            if let result, result != .notFound {
                guard result == .noIcon, let time, askedAt <= time.millisecondsSince1970 else { return .answered(result) }
                return try mayAsk(db, reason, arguments)
                    ? .claimedAgain(noneFrom: Date(millisecondsSince1970: askedAt)) : .refused
            }
            let dayBefore = date.addingTimeInterval(-iconRetryInterval).millisecondsSince1970
            if askedAt > dayBefore { return result == .notFound ? .notFound : .refused }
        }
        try db.execute(sql: """
            INSERT INTO \(table) (\(key), askedAt) SELECT ?, ? WHERE EXISTS (\(reason))
            ON CONFLICT (\(key)) DO UPDATE SET askedAt = excluded.askedAt, result = NULL
            """, arguments: [host, date.millisecondsSince1970] + arguments)
        return db.changesCount == 1 ? .claimed : .refused
    }

    /// Whether the query `reason`, which stands for what led to a request, finds a row. All that the claim of a kept "none"
    /// checks: its row stays as it is until there is a new answer, and `inboxLookup` has when it was asked for.
    private static func mayAsk(_ db: Database, _ reason: String, _ arguments: StatementArguments) throws -> Bool {
        try Bool.fetchOne(db, sql: "SELECT EXISTS (\(reason))", arguments: arguments) == true
    }

    /// Keeps what `host` answered to the request claimed at `claimedAt`, for every domain at or below it. After
    /// `.claimedAgain`, `noneFrom` is the claim's, and the answer takes the place of that "none". Does nothing when the row
    /// isn't that claim's any more, as after sign-out.
    public func recordIconAnswer(
        _ result: DomainIconResult, host: String, claimedAt: Date, noneFrom: Date? = nil
    ) throws {
        try writer.write { db in
            try db.execute(sql: """
                UPDATE \(Schema.Table.iconHost) SET result = ?, askedAt = ? WHERE host = ? AND askedAt = ?
                """, arguments: [
                    result.rawValue, claimedAt.millisecondsSince1970, host, (noneFrom ?? claimedAt).millisecondsSince1970,
                ])
        }
    }

    /// Keeps that `host`, which DNS didn't find for the request claimed at `claimedAt`, doesn't exist: it has no icon, and no
    /// home page to ask for one. Does nothing when that claim is gone.
    public func recordMissingHost(_ host: String, claimedAt: Date) throws {
        try writer.write { db in
            try db.execute(sql: """
                UPDATE \(Schema.Table.iconHost) SET result = ? WHERE host = ? AND askedAt = ?
                """, arguments: [DomainIconResult.noIcon.rawValue, host, claimedAt.millisecondsSince1970])
            guard db.changesCount == 1 else { return }
            try db.execute(sql: """
                INSERT OR REPLACE INTO \(Schema.Table.homePage) (domain, askedAt, result) VALUES (?, ?, ?)
                """, arguments: [host, claimedAt.millisecondsSince1970, DomainIconResult.noIcon.rawValue])
        }
    }

    /// Whether the home page of `mainDomain` may be asked at `date` for the icon it names, for mail from the opened `domain`
    /// at or below it (decision 0161). If so, notes it, so nothing else asks too, and nothing does within a day of a request
    /// that got no answer. Answered if the main domain has an icon, which its page may have just given another lookup. Nil while
    /// it isn't known whether it has one at the usual paths. While the logo isn't known, ask `homePageWaitsForLogo` first.
    public func claimHomePage(
        of mainDomain: String, forMailFrom domain: String, at date: Date
    ) throws -> IconHostClaim? {
        try claimHomePage(
            of: mainDomain, at: date, askingAgainUpTo: nil,
            whereExists: "SELECT 1 FROM \(Schema.Table.openedDomain) WHERE domain = ?", [domain])
    }

    /// The same for the main domain of the sender of `messageID`, with nothing opened, on the terms of
    /// `claimIconHost(_:forInboxMessage:at:askingAgainUpTo:)`.
    public func claimHomePage(
        of mainDomain: String, forInboxMessage messageID: String, at date: Date, askingAgainUpTo time: Date
    ) throws -> IconHostClaim? {
        try claimHomePage(
            of: mainDomain, at: date, askingAgainUpTo: time, whereExists: Self.inboxLookupReasonSQL,
            Self.inboxLookupReason(mainDomain, messageID))
    }

    private func claimHomePage(
        of mainDomain: String, at date: Date, askingAgainUpTo time: Date?, whereExists reason: String,
        _ arguments: StatementArguments
    ) throws -> IconHostClaim? {
        guard !isUnavailableFallback else { return .refused }
        return try writer.write { db in
            let icon = try String.fetchOne(
                db, sql: "SELECT result FROM \(Schema.Table.iconHost) WHERE host = ?", arguments: [mainDomain])
            if icon == DomainIconResult.icon.rawValue { return .answered(.icon) }
            guard icon == DomainIconResult.noIcon.rawValue else { return nil }
            return try Self.claim(
                db, table: Schema.Table.homePage, key: "domain", mainDomain, at: date,
                askingAgainUpTo: time, whereExists: reason, arguments)
        }
    }

    /// Whether the home page of `mainDomain`, not asked with success yet, waits for a logo that isn't known: the page is only
    /// for a company that publishes none. Once requests for the logo got no answer on three days, the page waits no more, so
    /// that a name DNS always fails for doesn't hide the icon (decision 0161).
    public func homePageWaitsForLogo(mainDomain: String) throws -> Bool {
        try reader.read { db in
            try Bool.fetchOne(db, sql: """
                SELECT EXISTS (SELECT 1 FROM \(Schema.Table.iconHost) WHERE host = :domain AND result = :noIcon)
                  AND NOT EXISTS (SELECT 1 FROM \(Schema.Table.homePage) WHERE domain = :domain AND result IN (:icon, :noIcon))
                  AND NOT EXISTS (
                    SELECT 1 FROM \(Schema.Table.companyLogo)
                    WHERE domain = :domain AND CASE WHEN hasLogo IS NULL THEN daysWithoutAnswer >= :days ELSE hasLogo = 0 END)
                """, arguments: [
                    "domain": mainDomain, "icon": DomainIconResult.icon.rawValue, "noIcon": DomainIconResult.noIcon.rawValue,
                    "days": Self.failedDaysLimit,
                ])
        } == true
    }

    /// Keeps what the home page of `mainDomain` gave to the request claimed at `claimedAt`. An icon is then the main domain's,
    /// as one at the usual paths is. Does nothing when that claim is gone, as it is after sign-out. `noneFrom` is as in
    /// `recordIconAnswer`. With `mayBeLarger`, the icon is a small one, and a larger one got no answer: this was the first of the
    /// `largerIconLimit` lookups for it. As many of the others as the round had days before wait for later rounds.
    public func recordHomePageAnswer(
        _ result: DomainIconResult, mainDomain: String, claimedAt: Date, noneFrom: Date? = nil, mayBeLarger: Bool = false
    ) throws {
        try writer.write { db in
            let daysBefore = try Int.fetchOne(
                db, sql: "SELECT tries - (askedAt = ?) FROM \(Schema.Table.inboxLookup) WHERE domain = ?",
                arguments: [claimedAt.millisecondsSince1970, mainDomain]) ?? 0
            try db.execute(sql: """
                UPDATE \(Schema.Table.homePage)
                SET result = ?, askedAt = ?, largerIconTries = ?, largerIconTriesLater = ?, largerIconAskedAt = ?
                WHERE domain = ? AND askedAt = ?
                """, arguments: [
                    result.rawValue, claimedAt.millisecondsSince1970, mayBeLarger ? Self.largerIconLimit - 1 : 0,
                    min(daysBefore, Self.largerIconLimit - 1),
                    mayBeLarger ? claimedAt.millisecondsSince1970 : nil, mainDomain,
                    (noneFrom ?? claimedAt).millisecondsSince1970,
                ])
            guard db.changesCount == 1, result == .icon else { return }
            try db.execute(
                sql: "UPDATE \(Schema.Table.iconHost) SET result = ? WHERE host = ?", arguments: [result.rawValue, mainDomain])
        }
    }

    /// How many lookups may ask for a larger icon than the one kept, the one that kept it included if it asked too. The
    /// migration gives as many to the icons kept before it.
    private static let largerIconLimit = 3

    /// Whether the icon kept of `mainDomain` may come larger from its home page (decision 0179), as one that an earlier version
    /// took from there, and shows: a logo would come first. Not within a day of the last lookup for it, nor within 30 days if the
    /// company has had the three days of its first round.
    private static func mayHaveLargerIcon(_ db: Database, _ mainDomain: String, at date: Date) throws -> Bool {
        let statement = try db.cachedStatement(sql: """
            SELECT EXISTS (
                SELECT 1 FROM \(Schema.Table.homePage)
                WHERE domain = ? AND largerIconTries > 0
                  AND ifnull(largerIconAskedAt, 0) <= iif(largerIconTries > largerIconTriesLater, ?, ?))
              AND NOT EXISTS (SELECT 1 FROM \(Schema.Table.companyLogo) WHERE domain = ? AND hasLogo)
            """)
        let times = [iconRetryInterval, inboxRoundInterval].map { date.addingTimeInterval(-$0).millisecondsSince1970 }
        return try Bool.fetchOne(statement, arguments: [mainDomain, times[0], times[1], mainDomain]) == true
    }

    /// Whether the home page of `mainDomain` may be asked again at `date`, for mail from the opened `domain` at or below it, for
    /// a larger icon than the one kept (decision 0179). If so, uses one of its tries: `endLargerIconLookup` takes the rest,
    /// unless the lookup got no answer.
    public func claimLargerIcon(of mainDomain: String, forMailFrom domain: String, at date: Date) throws -> Bool {
        try claimLargerIcon(
            of: mainDomain, at: date, whereExists: "SELECT 1 FROM \(Schema.Table.openedDomain) WHERE domain = ?", [domain])
    }

    /// The same for the main domain of the sender of `messageID`, with nothing opened, while `mayGoOnAsking`.
    public func claimLargerIcon(of mainDomain: String, forInboxMessage messageID: String, at date: Date) throws -> Bool {
        try claimLargerIcon(
            of: mainDomain, at: date, whereExists: Self.inboxLookupReasonSQL, Self.inboxLookupReason(mainDomain, messageID))
    }

    private func claimLargerIcon(
        of mainDomain: String, at date: Date, whereExists reason: String, _ arguments: StatementArguments
    ) throws -> Bool {
        // Read first: most companies have none to look for, and each lookup and walk asks this.
        guard !isUnavailableFallback, try reader.read({ try Self.mayHaveLargerIcon($0, mainDomain, at: date) })
        else { return false }
        return try writer.write { db in
            guard try Self.mayHaveLargerIcon(db, mainDomain, at: date) else { return false }
            try db.execute(sql: """
                UPDATE \(Schema.Table.homePage) SET largerIconTries = largerIconTries - 1, largerIconAskedAt = ?
                WHERE domain = ? AND EXISTS (\(reason))
                """, arguments: [date.millisecondsSince1970, mainDomain] + arguments)
            return db.changesCount == 1
        }
    }

    /// The lookup that `claimLargerIcon` allowed for `mainDomain` is over, whatever it found: there is no other.
    public func endLargerIconLookup(of mainDomain: String) throws {
        try writer.write { db in
            try db.execute(
                sql: "UPDATE \(Schema.Table.homePage) SET largerIconTries = 0 WHERE domain = ?", arguments: [mainDomain])
        }
    }

    /// Notes that the home page of `mainDomain` came, to the request claimed at `claimedAt`, but an icon it names couldn't be
    /// fetched and none gave a picture. Returns whether that has now been so on three days, which needn't follow each other:
    /// the page then counts as naming no icon (decision 0161). Claims are a day apart. Call it once for a claim. Does nothing
    /// when that claim is gone.
    public func recordNamedIconFailure(mainDomain: String, claimedAt: Date) throws -> Bool {
        try writer.write { db in
            let days = try Int.fetchOne(db, sql: """
                UPDATE \(Schema.Table.homePage) SET daysWithoutIcon = daysWithoutIcon + 1
                WHERE domain = ? AND askedAt = ? AND result IS NULL RETURNING daysWithoutIcon
                """, arguments: [mainDomain, claimedAt.millisecondsSince1970])
            return days.map { $0 >= Self.failedDaysLimit } ?? false
        }
    }

    /// Keeps what the walk from `domain` claimed at `claimedAt` found: with an icon, the `host` that gave it, or the
    /// domain's own if none is named. Does nothing when that claim is gone, as it is after sign-out, even if the next
    /// account has opened mail from the same domain.
    public func recordIconResult(
        _ result: DomainIconResult, domain: String, host: String? = nil, claimedAt: Date
    ) throws {
        try writer.write { db in
            try db.execute(sql: """
                UPDATE \(Schema.Table.openedDomain) SET iconResult = ?, iconHost = ? WHERE domain = ? AND iconAskedAt = ?
                """, arguments: [
                    result.rawValue, result == .icon ? host ?? domain : nil, domain, claimedAt.millisecondsSince1970,
                ])
        }
    }

    /// The host the walk for `domain` ended at, whose icon stands for it. Nil if there is none, or not yet.
    public func iconHost(for domain: String) throws -> String? {
        try reader.read { db in
            try String.fetchOne(
                db, sql: "SELECT iconHost FROM \(Schema.Table.openedDomain) WHERE domain = ?", arguments: [domain])
        }
    }

    /// Whether `host` answered with an icon, for whichever domain it was asked.
    public func hasIcon(host: String) throws -> Bool {
        try reader.read { db in
            try String.fetchOne(
                db, sql: "SELECT result FROM \(Schema.Table.iconHost) WHERE host = ?", arguments: [host])
        } == DomainIconResult.icon.rawValue
    }

    /// Whether `mainDomain` may be asked at `date` for the logo it publishes, for mail from the opened `domain` at or
    /// below it (decision 0135). If so, notes it, so nothing else asks too, and nothing does within a day of a request
    /// that got no answer, also where "none" is kept from before it (decision 0174). Refused in the memory store that stands
    /// in for one that couldn't be opened, as in `claimIconRequest`.
    public func claimLogo(mainDomain: String, forMailFrom domain: String, at date: Date) throws -> LogoClaim {
        try claimLogo(
            mainDomain, at: date, askingAgainUpTo: nil,
            whereExists: "SELECT 1 FROM \(Schema.Table.openedDomain) WHERE domain = ?", [domain])
    }

    /// The same for the main domain of the sender of `messageID`, with nothing opened, on the terms of
    /// `claimIconHost(_:forInboxMessage:at:askingAgainUpTo:)`.
    public func claimLogo(
        mainDomain: String, forInboxMessage messageID: String, at date: Date, askingAgainUpTo time: Date
    ) throws -> LogoClaim {
        try claimLogo(
            mainDomain, at: date, askingAgainUpTo: time, whereExists: Self.inboxLookupReasonSQL,
            Self.inboxLookupReason(mainDomain, messageID))
    }

    private func claimLogo(
        _ mainDomain: String, at date: Date, askingAgainUpTo time: Date?, whereExists reason: String,
        _ arguments: StatementArguments
    ) throws -> LogoClaim {
        guard !isUnavailableFallback else { return .refused }
        return try writer.write { db in
            let asked = try Row.fetchOne(
                db, sql: "SELECT askedAt, hasLogo, askedAgainAt FROM \(Schema.Table.companyLogo) WHERE domain = ?",
                arguments: [mainDomain])
            let dayBefore = date.addingTimeInterval(-Self.iconRetryInterval).millisecondsSince1970
            if let asked {
                let askedAt: Int64 = asked["askedAt"]
                if let hasLogo = asked["hasLogo"] as Bool? {
                    let isDue = (asked["askedAgainAt"] as Int64?).map { $0 <= dayBefore }
                        ?? time.map { askedAt <= $0.millisecondsSince1970 } ?? false
                    guard !hasLogo, isDue else { return .answered(hasLogo: hasLogo) }
                    try db.execute(
                        sql: "UPDATE \(Schema.Table.companyLogo) SET askedAgainAt = ? WHERE domain = ? AND EXISTS (\(reason))",
                        arguments: [date.millisecondsSince1970, mainDomain] + arguments)
                    return db.changesCount == 1 ? .claimedAgain(noneFrom: Date(millisecondsSince1970: askedAt)) : .refused
                }
                if askedAt > dayBefore { return .refused }
            }
            try db.execute(sql: """
                INSERT INTO \(Schema.Table.companyLogo) (domain, askedAt) SELECT ?, ? WHERE EXISTS (\(reason))
                ON CONFLICT (domain) DO UPDATE SET askedAt = excluded.askedAt
                """, arguments: [mainDomain, date.millisecondsSince1970] + arguments)
            return db.changesCount == 1 ? .claimed : .refused
        }
    }

    /// Keeps whether `mainDomain` has a logo the app can show, from the request claimed at `claimedAt`. Does nothing when
    /// that claim is gone, as it is after sign-out. `noneFrom` is as in `recordIconAnswer`.
    public func recordLogoAnswer(hasLogo: Bool, mainDomain: String, claimedAt: Date, noneFrom: Date? = nil) throws {
        try writer.write { db in
            try db.execute(sql: """
                UPDATE \(Schema.Table.companyLogo) SET hasLogo = ?, askedAt = ?, askedAgainAt = NULL
                WHERE domain = ? AND askedAt = ?
                """, arguments: [
                    hasLogo, claimedAt.millisecondsSince1970, mainDomain, (noneFrom ?? claimedAt).millisecondsSince1970,
                ])
        }
    }

    /// On how many days "no such record" must be the answer before it is kept as no logo by itself, on how many there must be
    /// no answer before the home page stops waiting for one, and on how many the icon a page names must fail before the page
    /// counts as naming none.
    private static let failedDaysLimit = 3

    /// Notes that DNS said `mainDomain` has no logo record, to the request claimed at `claimedAt`. The third such answer is
    /// kept as no logo (decision 0155). Claims are a day apart, so each is on a day of its own. Call it once for a claim. Does
    /// nothing when that claim is gone, as it is after sign-out.
    public func recordNoLogoRecord(mainDomain: String, claimedAt: Date) throws {
        try writer.write { db in
            try db.execute(sql: """
                UPDATE \(Schema.Table.companyLogo) SET daysWithoutRecord = daysWithoutRecord + 1,
                  hasLogo = CASE WHEN daysWithoutRecord + 1 >= :days THEN 0 ELSE hasLogo END,
                  askedAgainAt = CASE WHEN daysWithoutRecord + 1 < :days THEN askedAgainAt END
                WHERE domain = :domain AND CASE WHEN hasLogo IS NULL THEN askedAt ELSE askedAgainAt END = :claimedAt
                """, arguments: [
                    "days": Self.failedDaysLimit, "domain": mainDomain, "claimedAt": claimedAt.millisecondsSince1970,
                ])
        }
    }

    /// Notes that the request for the logo of `mainDomain` claimed at `claimedAt` got no answer. The logo stays unknown and is
    /// asked for again. As with `recordNoLogoRecord`, call it once for a claim, and it does nothing when that claim is gone.
    public func recordNoLogoAnswer(mainDomain: String, claimedAt: Date) throws {
        try writer.write { db in
            try db.execute(sql: """
                UPDATE \(Schema.Table.companyLogo) SET daysWithoutAnswer = daysWithoutAnswer + 1
                WHERE domain = ? AND askedAt = ? AND hasLogo IS NULL
                """, arguments: [mainDomain, claimedAt.millisecondsSince1970])
        }
    }

    /// Whether `mainDomain` has a logo the app can show, as far as is known.
    public func hasLogo(mainDomain: String) throws -> Bool {
        try reader.read { db in
            try Bool.fetchOne(
                db, sql: "SELECT hasLogo FROM \(Schema.Table.companyLogo) WHERE domain = ?", arguments: [mainDomain])
        } == true
    }

    /// Deletes the account's mail, opened domains, outbox, history id and unfinished full sync progress, as on sign-out.
    /// The next sync is a full one from the start. Safe to run more than once.
    public func eraseAll() throws {
        try writer.write { db in
            defer { mailWrites.withLock { $0 += 1 } }
            outgoingSession.withLock { $0 += 1 }
            // Messages cascade to their labels, body parts and recipient index rows. The ranking goes first, so its
            // triggers have nothing to change per row.
            try RecipientIndex.eraseRanking(db)
            for table in [
                Schema.Table.message, Schema.Table.thread, Schema.Table.label, Schema.Table.syncState,
                Schema.Table.sendAs,
                Schema.Table.finishedSync, Schema.Table.textRedecode, Schema.Table.outbox, Schema.Table.outgoingSend,
                Schema.Table.snooze, Schema.Table.openedDomain, Schema.Table.iconHost,
                Schema.Table.companyLogo, Schema.Table.inboxLookup, Schema.Table.homePage,
            ] {
                try db.execute(sql: "DELETE FROM \(table)")
            }
            try clearFullSyncProgress(db)
        }
    }

    // MARK: Reads

    #if DEBUG
    /// Reads the cached user labels once for sync tests.
    public func userLabels() throws -> [Label] {
        try reader.read(Self.fetchUserLabels)
    }
    #endif

    /// Watches the cached label catalog, including when the first sync populates it.
    public static var userLabelCatalog: ValueObservation<ValueReducers.Fetch<[Label]>> {
        ValueObservation.tracking(fetchUserLabels)
    }

    private static func fetchUserLabels(_ db: Database) throws -> [Label] {
        var labels = try Row.fetchAll(db, sql: """
            SELECT id, name FROM \(Schema.Table.label) WHERE kind = ? ORDER BY name COLLATE NOCASE, id
            """, arguments: [Label.Kind.user.rawValue]).map { Label(id: $0["id"], name: $0["name"], kind: .user) }
        if try Bool.fetchOne(db, sql: """
            SELECT EXISTS (SELECT 1 FROM \(Schema.Table.messageLabel) WHERE labelId = ?)
            """, arguments: [Label.localSnoozedID]) == true {
            labels.append(Label(id: Label.localSnoozedID, name: Label.snoozedName, kind: .user))
        }
        return labels
    }

    /// The Gmail history id the next incremental sync starts from, or nil before the first full sync.
    public func historyID() throws -> String? {
        try reader.read { db in
            try String.fetchOne(db, sql: "SELECT historyId FROM \(Schema.Table.syncState) WHERE id = 1")
        }
    }

    /// Whether a sync has finished: the store holds a history id, or recorded one before migration v3 dropped it. An
    /// empty inbox then means no mail, not mail still to come. Erased with the rest at sign-out.
    public func hasSynced() throws -> Bool {
        try reader.read { db in
            try Bool.fetchOne(db, sql: """
                SELECT EXISTS (SELECT 1 FROM \(Schema.Table.syncState))
                    OR EXISTS (SELECT 1 FROM \(Schema.Table.finishedSync))
                """) ?? false
        }
    }

    /// The unfinished full sync's progress, or nil when no full sync has committed a page it hasn't finished.
    public func fullSyncProgress() throws -> FullSyncProgress? {
        try reader.read { db in
            try Row.fetchOne(
                db, sql: "SELECT startHistoryId, pageToken FROM \(Schema.Table.fullSyncProgress) WHERE id = 1"
            ).map { FullSyncProgress(startHistoryID: $0["startHistoryId"], pageToken: $0["pageToken"]) }
        }
    }

    /// The addresses the user may send from, in Gmail's order: the primary address, and every other address whose
    /// verification status is `accepted`. A pending or unverified alias is never in it. The default address is the
    /// one with `isDefault` set. Reads the store only, so it answers offline.
    public func sendableAddresses() throws -> [SendAsAddress] {
        try reader.read(Self.fetchSendableAddresses)
    }

    /// The ids of the threads in the inbox that the unfinished full sync hasn't listed on any committed page.
    /// With no full sync under way, every inbox thread, whatever listed ids a store written by other code holds.
    public func unlistedInboxThreadIDs() throws -> Set<String> {
        try reader.read { db in
            let underWay = try Bool.fetchOne(
                db, sql: "SELECT EXISTS (SELECT 1 FROM \(Schema.Table.fullSyncProgress))") ?? false
            let sql = underWay
                ? Self.unlistedInboxSQL : "SELECT id FROM \(Schema.Table.thread) WHERE isInInbox = 1"
            return Set(try String.fetchAll(db, sql: sql))
        }
    }

    /// Reads the inbox index, and looks each inbox thread up in the listed ids by their key.
    static let unlistedInboxSQL = """
        SELECT id FROM \(Schema.Table.thread)
        WHERE isInInbox = 1
          AND NOT EXISTS (SELECT 1 FROM \(Schema.Table.fullSyncListedThread) l WHERE l.threadId = \(Schema.Table.thread).id)
        """

    /// The ids of the threads in the inbox.
    public func inboxThreadIDs() throws -> Set<String> {
        try reader.read { db in
            Set(try String.fetchAll(db, sql: "SELECT id FROM \(Schema.Table.thread) WHERE isInInbox = 1"))
        }
    }

    /// For each of `threadIDs` the store has, whether the thread is in the inbox. Threads it lacks are left out.
    public func inboxStates(threadIDs: some Collection<String>) throws -> [String: Bool] {
        guard !threadIDs.isEmpty else { return [:] }
        return try reader.read { db in
            var states: [String: Bool] = [:]
            let rows = try Row.fetchCursor(db, sql: """
                SELECT id, isInInbox FROM \(Schema.Table.thread) WHERE id IN (\(placeholders(threadIDs.count)))
                """, arguments: StatementArguments(Array(threadIDs)))
            while let row = try rows.next() { states[row["id"]] = row["isInInbox"] }
            return states
        }
    }

    /// The stored message ids of each of `threadIDs`, hidden messages included. Threads the store lacks are left out.
    public func messageIDs(inThreads threadIDs: some Collection<String>) throws -> [String: Set<String>] {
        guard !threadIDs.isEmpty else { return [:] }
        return try reader.read { db in
            var ids: [String: Set<String>] = [:]
            let rows = try Row.fetchCursor(db, sql: """
                SELECT id, threadId FROM \(Schema.Table.message) WHERE threadId IN (\(placeholders(threadIDs.count)))
                """, arguments: StatementArguments(Array(threadIDs)))
            while let row = try rows.next() { ids[row["threadId"], default: []].insert(row["id"]) }
            return ids
        }
    }

    /// The stored body part `partID` of message `messageID`, or nil when the store has no such part: the message
    /// is gone, its body isn't fetched, or it has no part by that id.
    public func bodyPart(messageID: String, partID: String) throws -> MessagePart? {
        try reader.read { db in
            try Row.fetchOne(db, sql: """
                SELECT \(Self.bodyPartColumns) FROM \(Schema.Table.messagePart)
                WHERE messageId = ? AND partId = ?
                """, arguments: [messageID, partID])
                .map(MessagePart.init(row:))
        }
    }

    /// The ones of `messageIDs` the store holds.
    public func storedMessageIDs(among messageIDs: some Collection<String>) throws -> Set<String> {
        let ids = Array(messageIDs)
        return try reader.read { db in
            var stored = Set<String>()
            // In chunks, well under SQLite's limit on bound parameters.
            for start in stride(from: 0, to: ids.count, by: 500) {
                let chunk = Array(ids[start..<min(start + 500, ids.count)])
                stored.formUnion(try String.fetchAll(db, sql: """
                    SELECT id FROM \(Schema.Table.message) WHERE id IN (\(placeholders(chunk.count)))
                    """, arguments: StatementArguments(chunk)))
            }
            return stored
        }
    }

    /// The parts that may be inline images of inbox mail, for sync's fetch ahead (PILLAR-140, decision 0071): every
    /// image or named octet-stream part with a Content-ID, of at most `maxSize` bytes, with bytes to fetch
    /// (an attachment id, or bytes Gmail sent inside the message), of a message the thread shows, in a thread in the
    /// inbox. Newest message first. Whether the HTML names the part is the caller's to check
    /// (`InlineImages.shownInline(in:)`). Through GRDB's async `read`, so call it at `.userInitiated` (decision 0065).
    public func inboxInlineImageCandidates(maxSize: Int) async throws -> [PartKey] {
        try await reader.read { db in
            let rows = try Row.fetchCursor(db, sql: """
                SELECT p.messageId, p.partId FROM \(Schema.Table.thread) t
                JOIN \(Schema.Table.message) m ON m.threadId = t.id
                JOIN \(Schema.Table.messagePart) p ON p.messageId = m.id
                WHERE t.isInInbox = 1 AND \(ThreadSummary.shownMessageCondition(alias: "m"))
                  AND p.contentId IS NOT NULL AND p.size <= ?
                  AND (lower(p.mimeType) LIKE 'image/%'
                    OR (lower(p.mimeType) = 'application/octet-stream' AND p.filename IS NOT NULL))
                  AND (p.attachmentId IS NOT NULL OR p.inlineData IS NOT NULL)
                ORDER BY m.internalDate DESC, m.id, p.position
                """, arguments: StatementArguments(ThreadSummary.hiddenLabelIDs) + [maxSize])
            var keys: [PartKey] = []
            while let row = try rows.next() { keys.append(PartKey(messageID: row["messageId"], partID: row["partId"])) }
            return keys
        }
    }

    /// The stored body parts of each of `messageIDs` that has any, in order, in one read through GRDB's async `read`.
    public func bodyParts(messageIDs: [String]) async throws -> [String: [MessagePart]] {
        try await reader.read { db in
            var parts: [String: [MessagePart]] = [:]
            for messageID in messageIDs {
                let messageParts = try Self.fetchBodyParts(messageID, db)
                if !messageParts.isEmpty { parts[messageID] = messageParts }
            }
            return parts
        }
    }

    /// The ones of `messageIDs` whose thread is in the inbox.
    public func inboxMessageIDs(among messageIDs: some Collection<String>) throws -> Set<String> {
        let ids = Array(messageIDs)
        return try reader.read { db in
            var inbox = Set<String>()
            for start in stride(from: 0, to: ids.count, by: 500) {
                let chunk = Array(ids[start..<min(start + 500, ids.count)])
                inbox.formUnion(try String.fetchAll(db, sql: """
                    SELECT m.id FROM \(Schema.Table.message) m
                    JOIN \(Schema.Table.thread) t ON t.id = m.threadId
                    WHERE t.isInInbox = 1 AND m.id IN (\(placeholders(chunk.count)))
                    """, arguments: StatementArguments(chunk)))
            }
            return inbox
        }
    }

    /// The stored body parts of message `messageID`, in order. Empty when the message or its body isn't stored.
    public func bodyParts(messageID: String) throws -> [MessagePart] {
        try reader.read { db in try Self.fetchBodyParts(messageID, db) }
    }

    /// Searches the stored mail for `text` and returns the matching threads as inbox rows, newest message first,
    /// each thread once however many of its messages match, at most `limit` of them. Every word of `text` must
    /// match, each as the start of a word in a message's subject, sender, To or Cc names and addresses, or body,
    /// ignoring case and accents; punctuation and search syntax are never read as syntax (`SearchIndex.matchQuery`).
    /// Text with no word finds nothing. Reads the store only, so it answers offline (FR-30).
    public func search(_ text: String, scope: SearchScope = .inbox, limit: Int = 100) throws -> [InboxThread] {
        try reader.read { db in try SearchIndex.search(text, scope: scope, limit: limit, db) }
    }

    /// The inbox rows of the ones of `threadIDs` the store holds and that show a message, in the order given. A
    /// thread out of the inbox gets its row too, summarised from what the store holds of it.
    public func threadRows(ids threadIDs: [String]) throws -> [InboxThread] {
        guard !threadIDs.isEmpty else { return [] }
        let rows = try reader.read { db in
            try InboxThread.fetchAll(db, sql: """
                SELECT \(InboxThread.columnsSQL(thread: Schema.Table.thread))
                FROM \(Schema.Table.thread) WHERE messageCount > 0 AND id IN (\(placeholders(threadIDs.count)))
                """, arguments: StatementArguments(ThreadSummary.hiddenLabelIDs) + StatementArguments(threadIDs))
        }
        let byID = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return threadIDs.compactMap { byID[$0] }
    }

    /// Messages still masked by a local Trash edit, including one awaiting verification after delivery.
    public func locallyTrashedMessageIDs(inThreads threadIDs: [String]) throws -> Set<String> {
        guard !threadIDs.isEmpty else { return [] }
        return try reader.read { db in
            Set(try String.fetchAll(db, sql: """
                SELECT json_each.value FROM \(Schema.Table.outbox) o JOIN json_each(o.messageIds)
                WHERE o.threadId IN (\(placeholders(threadIDs.count)))
                  AND o.kind IN ('archive', 'deliveredArchive', 'retiredArchive') AND o.triageLabel = ? AND o.triageAdd = 1
                """, arguments: StatementArguments(threadIDs) + [Label.trashID]))
        }
    }

    // MARK: Observations

    /// Whether the inbox includes this thread, including any return after a local mailbox edit.
    public static func inboxMembership(_ threadID: String) -> ValueObservation<ValueReducers.Fetch<Bool>> {
        ValueObservation.tracking { db in
            try Bool.fetchOne(db, sql: "SELECT isInInbox FROM thread WHERE id = ?", arguments: [threadID]) ?? false
        }
    }

    /// The inbox: every thread with a message labelled `INBOX`, newest message first. Start it on `reader`, for
    /// example `MailStore.inbox.values(in: store.reader)`.
    public static var inbox: ValueObservation<ValueReducers.Fetch<[InboxThread]>> {
        ValueObservation.tracking(InboxThread.fetchInbox)
    }

    /// One thread's messages, oldest first, leaving out trashed, spam and draft messages, each with its stored
    /// body parts, for the thread view. Empty when the store has no such thread.
    public static func threadMessages(id threadID: String) -> ValueObservation<ValueReducers.Fetch<[ThreadMessage]>> {
        ValueObservation.tracking { db in
            try fetchThreadMessages(threadID, db).map {
                ThreadMessage(message: $0, bodyParts: try fetchBodyParts($0.id, db))
            }
        }
    }

    /// The addresses the user may send from, as `sendableAddresses()` reads them, again each time a sync replaces
    /// them: the compose screen's From picker (FR-21) fills in when the listing lands after it opened.
    public static var sendableAddressList: ValueObservation<ValueReducers.Fetch<[SendAsAddress]>> {
        ValueObservation.tracking(fetchSendableAddresses)
    }

    // MARK: Helpers

    static func fetchSendableAddresses(_ db: Database) throws -> [SendAsAddress] {
        let addresses = try Row.fetchAll(db, sql: """
            SELECT address, displayName, isPrimary, isDefault, verificationStatus
            FROM \(Schema.Table.sendAs)
            WHERE isPrimary = 1 OR verificationStatus = ?
            ORDER BY position
            """, arguments: [SendAsAddress.acceptedStatus]).map(SendAsAddress.init(row:))
        // Gmail defines an empty custom send-as name as inheriting the primary address's name. Resolve it
        // before building raw MIME rather than relying on provider rewriting. Keep the provider's stored values
        // intact, so a later refresh of the primary name also updates every inheriting alias.
        // https://developers.google.com/workspace/gmail/api/reference/rest/v1/users.settings.sendAs
        guard let primary = addresses.first(where: \.isPrimary), !primary.displayName.isEmpty else {
            return addresses
        }
        return addresses.map { entry in
            var entry = entry
            if !entry.isPrimary && entry.displayName.isEmpty { entry.displayName = primary.displayName }
            return entry
        }
    }

    /// The messages a thread shows, oldest first. Like the thread's inbox row, this leaves out messages labelled
    /// `TRASH`, `SPAM` or `DRAFT` (`ThreadSummary.hiddenLabelIDs` says why).
    static func fetchThreadMessages(_ threadID: String, _ db: Database) throws -> [Message] {
        let hidden = StatementArguments(ThreadSummary.hiddenLabelIDs)
        let records = try MessageRecord.fetchAll(db, sql: """
            SELECT m.* FROM \(Schema.Table.message) m
            WHERE m.threadId = ? AND \(ThreadSummary.shownMessageCondition(alias: "m"))
            ORDER BY m.internalDate, m.id
            """, arguments: StatementArguments([threadID]) + hidden)
        var labels: [String: Set<String>] = [:]
        let labelRows = try Row.fetchCursor(db, sql: """
            SELECT ml.messageId, ml.labelId
            FROM \(Schema.Table.messageLabel) ml JOIN \(Schema.Table.message) m ON m.id = ml.messageId
            WHERE m.threadId = ? AND \(ThreadSummary.shownMessageCondition(alias: "m"))
            """, arguments: StatementArguments([threadID]) + hidden)
        while let row = try labelRows.next() {
            labels[row["messageId"], default: []].insert(row["labelId"])
        }
        return try records.map { try $0.message(labelIDs: labels[$0.id] ?? []) }
    }

    /// The `messagePart` columns `MessagePart.init(row:)` reads.
    static let bodyPartColumns = "partId, mimeType, filename, text, attachmentId, size, contentId, isInline, inlineData"

    static func fetchBodyParts(_ messageID: String, _ db: Database) throws -> [MessagePart] {
        try Row.fetchAll(db, sql: """
            SELECT \(bodyPartColumns) FROM \(Schema.Table.messagePart)
            WHERE messageId = ?
            ORDER BY position
            """, arguments: [messageID])
            .map(MessagePart.init(row:))
    }

    private func threadID(ofMessage messageID: String, _ db: Database) throws -> String? {
        try String.fetchOne(db, sql: "SELECT threadId FROM \(Schema.Table.message) WHERE id = ?", arguments: [messageID])
    }

    private func placeholders(_ count: Int) -> String {
        Array(repeating: "?", count: count).joined(separator: ", ")
    }

    /// Also takes the message off migration v8's list of mail owed a new decoding: its parts are decoded afresh now.
    private func replaceBodyParts(_ parts: [MessagePart], messageID: String, _ db: Database) throws {
        try db.execute(sql: "DELETE FROM \(Schema.Table.messagePart) WHERE messageId = ?", arguments: [messageID])
        try db.execute(sql: "DELETE FROM \(Schema.Table.textRedecode) WHERE messageId = ?", arguments: [messageID])
        for (position, part) in parts.enumerated() {
            try db.execute(sql: """
                INSERT INTO \(Schema.Table.messagePart)
                  (messageId, partId, position, mimeType, filename, text, attachmentId, size, contentId, isInline,
                   inlineData)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, arguments: [
                    messageID, part.partID, position, part.mimeType, part.filename, part.text,
                    part.attachmentID, part.size, part.contentID, part.isInline, part.inlineData,
                ])
        }
    }

    private func applyQueuedLabels(messageID: String, _ db: Database) throws {
        let rows = try Row.fetchAll(db, sql: """
            SELECT o.triageLabel, o.triageAdd, o.snoozeEdit
            FROM \(Schema.Table.message) m JOIN \(Schema.Table.outbox) o ON o.threadId = m.threadId
            JOIN json_each(o.messageIds)
            WHERE m.id = ? AND json_each.value = m.id AND o.kind IN ('archive', 'deliveredArchive', 'retiredArchive')
            ORDER BY o.sequence
            """, arguments: [messageID])
        for row in rows {
            let addsLabel: Bool = row["triageAdd"]
            try editLabel(row["triageLabel"], messageID: messageID, add: addsLabel, db)
            if row["snoozeEdit"] == true {
                try setSnoozedMembership(messageID: messageID, labelID: storedSnoozedID(db), snoozed: !addsLabel, db)
            }
        }
    }

    private func storedSnoozedID(_ db: Database) throws -> String {
        try String.fetchOne(db, sql: """
            SELECT id FROM \(Schema.Table.label) WHERE kind = ? AND name = ? COLLATE NOCASE ORDER BY id LIMIT 1
            """, arguments: [Label.Kind.user.rawValue, Label.snoozedName]) ?? Label.localSnoozedID
    }

    private func setSnoozedMembership(messageID: String, labelID: String, snoozed: Bool, _ db: Database) throws {
        if labelID != Label.localSnoozedID {
            try editLabel(Label.localSnoozedID, messageID: messageID, add: false, db)
        }
        try editLabel(labelID, messageID: messageID, add: snoozed, db)
    }

    /// A label listing can supply the remote ID or omit a label still being created.
    private func reapplySnoozedMemberships(_ db: Database) throws {
        let labelID = try storedSnoozedID(db)
        let edits = try Row.fetchAll(db, sql: """
            SELECT m.id, o.triageAdd, o.snoozeEdit
            FROM \(Schema.Table.outbox) o JOIN json_each(o.messageIds) j JOIN \(Schema.Table.message) m ON m.id = j.value
            WHERE (o.snoozeEdit = 1 OR o.triageLabel = ?)
              AND o.kind IN ('archive', 'deliveredArchive', 'retiredArchive')
            ORDER BY o.sequence
            """, arguments: [labelID])
        for edit in edits {
            let addsLabel: Bool = edit["triageAdd"]
            let isSnooze: Bool = edit["snoozeEdit"]
            try setSnoozedMembership(messageID: edit["id"], labelID: labelID, snoozed: isSnooze ? !addsLabel : addsLabel, db)
        }
    }

    private func insertLabel(_ labelID: String, messageID: String, _ db: Database) throws {
        try db.execute(sql: """
            INSERT INTO \(Schema.Table.messageLabel) (messageId, labelId) VALUES (?, ?)
            ON CONFLICT DO NOTHING
            """, arguments: [messageID, labelID])
    }

    private func editLabel(_ labelID: String, messageID: String, add: Bool, _ db: Database) throws {
        if add {
            try insertLabel(labelID, messageID: messageID, db)
        } else {
            try db.execute(sql: """
                DELETE FROM \(Schema.Table.messageLabel) WHERE messageId = ? AND labelId = ?
                """, arguments: [messageID, labelID])
        }
    }
}
