import Foundation
import PillarStore
import PillarSync

/// Works out the draft a Reply, Reply All or Forward opens with, from the message it answers and the addresses the
/// account may send from (FR-22, and the reply and forward parts of FR-24). Plain rules, with no view and no store,
/// so each is unit tested (`ReplyRulesTests`).
///
/// - **From (FR-22):** the first of the account's addresses in the original's `To`, then its `Cc`, ignoring case;
///   for a mail the account sent, the address it was sent from; else the default address.
/// - **To:** the original's `Reply-To` if it has one, else its `From`. A reply to a mail the account sent goes to
///   that mail's `To`.
/// - **Reply All:** as Reply, plus the original's other `To` and `Cc` addresses as Cc, with none of the account's
///   own addresses and no address twice.
/// - **Subject:** `Re: ` (or `Fwd: `) added once, never stacked on one already there in any case.
/// - **Threading:** `In-Reply-To` is the original's `Message-ID`, `References` the original's `References` plus
///   that id, and the send goes into the original's thread. A forward carries none of them.
/// - **Body:** empty above the original, which a reply quotes line by line with `> ` under "On <date>, <name>
///   wrote:", and a forward holds as it is under its From, Date, Subject and To. An HTML-only original is quoted
///   as its text (`MessageText.plainText`).
///
/// - **Attachments:** a forward carries every attachment of the original that its body doesn't show inline, the
///   ones its attachment list shows (`AttachmentRow.rows`), as parts of the stored message: their bytes are fetched
///   when Send is tapped (`ComposeModel`). A reply carries none.
enum ReplyRules {
    /// The draft for `kind`, answering `original`, whose stored parts are `parts`. `addresses` are the account's
    /// sendable addresses (`MailStore.sendableAddresses()`); dates are written in `locale` and `timeZone`.
    static func draft(
        _ kind: Draft.Kind, to original: Message, parts: [MessagePart], addresses: [SendAsAddress],
        id: UUID = UUID(), locale: Locale = .current, timeZone: TimeZone = .current
    ) -> Draft {
        let date = original.internalDate.formatted(
            Date.FormatStyle(date: .abbreviated, time: .shortened, locale: locale, timeZone: timeZone))
        let text = MessageText.plainText(parts)
        let headers = original.headers
        var draft = Draft(id: id, from: from(original, addresses: addresses), kind: kind)
        switch kind {
        case .reply, .replyAll:
            let (to, cc) = recipients(original, addresses: addresses, all: kind == .replyAll)
            draft.to = to.map(\.address).joined(separator: ", ")
            draft.cc = cc.map(\.address).joined(separator: ", ")
            draft.subject = prefixed(headers.subject, with: "Re:", unless: ["re:"])
            draft.body = "\n\n" + "On \(date), \(label(headers.from)) wrote:\n" + quoted(text)
            let id = headers.rfc822MessageID.flatMap { messageIDs(in: $0).first }
            var references = messageIDs(in: headers.references ?? "")
            if let id, !references.contains(id) { references.append(id) }
            draft.threading = Draft.Threading(threadID: original.threadID, inReplyTo: id, references: references)
        case .forward:
            draft.subject = prefixed(headers.subject, with: "Fwd:", unless: ["fwd:", "fw:"])
            var lines = [
                "---------- Forwarded message ----------",
                "From: \(label(headers.from))",
                "Date: \(date)",
                "Subject: \(headers.subject)",
                "To: \(headers.to.map(label).joined(separator: ", "))",
            ]
            if !headers.cc.isEmpty { lines.append("Cc: \(headers.cc.map(label).joined(separator: ", "))") }
            draft.body = "\n\n" + lines.joined(separator: "\n") + "\n\n" + text
            draft.attachments = AttachmentRow.rows(messageID: original.id, parts: parts).map { row in
                DraftAttachment(
                    id: UUID(), filename: row.filename, mimeType: sendableType(row.mimeType), size: row.size,
                    source: .original(messageID: row.messageID, partID: row.partID))
            }
        }
        return draft
    }

    /// FR-22: the address the reply goes from.
    static func from(_ original: Message, addresses: [SendAsAddress]) -> String? {
        let headers = original.headers
        let found = ([headers.from] + headers.to + headers.cc).lazy
            .compactMap { address in addresses.first { same($0.address, address.address) } }
            .first
        return (found ?? addresses.first(where: \.isDefault) ?? addresses.first)?.address
    }

    /// The reply's To and, for Reply All, its Cc.
    static func recipients(
        _ original: Message, addresses: [SendAsAddress], all: Bool
    ) -> (to: [EmailAddress], cc: [EmailAddress]) {
        let headers = original.headers
        let isMine = { (address: EmailAddress) in addresses.contains { same($0.address, address.address) } }
        let sentByMe = isMine(headers.from)
        let to = unique(sentByMe ? headers.to : headers.replyTo.isEmpty ? [headers.from] : headers.replyTo)
        guard all else { return (to, []) }
        let others = (sentByMe ? headers.cc : headers.to + headers.cc).filter { address in
            !isMine(address) && !to.contains { same($0.address, address.address) }
        }
        return (to, unique(others))
    }

    /// `subject` with `prefix` and a space before it, unless it already starts with one of `existing`, in any case.
    static func prefixed(_ subject: String, with prefix: String, unless existing: [String]) -> String {
        let trimmed = subject.trimmingCharacters(in: .whitespaces)
        let lowered = trimmed.lowercased()
        return existing.contains(where: lowered.hasPrefix) ? trimmed : "\(prefix) \(trimmed)"
    }

    /// Each line of `text` with `> ` before it.
    static func quoted(_ text: String) -> String {
        text.components(separatedBy: "\n").map { "> " + $0 }.joined(separator: "\n")
    }

    /// The `<id>` message ids in a `Message-ID` or `References` header, in order. Anything else in it is dropped,
    /// so a malformed header can't make the send fail (`MIMEBuildError.invalidMessageID`).
    static func messageIDs(in header: String) -> [String] {
        let matches = header.matches(of: /<[^<>\s]+>/).map { String($0.output) }
        var seen = Set<String>()
        return matches.filter { seen.insert($0).inserted }
    }

    /// An address as a quote's attribution and a forward's header show it: `Name <address>`, or the address alone.
    private static func label(_ address: EmailAddress) -> String {
        let name = address.name.trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? address.address : "\(name) <\(address.address)>"
    }

    private static func same(_ one: String, _ other: String) -> Bool {
        one.caseInsensitiveCompare(other) == .orderedSame
    }

    /// `type` when it is one `type/subtype` the message can carry, else `application/octet-stream`, so an odd type
    /// on the original can't make the send fail (`MIMEBuildError.invalidMIMEType`).
    static func sendableType(_ type: String) -> String {
        type.wholeMatch(of: /[A-Za-z0-9!#$&^_.+\-]+\/[A-Za-z0-9!#$&^_.+\-]+/) != nil
            ? type.lowercased() : "application/octet-stream"
    }

    /// `list` with each address once, ignoring case, first appearance kept.
    private static func unique(_ list: [EmailAddress]) -> [EmailAddress] {
        var seen = Set<String>()
        return list.filter { seen.insert($0.address.lowercased()).inserted }
    }
}
