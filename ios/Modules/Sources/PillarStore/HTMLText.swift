import Foundation

/// HTML turned to text, with no web view and no network. The store indexes an HTML-only message's body with it
/// (`SearchIndex`); the app shows it for a mail whose web view can't be made safe (`MailWebView`) and decodes
/// snippets with `decodeEntities`.
public enum HTMLText {
    /// HTML as readable text: scripts, styles and comments dropped, line breaks for block ends, tags removed and
    /// entities decoded. Remote images and links are never loaded.
    public static func plainText(fromHTML html: String) -> String {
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
    public static func decodeEntities(_ text: String) -> String {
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
}
