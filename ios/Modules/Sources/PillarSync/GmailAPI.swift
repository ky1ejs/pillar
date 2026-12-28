// The Gmail API responses the client decodes, with only the fields the sync engine reads. Field names follow the
// API's JSON. Gmail leaves out empty lists and unset fields, so most are optional.

public struct GmailProfile: Decodable, Sendable {
    public var historyId: String
}

public struct GmailLabel: Decodable, Sendable {
    public var id: String
    public var name: String
    /// `system` or `user`.
    public var type: String?
}

struct GmailLabelList: Decodable {
    var labels: [GmailLabel]?
}

/// A thread or message as a list or history record names it.
public struct GmailRef: Decodable, Sendable {
    public var id: String
    public var threadId: String?
    public var labelIds: [String]?
}

public struct GmailThreadList: Decodable, Sendable {
    public var threads: [GmailRef]?
    public var nextPageToken: String?
}

public struct GmailThread: Decodable, Sendable {
    public var id: String
    public var messages: [GmailMessage]?
}

public struct GmailMessage: Decodable, Sendable {
    public var id: String
    public var threadId: String
    public var labelIds: [String]?
    public var snippet: String?
    /// Milliseconds since 1970, as a decimal string.
    public var internalDate: String?
    public var payload: GmailMessagePart?
}

/// One MIME part. A multipart part has `parts`; a leaf has `body`, with its data inline (base64url) or, for an
/// attachment, an `attachmentId` to fetch it by.
public struct GmailMessagePart: Decodable, Sendable {
    public struct Header: Decodable, Sendable {
        public var name: String
        public var value: String
    }

    public struct Body: Decodable, Sendable {
        public var size: Int?
        public var data: String?
        public var attachmentId: String?
    }

    public var partId: String?
    public var mimeType: String?
    public var filename: String?
    public var headers: [Header]?
    public var body: Body?
    public var parts: [GmailMessagePart]?
}

/// A part's bytes, as `messages.attachments.get` returns them.
struct GmailAttachmentBody: Decodable {
    var size: Int?
    /// The bytes, base64url.
    var data: String?
}

public struct GmailHistoryList: Decodable, Sendable {
    public var history: [GmailHistoryRecord]?
    public var nextPageToken: String?
    /// The mailbox's current history id.
    public var historyId: String?
}

/// One history record: the changes Gmail made at history id `id`.
public struct GmailHistoryRecord: Decodable, Sendable {
    public struct MessageEntry: Decodable, Sendable {
        public var message: GmailRef
    }

    public struct LabelEntry: Decodable, Sendable {
        public var message: GmailRef
        public var labelIds: [String]
    }

    public var id: String
    public var messagesAdded: [MessageEntry]?
    public var messagesDeleted: [MessageEntry]?
    public var labelsAdded: [LabelEntry]?
    public var labelsRemoved: [LabelEntry]?
}

struct GmailSendAsList: Decodable {
    var sendAs: [GmailSendAs]?
}

/// One entry of `settings.sendAs.list`.
public struct GmailSendAs: Decodable, Sendable {
    public var sendAsEmail: String
    public var displayName: String?
    public var isPrimary: Bool?
    public var isDefault: Bool?
    /// `accepted`, `pending`, or absent (the primary address names none).
    public var verificationStatus: String?
}

/// `messages.send`'s answer: the sent message's id and thread.
struct GmailSentMessage: Decodable, Sendable {
    var id: String
    var threadId: String
}

/// `messages.list`'s answer, one page.
struct GmailMessageList: Decodable {
    var messages: [GmailRef]?
}

/// `messages.batchModify` takes message IDs and the label IDs to add and remove.
struct GmailBatchModifyRequest: Encodable {
    let ids: [String]
    let addLabelIds: [String]
    let removeLabelIds: [String]

    private enum CodingKeys: String, CodingKey { case ids, addLabelIds, removeLabelIds }

    func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(ids, forKey: .ids)
        try values.encode(addLabelIds, forKey: .addLabelIds)
        try values.encode(removeLabelIds, forKey: .removeLabelIds)
    }
}
