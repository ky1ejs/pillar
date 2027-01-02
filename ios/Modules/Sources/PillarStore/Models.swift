import Foundation

/// A mail address with an optional display name, as in a `From` or `To` header.
public struct EmailAddress: Sendable, Hashable, Codable {
    public var name: String
    public var address: String

    public init(name: String = "", address: String) {
        self.name = name
        self.address = address
    }

    /// The name to show for this address: the display name, or the address when there is none.
    public var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? address : trimmed
    }

    /// The domain after the address's last `@`, as `normalizedDomain` gives it; nil when there is none.
    public var domain: String? {
        guard let at = address.lastIndex(of: "@") else { return nil }
        let domain = Self.normalizedDomain(String(address[address.index(after: at)...]))
        return domain.isEmpty ? nil : domain
    }

    /// `domain` in lower case with no trailing dot, so two spellings of one domain compare equal.
    public static func normalizedDomain(_ domain: String) -> String {
        var domain = domain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while domain.hasSuffix(".") { domain.removeLast() }
        return domain
    }
}

/// Whether Gmail found that a message really came from the domain of its From address (decision 0099). It only gates
/// the domain icon: it is never shown, and never a reason to warn.
public enum DMARCVerdict: String, Sendable {
    /// Gmail's own header says `dmarc=pass` for the From address's domain.
    case pass
    /// Gmail's own header says anything else.
    case notPass
    /// The message has no such header from Gmail, or was stored before the app read it.
    case unknown
}

/// A stored message whose DMARC verdict was never read, with what reading it needs.
public struct MessageWithoutVerdict: Sendable {
    public let id: String
    public let from: EmailAddress
    /// Milliseconds since 1970: with `id`, the message's place in `MailStore.inboxMessagesWithoutVerdict`.
    let internalDate: Int64
}

/// The domain of a sender whose verified mail is in the inbox, with that message, which lets the company's main domain be
/// looked up before anything is opened (decision 0157). From `MailStore.verifiedInboxSenders`.
public struct VerifiedInboxSender: Sendable, Equatable {
    public let messageID: String
    /// As `EmailAddress.domain` gives it.
    public let domain: String
}

/// What a host answered when asked for its icon (decision 0106), or what the walk for a sender's domain found
/// (decisions 0109 and 0131). Kept until sign-out, so each host is asked once, but for a main domain that gave no picture
/// (decision 0174).
public enum DomainIconResult: String, Sendable {
    case icon
    case noIcon
    /// DNS didn't find the host. No answer: it is asked again after a day.
    case notFound
}

/// Whether a host may be asked for its icon now, from `MailStore.claimIconHost`.
public enum IconHostClaim: Equatable, Sendable {
    /// Yes, and by the caller alone.
    case claimed
    /// The same for one that has answered that it has no icon, at `noneFrom`. That stands until it answers again (decision
    /// 0174).
    case claimedAgain(noneFrom: Date)
    /// It has answered already.
    case answered(DomainIconResult)
    /// No: DNS didn't find it within the last day.
    case notFound
    /// No: it was asked within the last day and gave no answer, or what led to it is gone, as after sign-out: the walk's
    /// own claim, or the verified mail in the inbox.
    case refused
}

/// Whether a main domain may be asked for its published logo now, from `MailStore.claimLogo` (decision 0135).
public enum LogoClaim: Equatable, Sendable {
    /// Yes, and by the caller alone.
    case claimed
    /// The same for one that had no logo, by an answer of `noneFrom`. That stands until there is a new one (decision 0174).
    case claimedAgain(noneFrom: Date)
    /// It has answered already.
    case answered(hasLogo: Bool)
    /// No: it was asked within the last day and gave no answer, or what led to it is gone, as after sign-out: the record
    /// of the opened domain, or the verified mail in the inbox.
    case refused
}

/// The headers of a message the app shows or needs to reply.
public struct MessageHeaders: Sendable, Hashable {
    public var subject: String
    public var from: EmailAddress
    public var to: [EmailAddress]
    public var cc: [EmailAddress]
    public var replyTo: [EmailAddress]
    /// The RFC 822 `Message-ID` header, which a reply puts in its `In-Reply-To` and `References`.
    public var rfc822MessageID: String?
    public var inReplyTo: String?
    public var references: String?

    public init(
        subject: String,
        from: EmailAddress,
        to: [EmailAddress] = [],
        cc: [EmailAddress] = [],
        replyTo: [EmailAddress] = [],
        rfc822MessageID: String? = nil,
        inReplyTo: String? = nil,
        references: String? = nil
    ) {
        self.subject = subject
        self.from = from
        self.to = to
        self.cc = cc
        self.replyTo = replyTo
        self.rfc822MessageID = rfc822MessageID
        self.inReplyTo = inReplyTo
        self.references = references
    }
}

