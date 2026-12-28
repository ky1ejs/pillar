import Foundation
import PillarStore

// What the compose screen hands to the send path, and what can be wrong with it. `MIMEBuilder` turns an
// `OutgoingMail` into the raw message Gmail's `messages.send` takes.
//
// The send service (`MailSender`) builds and sends them; the compose, reply and forward tasks fill the draft.

/// A mail to send: plain text, with optional attachments and the headers that thread a reply.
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

extension OutgoingMail {
    /// Gmail's limit on a sent message, attachments and encoding included: 25 MB, counted as 25 MiB (26,214,400
    /// bytes) of the raw RFC 5322 message `MIMEBuilder` writes, so attachments count as their base64, a third
    /// larger than the files. Gmail's help on attachments gives 25 MB as the most a sent mail can carry; if Gmail
    /// means 25,000,000 bytes, a mail between the two gets Gmail's 413, which the sender reports as too large.
    public static let maxMessageBytes = 25 * 1024 * 1024

    /// The fewest bytes a message carrying attachments of `attachmentSizes` bytes and `text` can take once
    /// `MIMEBuilder` writes it: each attachment in base64, in lines of 76 characters ending CRLF, and the text's own
    /// UTF-8 bytes. Headers and part headers come on top, so a mail over `maxMessageBytes` by this count is over
    /// the limit for certain, before any of its bytes are fetched.
    public static func minimumEncodedSize(attachmentSizes: [Int], text: String) -> Int {
        attachmentSizes.reduce(text.utf8.count) { total, size in
            let characters = (size + 2) / 3 * 4
            let lines = (characters + 75) / 76
            return total + characters + 2 * lines
        }
    }

    /// Whether `address` is one plain `local@domain` address, as `MIMEBuilder` takes it: the compose screen marks
    /// an entry that isn't, so Send never meets `MIMEBuildError.invalidAddress`.
    public static func isValidAddress(_ address: String) -> Bool {
        MIMEBuilder.isValidAddress(address)
    }
}

/// A file attached to an outgoing mail.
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
struct BuiltMessage: Sendable, Hashable {
    /// The `Message-ID` header's value, angle brackets included.
    let messageID: String
    /// The message, CRLF line endings throughout.
    let data: Data

    /// `data` in base64url (RFC 4648 section 5) without padding, as `messages.send` takes it in `raw`.
    var base64URL: String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
