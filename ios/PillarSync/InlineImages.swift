import Foundation
import PillarStore

/// Which of a message's parts its HTML body shows inline, through `cid:` links (FR-27, decision 0053).
///
/// One rule for every caller: the thread's web view serves only these parts to `cid:` URLs (PILLAR-124), the
/// attachment list leaves them out (PILLAR-125), and sync fetches their bytes ahead of time (PILLAR-140).
public enum InlineImages {
    /// The parts the message's HTML body shows inline: each `image/*` part with a Content-ID that a `cid:` image
    /// reference in a `text/html` body part names, in the message's order. Any other part, such as a PDF an
    /// `<a href="cid:">` links, is listed as an attachment, whatever its `Content-Disposition` says. A message with
    /// no HTML body shows none.
    public static func shownInline(in parts: [MessagePart]) -> [MessagePart] {
        let bodies = parts.filter(isHTMLBody)
        let named = Set(bodies.compactMap(\.text).flatMap(referencedContentIDs).map(normalized))
        guard !named.isEmpty else { return [] }
        return parts.filter { part in
            guard let contentID = part.contentID, part.mimeType.lowercased().hasPrefix("image/") else { return false }
            return named.contains(normalized(contentID))
        }
    }

    /// The part a `cid:` URL names among `parts`, or nil when none has its Content-ID. Matches as
    /// `shownInline(in:)` does: the URL's value percent-decoded (RFC 2392), compared with the Content-ID without
    /// its angle brackets, ignoring case.
    public static func part(named url: URL, in parts: [MessagePart]) -> MessagePart? {
        guard url.scheme?.lowercased() == scheme, let value = contentID(fromReference: url.absoluteString) else {
            return nil
        }
        let wanted = normalized(value)
        return parts.first { $0.contentID.map(normalized) == wanted }
    }

    /// The URL scheme an HTML body names an inline part by.
    public static let scheme = "cid"

    /// The body as `MessageText.body` reads it: a `text/html` part that is neither a file nor behind an attachment id.
    private static func isHTMLBody(_ part: MessagePart) -> Bool {
        part.mimeType.lowercased() == "text/html" && part.filename == nil && part.attachmentID == nil
            && part.text != nil
    }

    /// `cid:` image references in markup: as a `src`, `background` or `poster` value, quoted or not, and in a CSS
    /// `url()`. A `cid:` in a link, in the mail's text or inside an HTML comment names nothing.
    private static let reference = try! NSRegularExpression(
        pattern: #"(?:\b(?:src|background|poster)\s*=\s*["']?|url\(\s*["']?)\s*(cid:[^\s"'<>()]+)"#,
        options: [.caseInsensitive])
    private static let comment = try! NSRegularExpression(pattern: "<!--.*?-->", options: [.dotMatchesLineSeparators])

    /// The Content-IDs the `cid:` links in `html` name, decoded but not yet normalized.
    static func referencedContentIDs(_ markup: String) -> [String] {
        let html = comment.stringByReplacingMatches(
            in: markup, range: NSRange(markup.startIndex..., in: markup), withTemplate: "")
        let range = NSRange(html.startIndex..., in: html)
        return reference.matches(in: html, range: range).compactMap { match in
            Range(match.range(at: 1), in: html).flatMap { contentID(fromReference: String(html[$0])) }
        }
    }

    /// `cid:<value>` as the Content-ID it names: the value percent-decoded, with any angle brackets a sender left
    /// on it dropped. Nil for an empty value.
    private static func contentID(fromReference reference: String) -> String? {
        guard reference.count > scheme.count + 1 else { return nil }
        let raw = String(reference.dropFirst(scheme.count + 1))
        var value = raw.removingPercentEncoding ?? raw
        if value.hasPrefix("<"), value.hasSuffix(">"), value.count >= 2 { value = String(value.dropFirst().dropLast()) }
        return value.isEmpty ? nil : value
    }

    private static func normalized(_ contentID: String) -> String { contentID.lowercased() }
}
