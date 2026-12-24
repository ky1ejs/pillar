import Foundation
import PillarStore
import UniformTypeIdentifiers

/// Which of a message's parts its HTML body shows inline, through `cid:` links (FR-27, decision 0053).
///
/// One rule for every caller: the thread's web view serves only these parts to `cid:` URLs (PILLAR-124), the
/// attachment list leaves them out (PILLAR-125), and sync fetches their bytes ahead of time (PILLAR-140).
public enum InlineImages {
    /// The parts the message's HTML body shows inline: each image candidate with a Content-ID that a `cid:` image
    /// reference in a `text/html` body part names, in the message's order. Any other part, such as a PDF an
    /// `<a href="cid:">` links, is listed as an attachment, whatever its `Content-Disposition` says. A message with
    /// no HTML body shows none.
    public static func shownInline(in parts: [MessagePart]) -> [MessagePart] {
        let bodies = parts.filter(isHTMLBody)
        let named = Set(bodies.compactMap(\.text).flatMap(referencedContentIDs).map(normalized))
        guard !named.isEmpty else { return [] }
        return parts.filter { part in
            guard let contentID = part.contentID, imageMIMEType(of: part) != nil else { return false }
            return named.contains(normalized(contentID))
        }
    }

    /// The declared image MIME type, or the type a generic binary part's image extension suggests.
    /// The web view verifies a generic part's bytes before serving them at that type.
    public static func imageMIMEType(of part: MessagePart) -> String? {
        let mimeType = part.mimeType.lowercased()
        if mimeType.hasPrefix("image/") { return mimeType }
        guard mimeType == "application/octet-stream", let filename = part.filename,
              let type = UTType(filenameExtension: (filename as NSString).pathExtension),
              type.conforms(to: .image), let imageType = type.preferredMIMEType,
              imageType.hasPrefix("image/")
        else { return nil }
        return imageType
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

    private static let tag = try! NSRegularExpression(
        pattern: #"<([a-z][a-z0-9:-]*)((?:[^"'<>]|"[^"]*"|'[^']*')*)>"#, options: .caseInsensitive)
    private static let attribute = try! NSRegularExpression(
        pattern: #"\s+([^\s"'<>/=]+)(?:\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'=<>\x60]+)))?"#)
    private static let cssReference = try! NSRegularExpression(
        pattern: #"url\(\s*["']?\s*(cid:[^\s"'<>()]+)"#, options: .caseInsensitive)
    private static let comment = try! NSRegularExpression(pattern: "<!--.*?-->", options: .dotMatchesLineSeparators)
    // Consume a full URL token before its descriptors, so the comma within e.g. a data URL isn't a separator.
    private static let sourceCandidate = try! NSRegularExpression(
        pattern: #"[^\s,][^\s]*"#)
    private static let sourceDescriptor = try! NSRegularExpression(pattern: #"(?:[^,()]|\([^)]*\))*[,]?"#)

    /// The Content-IDs named by actual attributes or CSS URLs in body markup.
    static func referencedContentIDs(_ markup: String) -> [String] {
        let html = comment.stringByReplacingMatches(
            in: markup, range: NSRange(markup.startIndex..., in: markup), withTemplate: " ")
        let range = NSRange(html.startIndex..., in: html)
        let styles = cssReference.matches(in: html, range: range).compactMap { match in
            value(at: 1, in: match, text: html)
        }
        let attributes = tag.matches(in: html, range: range).flatMap { match -> [String] in
            guard let name = value(at: 1, in: match, text: html)?.lowercased(),
                  let markup = value(at: 2, in: match, text: html) else { return [] }
            var seen: Set<String> = []
            return attribute.matches(in: markup, range: NSRange(markup.startIndex..., in: markup)).flatMap { match in
                guard let key = value(at: 1, in: match, text: markup)?.lowercased(), seen.insert(key).inserted,
                      let raw = (2...4).lazy.compactMap({ value(at: $0, in: match, text: markup) }).first
                else { return [] as [String] }
                let decoded = HTMLText.decodeEntities(raw)
                if key == "srcset", name == "img" || name == "source" { return sourceURLs(decoded) }
                if ["src", "background", "poster"].contains(key) {
                    return [decoded.trimmingCharacters(in: .whitespacesAndNewlines)]
                }
                return []
            }
        }
        return (attributes + styles).compactMap(contentID(fromReference:))
    }

    private static func value(at group: Int, in match: NSTextCheckingResult, text: String) -> String? {
        Range(match.range(at: group), in: text).map { String(text[$0]) }
    }

    private static func sourceURLs(_ list: String) -> [String] {
        var urls: [String] = []
        var remaining = NSRange(list.startIndex..., in: list)
        while let token = sourceCandidate.firstMatch(in: list, range: remaining),
              let url = value(at: 0, in: token, text: list) {
            var end = NSMaxRange(token.range)
            if url.hasSuffix(",") {
                urls.append(String(url.reversed().drop(while: { $0 == "," }).reversed()))
            } else {
                urls.append(url)
                let tail = NSRange(location: end, length: NSMaxRange(remaining) - end)
                if let descriptors = sourceDescriptor.firstMatch(in: list, options: .anchored, range: tail) {
                    end = NSMaxRange(descriptors.range)
                }
            }
            remaining = NSRange(location: end, length: NSMaxRange(remaining) - end)
        }
        return urls
    }

    /// `cid:<value>` as the Content-ID it names: the value percent-decoded, with any angle brackets a sender left
    /// on it dropped. Nil for an empty value.
    private static func contentID(fromReference reference: String) -> String? {
        guard reference.lowercased().hasPrefix(scheme + ":"), reference.count > scheme.count + 1 else { return nil }
        let raw = String(reference.dropFirst(scheme.count + 1))
        var value = raw.removingPercentEncoding ?? raw
        if value.hasPrefix("<"), value.hasSuffix(">"), value.count >= 2 { value = String(value.dropFirst().dropLast()) }
        return value.isEmpty ? nil : value
    }

    private static func normalized(_ contentID: String) -> String { contentID.lowercased() }
}
