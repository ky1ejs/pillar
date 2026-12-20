import Foundation
import PillarStore

/// A message's body, by the part the thread shows.
enum MessageBody: Equatable {
    case plain(String)
    case html(String)
}

/// Turns stored messages into the text the views show.
enum MessageText {
    /// A message's body as the thread shows it: its `text/html` parts, rendered as HTML (FR-25, FR-26), or else
    /// its `text/plain` parts as text. Nil when no text part has been stored, such as before the body is fetched.
    /// A part with a filename or an attachment id is an attachment, never the body, even when Gmail inlines its
    /// text.
    static func body(_ parts: [MessagePart]) -> MessageBody? {
        let inline = parts.filter { $0.filename == nil && $0.attachmentID == nil }
        let html = inline.filter { $0.mimeType == "text/html" }.compactMap(\.text)
        if !html.isEmpty { return .html(html.joined(separator: "\n")) }
        let plain = inline.filter { $0.mimeType == "text/plain" }.compactMap(\.text)
        return plain.isEmpty ? nil : .plain(plain.joined(separator: "\n\n"))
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