/// One Gmail message: what the sync engine stores and what a thread view reads back.
public struct Message: Sendable, Hashable, Identifiable {
    /// Gmail's message id.
    public var id: String
    /// Gmail's thread id. Messages with the same thread id are one thread (FR-20).
    public var threadID: String
    /// When the message reached the mailbox: Gmail's `internalDate`, or the later time on the message's `Received`
    /// header (decision 0186). Threads and messages are ordered by it.
    public var internalDate: Date
    /// Gmail label ids, system (`INBOX`, `UNREAD`, ...) and user (`Label_...`).
    public var labelIDs: Set<String>
    public var snippet: String
    public var headers: MessageHeaders
    public var dmarcVerdict: DMARCVerdict

    public init(
        id: String,
        threadID: String,
        internalDate: Date,
        labelIDs: Set<String>,
        snippet: String,
        headers: MessageHeaders,
        dmarcVerdict: DMARCVerdict = .unknown
    ) {
        self.id = id
        self.threadID = threadID
        self.internalDate = internalDate
        self.labelIDs = labelIDs
        self.snippet = snippet
        self.headers = headers
        self.dmarcVerdict = dmarcVerdict
    }
}

/// A Gmail label.
public struct Label: Sendable, Hashable, Identifiable {
    public enum Kind: String, Sendable {
        case system
        case user
    }

    /// Gmail's id for the label that puts a message in the inbox.
    public static let inboxID = "INBOX"
    /// Gmail's id for the label that marks a message unread.
    public static let unreadID = "UNREAD"

    /// On-device membership before Gmail supplies an ID for its Snoozed label.
    public static let localSnoozedID = "pillar:local-snoozed"
    public static let snoozedName = "Snoozed"

    /// Snooze manages this label together with Inbox membership and the return time.
    public var isManagedSnoozed: Bool {
        id == Self.localSnoozedID
            || (kind == .user && name.caseInsensitiveCompare(Self.snoozedName) == .orderedSame)
    }
    /// Gmail's ids for trashed, spam and draft messages. A thread's inbox row and its message list leave these
    /// messages out (see `ThreadSummary.hiddenLabelIDs`).
    public static let trashID = "TRASH"
    public static let spamID = "SPAM"
    public static let draftID = "DRAFT"
    /// Gmail's id for the label on mail the account sent.
    static let sentID = "SENT"

    /// Gmail's fixed system label ids, which a mailbox can't delete. With every id that starts with
    /// `categoryPrefix`, these are system labels whether or not a listing names them (see `isSystemID`).
    public static let fixedSystemIDs: Set<String> = [
        inboxID, unreadID, trashID, spamID, draftID, sentID, "STARRED", "IMPORTANT", "CHAT",
    ]
    /// The prefix of Gmail's category labels, such as `CATEGORY_PERSONAL` and `CATEGORY_UPDATES`.
    public static let categoryPrefix = "CATEGORY_"

    /// Whether `id` is one of Gmail's system labels by its id alone: a fixed one or a category.
    public static func isSystemID(_ id: String) -> Bool {
        fixedSystemIDs.contains(id) || id.hasPrefix(categoryPrefix)
    }

    public var id: String
    public var name: String
    public var kind: Kind

    public init(id: String, name: String, kind: Kind) {
        self.id = id
        self.name = name
        self.kind = kind
    }
}

/// One of the account's send-as addresses, as `settings.sendAs.list` returns it (FR-21).
public struct SendAsAddress: Sendable, Hashable, Identifiable {
    /// The `verificationStatus` of an address Gmail has verified for sending.
    public static let acceptedStatus = "accepted"

    public var address: String
    public var displayName: String
    /// The account's own address. Gmail names no verification status for it.
    public var isPrimary: Bool
    /// The address new mail is sent from unless the user picks another.
    public var isDefault: Bool
    /// Gmail's `verificationStatus`, nil when it names none.
    public var verificationStatus: String?

    public var id: String { address }

    public init(
        address: String, displayName: String = "", isPrimary: Bool = false, isDefault: Bool = false,
        verificationStatus: String? = nil
    ) {
        self.address = address
        self.displayName = displayName
        self.isPrimary = isPrimary
        self.isDefault = isDefault
        self.verificationStatus = verificationStatus
    }
}

/// A stored message's part, named by the message's id and Gmail's `partId`.
public struct PartKey: Sendable, Hashable {
    public var messageID: String
    public var partID: String

    public init(messageID: String, partID: String) {
        self.messageID = messageID
        self.partID = partID
    }
}

