import Foundation
import ImageIO
import PillarStore
import UniformTypeIdentifiers

/// Which of a message's parts its HTML body shows inline, through `cid:` links (FR-27, decision 0053).
///
/// The thread's web view serves only these candidates to `cid:` URLs (PILLAR-124), the attachment list leaves
/// out confirmed images (PILLAR-125), and sync can fetch candidates ahead of time (PILLAR-140).
public enum InlineImages {
    /// The parts the message's HTML body can show inline: each image candidate with a Content-ID that a `cid:` image
    /// reference in a `text/html` body part names, in the message's order. Any other part, such as a PDF an
    /// `<a href="cid:">` links, is listed as an attachment, whatever its `Content-Disposition` says. A message with
    /// no HTML body shows none. Only the web view includes responsive candidates. WebKit selects which to request,
    /// so candidate-only parts keep their attachment rows and sync does not fetch or pin them ahead of time.
    public static func shownInline(in parts: [MessagePart], includingResponsiveCandidates: Bool = false) -> [MessagePart] {
        let bodies = parts.filter(isHTMLBody)
        let named = Set(bodies.compactMap(\.text).flatMap {
            referencedContentIDs($0, includingResponsiveCandidates: includingResponsiveCandidates)
        }.map(normalized))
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

    /// Declared images carry their type in the message. An inferred image type needs matching bytes.
    public static func confirmsType(of part: MessagePart, mimeType: String, bytes: Data?) -> Bool {
        guard part.mimeType.lowercased() == "application/octet-stream" else { return true }
        guard let bytes, let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              let identifier = CGImageSourceGetType(source) as String?
        else { return false }
        return UTType(identifier)?.preferredMIMEType == mimeType
    }

    /// The part a `cid:` URL names among `parts`, or nil when none has its Content-ID. Matches as
    /// `shownInline(in:)` does: the URL's value percent-decoded (RFC 2392), compared with the Content-ID without
    /// its angle brackets, ignoring case. A declared image takes precedence over an inferred one with the same ID.
    public static func part(named url: URL, in parts: [MessagePart]) -> MessagePart? {
        guard url.scheme?.lowercased() == scheme, let value = contentID(fromReference: url.absoluteString) else {
            return nil
        }
        let wanted = normalized(value)
        let matches = parts.filter { $0.contentID.map(normalized) == wanted }
        return matches.first { $0.mimeType.lowercased().hasPrefix("image/") } ?? matches.first
    }

    /// The URL scheme an HTML body names an inline part by.
    public static let scheme = "cid"

    /// The body as `MessageText.body` reads it: a `text/html` part that is neither a file nor behind an attachment id.
    private static func isHTMLBody(_ part: MessagePart) -> Bool {
        part.mimeType.lowercased() == "text/html" && part.filename == nil && part.attachmentID == nil
            && part.text != nil
    }

    private static let tag = try! NSRegularExpression(
        pattern: #"</?([a-z][^\x09-\x0D /"'<>]*)((?:[^"'<>]|"[^"]*"|'[^']*')*)>"#,
        options: .caseInsensitive)
    // WebKit accepts a new attribute immediately after a quoted value, even when the space is missing.
    private static let attribute = try! NSRegularExpression(
        pattern: #"(?:\s+|(?<=["']))([^\s"'<>/=]+)(?:\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'=<>\x60]+)))?"#)
    private static let voidElements: Set<String> = [
        "area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta", "param", "source", "track", "wbr",
    ]
    private static let cssReference = try! NSRegularExpression(
        pattern: #"url\(\s*["']?\s*(cid:[^\s"'<>()]+)"#, options: .caseInsensitive)
    // Keep complete tags and script/style blocks together so their text cannot start a text element.
    private static let textMarkup = try! NSRegularExpression(
        pattern: #"<!--.*?(?:-->|\z)"#
            + #"|<(textarea|title)(?=[\x09-\x0D />])(?:[^"'<>]|"[^"]*"|'[^']*')*>.*?(?:</\1(?=[\x09-\x0D />])[^>]*>|\z)"#
            + #"|(<(script|style)(?=[\x09-\x0D />])(?:[^"'<>]|"[^"]*"|'[^']*')*>.*?(?:</\3(?=[\x09-\x0D />])[^>]*>|\z))"#
            + #"|(\#(tag.pattern))"#,
        options: [.caseInsensitive, .dotMatchesLineSeparators])
    // Consume a full URL token before its descriptors, so the comma within e.g. a data URL isn't a separator.
    private static let sourceCandidate = try! NSRegularExpression(
        pattern: #"[^\x09-\x0D ,][^\x09-\x0D ]*"#)
    // A comma inside parentheses stays with the descriptor, even if a closing parenthesis is missing.
    private static let sourceDescriptor = try! NSRegularExpression(pattern: #"(?:[^,(]|\([^)]*(?:\)|$))*,?"#)
    private static let densityDescriptor = try! NSRegularExpression(
        pattern: #"\A-?(?:[0-9]+(?:\.[0-9]+)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?\z"#)

    /// The Content-IDs named by actual attributes or CSS URLs in body markup.
    private static func referencedContentIDs(_ markup: String, includingResponsiveCandidates: Bool) -> [String] {
        let html = textMarkup.stringByReplacingMatches(
            in: markup, range: NSRange(markup.startIndex..., in: markup), withTemplate: "$2$4 ")
        let range = NSRange(html.startIndex..., in: html)
        let styles = cssReference.matches(in: html, range: range).compactMap { match in
            value(at: 1, in: match, text: html)
        }
        var references: [String] = []
        var picture: [(name: String, sources: [String])] = []
        for match in tag.matches(in: html, range: range) {
            guard let name = value(at: 1, in: match, text: html)?.lowercased(),
                  let markup = value(at: 2, in: match, text: html),
                  let token = value(at: 0, in: match, text: html) else { continue }
            if token.hasPrefix("</") {
                if let index = picture.lastIndex(where: { $0.name == name }) {
                    picture.removeSubrange(index...)
                }
                continue
            }

            let attributes = imageAttributes(in: markup)
            references += attributes.direct
            guard includingResponsiveCandidates else { continue }
            if name == "img" {
                references += sourceURLs(attributes.sourceSet)
            }
            // Sources participate only for a later sibling img with the same picture parent.
            if let parent = picture.indices.last, picture[parent].name == "picture" {
                if name == "source" {
                    picture[parent].sources += sourceURLs(attributes.sourceSet)
                } else if name == "img" {
                    references += picture[parent].sources
                    picture[parent].sources.removeAll()
                }
            }
            if name == "picture" || (!picture.isEmpty && !voidElements.contains(name)) {
                picture.append((name, []))
            }
        }
        return (references + styles).compactMap(contentID(fromReference:))
    }

    private static func imageAttributes(in markup: String) -> (direct: [String], sourceSet: String) {
        var seen: Set<String> = []
        var direct: [String] = []
        var sourceSet = ""
        for match in attribute.matches(in: markup, range: NSRange(markup.startIndex..., in: markup)) {
            guard let key = value(at: 1, in: match, text: markup)?.lowercased(), seen.insert(key).inserted,
                  let raw = (2...4).lazy.compactMap({ value(at: $0, in: match, text: markup) }).first
            else { continue }
            let decoded = HTMLText.decodeEntities(raw)
            if key == "srcset" {
                sourceSet = decoded
            } else if ["src", "background", "poster"].contains(key) {
                direct.append(decoded.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }
        return (direct, sourceSet)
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
                let tail = NSRange(location: end, length: NSMaxRange(remaining) - end)
                if let match = sourceDescriptor.firstMatch(in: list, options: .anchored, range: tail),
                   let descriptors = value(at: 0, in: match, text: list) {
                    end = NSMaxRange(match.range)
                    if validSourceDescriptors(descriptors) { urls.append(url) }
                }
            }
            remaining = NSRange(location: end, length: NSMaxRange(remaining) - end)
        }
        return urls
    }

    private static func validSourceDescriptors(_ input: String) -> Bool {
        let descriptors = input.unicodeScalars.split { (9...13).contains($0.value) || $0 == " " || $0 == "," }
            .map(String.init)
        var dimensions: Set<Character> = []
        for descriptor in descriptors {
            guard let kind = descriptor.last else { return false }
            let number = descriptor.dropLast()
            if kind == "x" {
                guard descriptors.count == 1, let value = Double(number), value.isFinite, value >= 0 else {
                    return false
                }
                let string = String(number)
                return densityDescriptor.firstMatch(in: string, range: NSRange(string.startIndex..., in: string)) != nil
            }
            guard kind == "w" || kind == "h", dimensions.insert(kind).inserted,
                  number.utf8.allSatisfy({ (48...57).contains($0) }), let value = Int32(number), value > 0
            else { return false }
        }
        return !dimensions.contains("h") || dimensions.contains("w")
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
