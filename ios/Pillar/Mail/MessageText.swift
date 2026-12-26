import Foundation
import PillarStore

/// A message's body, by the part the thread shows.
enum MessageBody: Equatable {
    case plain(String)
    case html(String)
}

/// What a message's view in the thread shows under its headers (FR-27): its body, its attachments, or, with
/// neither, a placeholder (`MessageText.placeholder(snippet:)`). Never nothing.
struct MessageContent {
    /// HTML for the web view, or plain text; nil for none.
    let body: MessageBody?
    /// The attachment list (`AttachmentRow.rows`).
    let attachments: [AttachmentRow]
    /// The placeholder's text, when there is neither a body nor an attachment.
    let placeholder: String?

    init(_ item: ThreadMessage) {
        body = MessageText.body(item.bodyParts)
        attachments = AttachmentRow.rows(messageID: item.message.id, parts: item.bodyParts)
        placeholder = body == nil && attachments.isEmpty ? MessageText.placeholder(snippet: item.message.snippet) : nil
    }
}

/// Turns stored messages into the text the views show.
enum MessageText {
    /// A message's body as the thread shows it: its `text/html` parts, rendered as HTML (FR-25, FR-26), or else
    /// its `text/plain` parts as text. Nil when no text part has been stored, such as before the body is fetched.
    /// A part with a filename or an attachment id is an attachment, never the body, even when Gmail inlines its
    /// text. HTML with nothing to show gives way to plain text that has some (FR-27), so an empty HTML part beside
    /// a full plain one can't leave the body blank; plain text that is only white space is skipped.
    static func body(_ parts: [MessagePart]) -> MessageBody? {
        let inline = parts.filter { $0.filename == nil && $0.attachmentID == nil }
        let html = inline.filter { $0.mimeType == "text/html" }.compactMap(\.text)
        let shown = html.filter(htmlShowsSomething)
        if !shown.isEmpty { return .html(shown.joined(separator: "\n")) }
        let plain = inline.filter { $0.mimeType == "text/plain" }.compactMap(\.text)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        if !plain.isEmpty { return .plain(plain.joined(separator: "\n\n")) }
        // Nothing better: the HTML as it is, which may still show something, such as a styled background.
        return html.isEmpty ? nil : .html(html.joined(separator: "\n"))
    }

    /// Whether HTML has text, an image or a `cid:` reference to show. Markup alone, such as
    /// `<html><body></body></html>`, has none. HTML over 4 KB counts as showing something unread: an empty part
    /// is a few bytes of markup, and the thread asks on every render, which a 1 MB newsletter would slow.
    static func htmlShowsSomething(_ html: String) -> Bool {
        if html.utf8.count > 4096 { return true }
        let media = "<(img|svg|picture|video|object|embed|canvas)\\b|cid:"
        return html.range(of: media, options: [.regularExpression, .caseInsensitive]) != nil
            || !HTMLText.plainText(fromHTML: html).isEmpty
    }

    /// What the thread shows for a message with neither a body nor an attachment, such as one whose body was never
    /// fetched: its snippet, or a note that it has no text, so the space is never blank (FR-27).
    static func placeholder(snippet: String) -> String {
        let text = HTMLText.decodeEntities(snippet).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? "This message has no text." : text
    }

    /// A message's body as plain text, for a reply's quote or a forward: its `text/plain` parts, or else its
    /// `text/html` parts through `HTMLText.plainText(fromHTML:)`. Empty when no text part has been stored. Line
    /// endings are `\n`.
    static func plainText(_ parts: [MessagePart]) -> String {
        let inline = parts.filter { $0.filename == nil && $0.attachmentID == nil }
        let plain = inline.filter { $0.mimeType == "text/plain" }.compactMap(\.text)
        let text = if plain.isEmpty {
            inline.filter { $0.mimeType == "text/html" }.compactMap(\.text)
                .map(HTMLText.plainText(fromHTML:)).joined(separator: "\n\n")
        } else {
            plain.joined(separator: "\n\n")
        }
        return text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
    }

    /// Plain text with each web address in it as a link. Only what a tapped link in an HTML mail may open
    /// (`MailNavigation`) becomes one: http and https, so an email address or a phone number stays text.
    static func linked(_ text: String) -> AttributedString {
        let linked = NSMutableAttributedString(string: text)
        let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
        for match in detector?.matches(in: text, range: NSRange(location: 0, length: linked.length)) ?? [] {
            guard let url = match.url,
                  case .openInBrowser = MailNavigation.decide(url, type: .linkActivated, isMainFrame: true)
            else { continue }
            linked.addAttribute(.link, value: url, range: match.range)
        }
        return AttributedString(linked)
    }

    /// The inbox's date column: the time for today's mail, the day and month this year, the full date before.
    static func listDate(_ date: Date, now: Date = .now, calendar: Calendar = .current) -> String {
        if calendar.isDate(date, inSameDayAs: now) {
            return date.formatted(date: .omitted, time: .shortened)
        }
        if calendar.isDate(date, equalTo: now, toGranularity: .year) {
            return date.formatted(.dateTime.month(.abbreviated).day())
        }
        return date.formatted(date: .numeric, time: .omitted)
    }

    /// Addresses as a header line shows them: display names, comma separated.
    static func names(_ addresses: [EmailAddress]) -> String {
        addresses.map(\.displayName).joined(separator: ", ")
    }
}