/// One MIME part of a fetched message body. Bodies are fetched after headers, so a message may have none yet.
public struct MessagePart: Sendable, Hashable {
    /// Gmail's `partId`, such as `0` or `1.2`.
    public var partID: String
    public var mimeType: String
    public var filename: String?
    /// The decoded text of a text part (`text/plain`, `text/html`); nil for a binary part.
    public var text: String?
    /// Gmail's attachment id, for a part whose data is fetched separately.
    public var attachmentID: String?
    /// The part's size in bytes, as Gmail reports it.
    public var size: Int
    /// The part's `Content-ID` without its angle brackets, which an HTML part names in a `cid:` link to show the
    /// part inline; nil when it has none.
    public var contentID: String?
    /// True when the part's `Content-Disposition` is `inline`.
    public var isInline: Bool
    /// The bytes of a part that isn't a text body, when Gmail sent them inside the message (`body.data`) rather
    /// than behind an attachment id. Nil for a text body part and for a part fetched by its attachment id.
    public var inlineData: Data?

    public init(
        partID: String,
        mimeType: String,
        filename: String? = nil,
        text: String? = nil,
        attachmentID: String? = nil,
        size: Int,
        contentID: String? = nil,
        isInline: Bool = false,
        inlineData: Data? = nil
    ) {
        self.partID = partID
        self.mimeType = mimeType
        self.filename = filename
        self.text = text
        self.attachmentID = attachmentID
        self.size = size
        self.contentID = contentID
        self.isInline = isInline
        self.inlineData = inlineData
    }
}

/// Labels added to and removed from one message, as `history.list` reports them or as triage makes them.
public struct LabelChange: Sendable, Hashable {
    public var messageID: String
    public var added: Set<String>
    public var removed: Set<String>

    public init(messageID: String, added: Set<String> = [], removed: Set<String> = []) {
        self.messageID = messageID
        self.added = added
        self.removed = removed
    }
}

/// Changes that belong together, such as one page of a sync: `MailStore.apply(_:)` commits all of them, and the
/// new history id, in one transaction, or none.
public struct SyncBatch: Sendable {
    /// Messages to insert or replace. A replaced message keeps its fetched body parts.
    public var messages: [Message]
    public var labelChanges: [LabelChange]
    public var deletedMessageIDs: [String]
    /// Fetched body parts by message id, each list replacing the parts stored for that message. Written after
    /// `messages`, so a body can arrive with its message. Parts for a message the store doesn't have are skipped.
    public var bodyParts: [String: [MessagePart]]
    /// The history id to store once the changes are in, or nil to leave it as it is.
    public var historyID: String?
    /// The change to the unfinished full sync's progress, written in the same transaction, or nil to leave it.
    public var fullSync: FullSyncProgress.Change?

    public init(
        messages: [Message] = [],
        labelChanges: [LabelChange] = [],
        deletedMessageIDs: [String] = [],
        bodyParts: [String: [MessagePart]] = [:],
        historyID: String? = nil,
        fullSync: FullSyncProgress.Change? = nil
    ) {
        self.messages = messages
        self.labelChanges = labelChanges
        self.deletedMessageIDs = deletedMessageIDs
        self.bodyParts = bodyParts
        self.historyID = historyID
        self.fullSync = fullSync
    }
}

/// Where a `MailStore`'s mail stood when `MailStore.writeMark()` was read, for
/// `MailStore.apply(_:ifNothingWrittenSince:)`.
public struct WriteMark: Sendable, Equatable {
    let count: Int
}

/// How far an unfinished full sync got, as its last committed page left it. The ids of the threads it listed are
/// kept beside it, for the end-of-listing reconcile (`MailStore.unlistedInboxThreadIDs()`).
public struct FullSyncProgress: Sendable, Equatable {
    /// The mailbox's history id from `users.getProfile`, taken before the listing began. History from it is
    /// replayed once the listing is done, and the history id that replay reaches is stored when the full sync
    /// finishes: this id itself when nothing changed.
    public var startHistoryID: String
    /// The `threads.list` page token to list next, or nil when the listing is done and only the replay is owed.
    public var pageToken: String?

    public init(startHistoryID: String, pageToken: String?) {
        self.startHistoryID = startHistoryID
        self.pageToken = pageToken
    }

    public enum Change: Sendable, Equatable {
        /// A page is committed: stores `progress`, and adds `threadIDs` to the threads listed so far. Progress with
        /// another start history id, or listed ids with no progress beside them, are dropped first, so the listed
        /// ids always belong to the stored progress.
        case listed(FullSyncProgress, threadIDs: [String])
        /// The full sync is finished or given up: drops the progress and the listed ids.
        case cleared
    }
}

