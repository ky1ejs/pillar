import Foundation
import GRDB

// Internal row types. Each decodes and encodes its row by hand: the inbox read decodes thousands of rows, and
// Codable's synthesized decoding is several times slower in a debug build.

private let jsonEncoder: JSONEncoder = {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    return encoder
}()

private func encodeAddresses(_ addresses: [EmailAddress]) throws -> String {
    String(decoding: try jsonEncoder.encode(addresses), as: UTF8.self)
}

private func decodeAddresses(_ json: String) throws -> [EmailAddress] {
    try JSONDecoder().decode([EmailAddress].self, from: Data(json.utf8))
}

extension Date {
    var millisecondsSince1970: Int64 { Int64((timeIntervalSince1970 * 1000).rounded()) }
    init(millisecondsSince1970 ms: Int64) { self.init(timeIntervalSince1970: TimeInterval(ms) / 1000) }
}

/// A `message` row. Label ids live in `messageLabel`.
struct MessageRecord: FetchableRecord, PersistableRecord {
    static let databaseTableName = Schema.Table.message

    var id: String
    var threadID: String
    var internalDate: Int64
    var snippet: String
    var subject: String
    var fromName: String
    var fromAddress: String
    var toAddresses: String
    var ccAddresses: String
    var replyToAddresses: String
    var rfc822MessageID: String?
    var inReplyTo: String?
    var references: String?
    /// A `DMARCVerdict`; nil when Gmail's header was never read for the message.
    var dmarcVerdict: String?

    init(_ message: Message) throws {
        id = message.id
        threadID = message.threadID
        internalDate = message.internalDate.millisecondsSince1970
        snippet = message.snippet
        subject = message.headers.subject
        fromName = message.headers.from.name
        fromAddress = message.headers.from.address
        toAddresses = try encodeAddresses(message.headers.to)
        ccAddresses = try encodeAddresses(message.headers.cc)
        replyToAddresses = try encodeAddresses(message.headers.replyTo)
        rfc822MessageID = message.headers.rfc822MessageID
        inReplyTo = message.headers.inReplyTo
        references = message.headers.references
        dmarcVerdict = message.dmarcVerdict.rawValue
    }

    init(row: Row) throws {
        id = row["id"]
        threadID = row["threadId"]
        internalDate = row["internalDate"]
        snippet = row["snippet"]
        subject = row["subject"]
        fromName = row["fromName"]
        fromAddress = row["fromAddress"]
        toAddresses = row["toAddresses"]
        ccAddresses = row["ccAddresses"]
        replyToAddresses = row["replyToAddresses"]
        rfc822MessageID = row["rfc822MessageId"]
        inReplyTo = row["inReplyTo"]
        references = row["referencesHeader"]
        dmarcVerdict = row["dmarcVerdict"]
    }

    func encode(to container: inout PersistenceContainer) throws {
        container["id"] = id
        container["threadId"] = threadID
        container["internalDate"] = internalDate
        container["snippet"] = snippet
        container["subject"] = subject
        container["fromName"] = fromName
        container["fromAddress"] = fromAddress
        container["toAddresses"] = toAddresses
        container["ccAddresses"] = ccAddresses
        container["replyToAddresses"] = replyToAddresses
        container["rfc822MessageId"] = rfc822MessageID
        container["inReplyTo"] = inReplyTo
        container["referencesHeader"] = references
        container["dmarcVerdict"] = dmarcVerdict
    }

    func message(labelIDs: Set<String>) throws -> Message {
        Message(
            id: id,
            threadID: threadID,
            internalDate: Date(millisecondsSince1970: internalDate),
            labelIDs: labelIDs,
            snippet: snippet,
            headers: MessageHeaders(
                subject: subject,
                from: EmailAddress(name: fromName, address: fromAddress),
                to: try decodeAddresses(toAddresses),
                cc: try decodeAddresses(ccAddresses),
                replyTo: try decodeAddresses(replyToAddresses),
                rfc822MessageID: rfc822MessageID,
                inReplyTo: inReplyTo,
                references: references
            ),
            dmarcVerdict: dmarcVerdict.flatMap(DMARCVerdict.init(rawValue:)) ?? .unknown
        )
    }
}

