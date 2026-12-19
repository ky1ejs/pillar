import Foundation
import PillarStore

// What the compose screen hands to the send path, and what can be wrong with it. `MIMEBuilder` turns an
// `OutgoingMail` into the raw message Gmail's `messages.send` takes.
//
// Nothing ships that uses these yet: PILLAR-129 sends the built message through Gmail, and the compose, reply and
// forward tasks after it fill the draft. Until then only the tests reach them, so each public type carries a
// Periphery ignore naming that task (ios/.periphery.yml).

/// A mail to send: plain text, with optional attachments and the headers that thread a reply.
// periphery:ignore - PILLAR-129 (send through Gmail) is the first caller; only the tests build one until then.
public struct OutgoingMail: Sendable, Hashable {
    /// The draft this mail comes from. Its `Message-ID` is made from it, so every build of one draft carries the
    /// same id, which a later outbox uses to tell whether a send already went through (FOUNDING.md, "Outbox design").
    public var draftID: UUID
    public var from: EmailAddress
    public var to: [EmailAddress]
    public var cc: [EmailAddress]
    public var bcc: [EmailAddress]
    public var subject: String
    /// The text as typed. Any line ending becomes CRLF in the message.
    public var body: String
    public var attachments: [OutgoingAttachment]
    /// The `Message-ID` of the mail this replies to, angle brackets included, as its header gave it.
    public var inReplyTo: String?
    /// The thread's message ids, oldest first, angle brackets included: the original's `References` then its
    /// `Message-ID`.
    public var references: [String]

    public init(
        draftID: UUID,
        from: EmailAddress,
        to: [EmailAddress],
        cc: [EmailAddress] = [],
        bcc: [EmailAddress] = [],
        subject: String,
        body: String,
        attachments: [OutgoingAttachment] = [],
        inReplyTo: String? = nil,
        references: [String] = []
    ) {
        self.draftID = draftID
        self.from = from
        self.to = to
        self.cc = cc
        self.bcc = bcc
        self.subject = subject
        self.body = body
        self.attachments = attachments
        self.inReplyTo = inReplyTo
        self.references = references
    }
}

/// A file attached to an outgoing mail.
// periphery:ignore - PILLAR-129 (send through Gmail) is the first caller; only the tests build one until then.
public struct OutgoingAttachment: Sendable, Hashable {
    public var filename: String
    /// Such as `application/pdf`. An empty type sends as `application/octet-stream`.
    public var mimeType: String
    public var data: Data

    public init(filename: String, mimeType: String, data: Data) {
        self.filename = filename
        self.mimeType = mimeType
        self.data = data
    }
}

/// Why `MIMEBuilder` refused a mail. It refuses before building anything, so no part of a bad mail is sent. The
/// cases name the field, never its value, so the error can be logged without mail content.
// periphery:ignore - PILLAR-129 (send through Gmail) is the first caller; only the tests build one until then.
public enum MIMEBuildError: Error, Sendable, Equatable {
    /// A header value holds a CR, LF or other control character other than a tab: written as it is, it could start
    /// a header of its own.
    case controlCharacterInHeader(field: String)
    /// An address that isn't exactly one plain `local@domain` address.
    case invalidAddress(field: String)
    /// A message id in `In-Reply-To` or `References` that isn't one `<id>` with no spaces.
    case invalidMessageID(field: String)
    /// An attachment type that isn't one `type/subtype`.
    case invalidMIMEType(field: String)
    /// No address in To, Cc or Bcc.
    case noRecipients
}

/// A built message: the RFC 5322 bytes, and the same bytes in base64url for `messages.send`'s `raw` field.
// periphery:ignore - PILLAR-129 (send through Gmail) is the first caller; only the tests read one until then.
public struct BuiltMessage: Sendable, Hashable {
    /// The `Message-ID` header's value, angle brackets included.
    public let messageID: String
    /// The message, CRLF line endings throughout.
    public let data: Data

    /// `data` in base64url (RFC 4648 section 5) without padding, as `messages.send` takes it in `raw`.
    public var base64URL: String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