/// One row of the inbox list: a thread with at least one message labelled `INBOX`. It summarises the messages the
/// thread shows, so trashed, spam and draft messages count for nothing here.
public struct InboxThread: Sendable, Hashable, Identifiable {
    /// Gmail's thread id.
    public var id: String
    /// The subject of the thread's first message.
    public var subject: String
    /// The snippet of the thread's newest message.
    public var snippet: String
    /// The display names of the thread's senders, each once, in the order they first wrote.
    public var senderNames: [String]
    /// Whose avatar stands for the thread: the sender of its newest message the account didn't send, or of its
    /// newest message when the account sent them all (decision 0098).
    public var avatarSender: EmailAddress
    /// The verdict on the message `avatarSender` comes from, which a domain icon needs to be a pass.
    public var avatarVerdict: DMARCVerdict
    /// The `internalDate` of the thread's newest message. The inbox is sorted by it, newest first.
    public var lastMessageDate: Date
    public var messageCount: Int
    /// The visible messages this summary represents, before any later sync alters the thread.
    public let visibleMessageIDs: Set<String>
    /// True when any message in the thread is unread.
    public var isUnread: Bool

    public init(
        id: String, subject: String, snippet: String, senderNames: [String], lastMessageDate: Date,
        messageCount: Int, isUnread: Bool, visibleMessageIDs: Set<String> = [],
        avatarSender: EmailAddress = EmailAddress(address: ""), avatarVerdict: DMARCVerdict = .unknown
    ) {
        self.id = id
        self.subject = subject
        self.snippet = snippet
        self.senderNames = senderNames
        self.avatarSender = avatarSender
        self.avatarVerdict = avatarVerdict
        self.lastMessageDate = lastMessageDate
        self.messageCount = messageCount
        self.visibleMessageIDs = visibleMessageIDs
        self.isUnread = isUnread
    }

    /// The row for a thread of `messages` the store doesn't hold, such as one Gmail's search found (decision 0070),
    /// summarised as `ThreadSummary` summarises a stored thread: from the messages it shows, oldest first. Nil when
    /// it shows none. `ownAddresses` are the addresses the account sends from (`MailStore.sendableAddresses()`),
    /// compared without case; with the `SENT` label they say which messages the account sent.
    public init?(id: String, messages: [Message], ownAddresses: [String]) {
        let hidden = Set(ThreadSummary.hiddenLabelIDs)
        let shown = messages.filter { $0.labelIDs.isDisjoint(with: hidden) }
            .sorted { ($0.internalDate, $0.id) < ($1.internalDate, $1.id) }
        guard let first = shown.first, let last = shown.last else { return nil }
        var senderNames: [String] = []
        for message in shown where !senderNames.contains(message.headers.from.displayName) {
            senderNames.append(message.headers.from.displayName)
        }
        let own = Set(ownAddresses.map { $0.lowercased() })
        let received = shown.last {
            !$0.labelIDs.contains(Label.sentID) && !own.contains($0.headers.from.address.lowercased())
        }
        self.init(
            id: id, subject: first.headers.subject, snippet: last.snippet, senderNames: senderNames,
            lastMessageDate: last.internalDate, messageCount: shown.count,
            isUnread: shown.contains { $0.labelIDs.contains(Label.unreadID) },
            visibleMessageIDs: Set(shown.map(\.id)), avatarSender: (received ?? last).headers.from,
            avatarVerdict: (received ?? last).dmarcVerdict)
    }
}

/// A message as the thread view shows it: the message and its stored body parts, empty until its body is fetched.
public struct ThreadMessage: Sendable, Hashable, Identifiable {
    public var message: Message
    public var bodyParts: [MessagePart]

    public var id: String { message.id }

    public init(message: Message, bodyParts: [MessagePart]) {
        self.message = message
        self.bodyParts = bodyParts
    }
}

public enum BulkMailboxEdit: Equatable, Sendable {
    case archive
    case trash
    /// Takes `UNREAD` off those of `messageIDs` that have it: a reply stored since the user saw the list stays unread.
    case markRead(messageIDs: Set<String>)
    /// Puts `UNREAD` on every shown message that hasn't it.
    case markUnread
    case label(id: String, add: Bool)
}

/// A mailbox edit addressed to the exact messages affected by the user action.
public struct QueuedArchive: Equatable, Sendable {
    public let id: String
    public let threadID: String
    public let messageIDs: [String]
    public let labelID: String
    public let addsLabel: Bool
    /// Gmail internal date of the newest shown message when Trash was queued, in milliseconds.
    public let trashSnapshotDate: Int64?
    /// The action shared by the per-thread receipts, or nil for a single-thread edit.
    public let bulkActionID: String?
    public let attempts: Int
    public let retryAt: Date?
    public let isParked: Bool
    /// Snooze edits use thread-level Gmail label changes and have a separate service delivery.
    public let isSnooze: Bool
}

/// The latest durable snooze intent for a thread. A missing return time represents cancellation.
public struct SnoozeIntent: Sendable {
    public let id: String
    public let threadID: String
    public let returnAt: Date?
    public let serviceDelivered: Bool
    public let refreshOwed: Bool
    public let needsScheduleRefresh: Bool
    public let attempts: Int
    public let retryAt: Date?
}