extension InboxThread: FetchableRecord {
    public init(row: Row) throws {
        id = row["id"]
        subject = row["subject"]
        snippet = row["snippet"]
        senderNames = ThreadSummary.splitSenderNames(row["senderNames"])
        (avatarSender, avatarVerdict) = Self.avatarSender(column: row["avatarSender"])
        lastMessageDate = Date(millisecondsSince1970: row["lastMessageDate"])
        messageCount = row["messageCount"]
        let ids: String = row["visibleMessageIDs"]
        visibleMessageIDs = try JSONDecoder().decode(Set<String>.self, from: Data(ids.utf8))
        isUnread = row["isUnread"]
    }

    /// The columns `init(row:)` reads, from the thread table or its alias `thread`. Bind the hidden label IDs.
    static func columnsSQL(thread: String) -> String {
        """
        \(thread).id, \(thread).subject, \(thread).snippet, \(thread).senderNames, \(thread).lastMessageDate,
        \(thread).messageCount, \(thread).isUnread,
        \(visibleMessageIDsSQL(thread: thread)),
        \(avatarSenderSQL(thread: thread))
        """
    }

    /// The thread's avatar sender, as its message's DMARC verdict, the address's bytes in hex and the name, with
    /// `ThreadSummary.separator` between them. The address is in hex because its sender chose every byte of it: one
    /// that held the separator would otherwise be cut there, and the row would show another domain than the one the
    /// verdict is for.
    ///
    /// It is the sender of the newest message the thread shows that the account didn't send, or of the newest it shows
    /// when the account sent them all. Read with the row, so it follows the messages, their labels and the send-as list
    /// with no write of its own (decision 0098). As in decision 0093, the account sent a message that has the `SENT`
    /// label or is from a sendable address (`MailStore.fetchSendableAddresses`'s rule).
    ///
    /// The verdict, address and name come from the row `max` picks, which SQLite defines for a query whose one `min` or
    /// `max` is that one. Its key puts mail from others above the account's own, then orders by date and id as
    /// the summary does. So each thread's messages are read once, by the index on `message(threadId)`, where
    /// `ORDER BY` would sort them for every row. The label ids and the status are this module's constants, so
    /// they are written into the SQL and callers have nothing more to bind.
    private static func avatarSenderSQL(thread: String) -> String {
        """
        (SELECT iif(\(avatarKeySQL) IS NULL,
                '', ifnull(shown.dmarcVerdict, '') || char(31) || hex(shown.fromAddress) || char(31) || shown.fromName)
         \(avatarMessagesSQL(thread: thread))) AS avatarSender
        """
    }

    /// The greatest key of the messages `avatarMessagesSQL` reads: 1 for mail from others or 0 for the account's own, then
    /// the date in 20 digits, then the message's id.
    private static let avatarKeySQL = """
        max(printf('%d%020d%s',
                    NOT EXISTS (SELECT 1 FROM \(Schema.Table.messageLabel) sent
                                WHERE sent.messageId = shown.id AND sent.labelId = '\(Label.sentID)')
                    AND lower(shown.fromAddress) NOT IN (
                      SELECT lower(address) FROM \(Schema.Table.sendAs)
                      WHERE isPrimary = 1 OR verificationStatus = '\(SendAsAddress.acceptedStatus)'),
                    shown.internalDate, shown.id))
        """

    /// The messages a thread's avatar can stand for: those it shows.
    private static func avatarMessagesSQL(thread: String) -> String {
        let hidden = ThreadSummary.hiddenLabelIDs.map { "'\($0)'" }.joined(separator: ", ")
        return """
        FROM \(Schema.Table.message) shown
         WHERE shown.threadId = \(thread).id
           AND NOT EXISTS (SELECT 1 FROM \(Schema.Table.messageLabel) hidden
                           WHERE hidden.messageId = shown.id AND hidden.labelId IN (\(hidden)))
        """
    }

    /// The `id` and `fromAddress` of each inbox thread's avatar message, in the inbox's order, where the account didn't
    /// send it and its verdict is the one bound (`MailStore.verifiedInboxSenders`).
    static let inboxSendersSQL = """
        WITH avatar AS MATERIALIZED (
          SELECT thread.id AS threadId, thread.lastMessageDate AS lastMessageDate,
                 (SELECT \(avatarKeySQL) \(avatarMessagesSQL(thread: "thread"))) AS avatarKey
          FROM thread WHERE thread.isInInbox = 1)
        SELECT m.id, m.fromAddress FROM avatar
        JOIN \(Schema.Table.message) m ON m.id = substr(avatar.avatarKey, 22)
        WHERE substr(avatar.avatarKey, 1, 1) = '1' AND m.dmarcVerdict = ?
        ORDER BY avatar.lastMessageDate DESC, avatar.threadId DESC
        """

