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

    /// HTML as readable text: scripts, styles and comments dropped, line breaks for block ends, tags removed and
    /// entities decoded. No web view and no network: remote images and links are never loaded. For a mail whose web
    /// view can't be made safe (`MailWebView`).
    static func plainText(fromHTML html: String) -> String {
        var text = html
        func replace(_ pattern: String, with template: String) {
            text = text.replacingOccurrences(
                of: pattern, with: template, options: [.regularExpression, .caseInsensitive])
        }
        replace("<!--[\\s\\S]*?-->", with: "")
        replace("<(script|style|head|title)\\b[^>]*>[\\s\\S]*?</\\1\\s*>", with: "")
        // Source line breaks are spaces in HTML; only markup makes lines.
        replace("\\s+", with: " ")
        replace("<br\\s*/?>", with: "\n")
        replace("<li\\b[^>]*>", with: "\n• ")
        replace("</(p|div|h[1-6]|blockquote|tr|table|ul|ol|pre)\\s*>", with: "\n")
        replace("<(p|div|h[1-6]|blockquote|tr|table|ul|ol|pre)\\b[^>]*>", with: "\n")
        replace("<[^>]*>", with: "")
        text = decodeEntities(text)
        let lines = text.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        // At most one blank line in a row.
        var result: [String] = []
        for line in lines where !(line.isEmpty && (result.last?.isEmpty ?? true)) {
            result.append(line)
        }
        return result.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static let namedEntities: [String: String] = [
        "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " ", "ndash": "–", "mdash": "—",
        "hellip": "…", "lsquo": "‘", "rsquo": "’", "ldquo": "“", "rdquo": "”", "copy": "©",
    ]

    /// Decodes HTML entities, as in HTML and in Gmail's snippets.
    static func decodeEntities(_ text: String) -> String {
        guard text.contains("&") else { return text }
        var result = ""
        var rest = text[...]
        while let amp = rest.firstIndex(of: "&") {
            result += rest[..<amp]
            let after = rest[rest.index(after: amp)...]
            if let semicolon = after.prefix(10).firstIndex(of: ";"),
               let decoded = decodeEntity(String(after[..<semicolon])) {
                result += decoded
                rest = after[after.index(after: semicolon)...]
            } else {
                result += "&"
                rest = after
            }
        }
        return result + rest
    }

    private static func decodeEntity(_ name: String) -> String? {
        if name.hasPrefix("#") {
            let digits = name.dropFirst()
            let value = digits.first == "x" || digits.first == "X"
                ? UInt32(digits.dropFirst(), radix: 16) : UInt32(digits, radix: 10)
            return value.flatMap(Unicode.Scalar.init).map { String(Character($0)) }
        }
        return namedEntities[name.lowercased()]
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
