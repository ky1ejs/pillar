import Foundation
import PillarStore

/// Which of a message's parts its HTML body shows inline, through `cid:` links (FR-27, decision 0053).
///
/// One rule for every caller: the thread's web view serves only these parts to `cid:` URLs (PILLAR-124), the
/// attachment list leaves them out (PILLAR-125), and sync fetches their bytes ahead of time (PILLAR-140).
public enum InlineImages {
    /// The parts the message's HTML body shows inline: each part with a Content-ID that a `cid:` link in a
    /// `text/html` body part names, in the message's order. A part with a Content-ID that no `cid:` link names is
    /// not shown inline, whatever its `Content-Disposition` says, so it is listed as an attachment. A message with
    /// no HTML body shows none.
    public static func shownInline(in parts: [MessagePart]) -> [MessagePart] {
        let bodies = parts.filter(isHTMLBody)
        let named = Set(bodies.compactMap(\.text).flatMap(referencedContentIDs).map(normalized))
        guard !named.isEmpty else { return [] }
        return parts.filter { part in
            guard let contentID = part.contentID, !isHTMLBody(part) else { return false }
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

    /// `cid:` links in markup: as an attribute's value (`src`, `background`, any attribute), quoted or not, and in
    /// a CSS `url()`. A `cid:` in the mail's text is not a link and names nothing.
    private static let reference = try! NSRegularExpression(
        pattern: #"(?:=\s*["']?|url\(\s*["']?)\s*(cid:[^\s"'<>()]+)"#, options: [.caseInsensitive])

    /// The Content-IDs the `cid:` links in `html` name, decoded but not yet normalized.
    static func referencedContentIDs(_ html: String) -> [String] {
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
