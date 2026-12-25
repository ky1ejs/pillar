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
        lastMessageDate = Date(millisecondsSince1970: row["lastMessageDate"])
        messageCount = row["messageCount"]
        let ids: String = row["visibleMessageIDs"]
        visibleMessageIDs = try JSONDecoder().decode(Set<String>.self, from: Data(ids.utf8))
        isUnread = row["isUnread"]
    }

    /// Reads the scope in the same database snapshot as the summary. Bind the hidden label IDs.
    static func visibleMessageIDsSQL(thread: String) -> String {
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
        SELECT id, subject, snippet, senderNames, lastMessageDate, messageCount, isUnread,
               \(visibleMessageIDsSQL(thread: "thread"))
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