    /// Finds a message by its id if `inboxSendersSQL` would give it now, with the verdict bound second, and the account's own
    /// addresses are stored.
    static let inboxSenderSQL = """
        SELECT 1 FROM \(Schema.Table.message) m JOIN thread ON thread.id = m.threadId
        WHERE m.id = ? AND m.dmarcVerdict = ? AND thread.isInInbox = 1
          AND EXISTS (SELECT 1 FROM \(Schema.Table.sendAs)
                      WHERE isPrimary = 1 OR verificationStatus = '\(SendAsAddress.acceptedStatus)')
          AND (SELECT \(avatarKeySQL) \(avatarMessagesSQL(thread: "thread")))
            = printf('1%020d%s', m.internalDate, m.id)
        """

    /// What `avatarSenderSQL` joined: an empty sender and no verdict for a thread that shows no message.
    private static func avatarSender(column: String) -> (sender: EmailAddress, verdict: DMARCVerdict) {
        let parts = column.split(separator: ThreadSummary.separator, maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3 else { return (EmailAddress(address: ""), .unknown) }
        return (EmailAddress(name: String(parts[2]), address: text(hex: parts[1])),
                DMARCVerdict(rawValue: String(parts[0])) ?? .unknown)
    }

    /// The text whose UTF-8 bytes SQLite's `hex` wrote as `hex`.
    private static func text(hex: Substring) -> String {
        func value(_ digit: UInt8) -> UInt8 { digit <= UInt8(ascii: "9") ? digit - 48 : digit - 55 }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(hex.utf8.count / 2)
        var high: UInt8?
        for digit in hex.utf8 {
            if let first = high {
                bytes.append(value(first) << 4 | value(digit))
                high = nil
            } else {
                high = digit
            }
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// Reads the scope in the same database snapshot as the summary. Bind the hidden label IDs.
    private static func visibleMessageIDsSQL(thread: String) -> String {
        """
        (SELECT json_group_array(shown.id) FROM \(Schema.Table.message) shown
         WHERE shown.threadId = \(thread).id AND \(ThreadSummary.shownMessageCondition(alias: "shown"))) AS visibleMessageIDs
        """
    }

    /// The inbox list query: threads with a message labelled `INBOX`, newest message first.
    ///
    /// `isInInbox = 1` is written as a comparison because SQLite only uses an index for one: a bare
    /// `WHERE isInInbox` scans every thread, archived ones too. With the comparison, SQLite walks
    /// `thread_on_isInInbox_lastMessageDate_id` backwards and needs no sort. A test asserts that plan.
    static let inboxSQL = """
        SELECT \(columnsSQL(thread: "thread"))
        FROM thread
        WHERE isInInbox = 1
        ORDER BY lastMessageDate DESC, id DESC
        """

    /// The inbox list. `MailStore.inbox` observes this query.
    static func fetchInbox(_ db: Database) throws -> [InboxThread] {
        try InboxThread.fetchAll(db, sql: inboxSQL, arguments: StatementArguments(ThreadSummary.hiddenLabelIDs))
    }
}

extension Label: FetchableRecord, PersistableRecord {
    public static let databaseTableName = Schema.Table.label

    public init(row: Row) throws {
        id = row["id"]
        name = row["name"]
        let kindValue: String = row["kind"]
        guard let kind = Kind(rawValue: kindValue) else {
            throw DatabaseError(message: "unknown label kind \(kindValue)")
        }
        self.kind = kind
    }

    public func encode(to container: inout PersistenceContainer) {
        container["id"] = id
        container["name"] = name
        container["kind"] = kind.rawValue
    }
}

extension MessagePart {
    init(row: Row) {
        partID = row["partId"]
        mimeType = row["mimeType"]
        filename = row["filename"]
        text = row["text"]
        attachmentID = row["attachmentId"]
        size = row["size"]
        contentID = row["contentId"]
        isInline = row["isInline"]
        inlineData = row["inlineData"]
    }
}

extension SendAsAddress {
    init(row: Row) {
        address = row["address"]
        displayName = row["displayName"]
        isPrimary = row["isPrimary"]
        isDefault = row["isDefault"]
        verificationStatus = row["verificationStatus"]
    }
}
