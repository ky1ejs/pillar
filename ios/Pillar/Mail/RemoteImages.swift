import Foundation

/// The hosts whose images never load (FR-25, decision 0063): mail-sending services' tracking domains, from
/// `TrackerHosts.txt` beside this file. A host on the list blocks itself and every subdomain of it.
struct TrackerHosts: Equatable, Sendable {
    /// Lower-case host names, each made only of letters, digits, `.` and `-`. A one-label name such as `localhost`
    /// is allowed (the tests use it); the shipped list has none (`theShippedListHasAtLeastFifteenHosts`).
    let hosts: [String]

    /// The list from `text`, a host a line, with `#` comments. A line that isn't a plain host name is skipped, so
    /// nothing in the file can change the rule list's patterns.
    init(text: String) {
        var seen = Set<String>()
        hosts = text.split(whereSeparator: \.isNewline).compactMap { line in
            let host = line.prefix { $0 != "#" }.trimmingCharacters(in: .whitespaces).lowercased()
            guard Self.isPlainHost(host), seen.insert(host).inserted else { return nil }
            return host
        }
    }

    #if DEBUG
    /// Tests: a list of these hosts, read as the file is.
    init(_ hosts: [String]) {
        self.init(text: hosts.joined(separator: "\n"))
    }
    #endif

    enum Failure: Error {
        /// The app has no `TrackerHosts.txt`, or it can't be read.
        case missing
    }

    /// The list the app ships. Throws if the file is missing, so a mail is never loaded without it.
    static func bundled(in bundle: Bundle = .main) throws -> TrackerHosts {
        guard let url = bundle.url(forResource: "TrackerHosts", withExtension: "txt"),
              let text = try? String(contentsOf: url, encoding: .utf8) else { throw Failure.missing }
        return TrackerHosts(text: text)
    }

    /// Whether `host` is a listed host or a subdomain of one: `t.awstrack.me` is, `notawstrack.me` isn't.
    func contains(host: String) -> Bool {
        var host = host.lowercased()
        while host.hasSuffix(".") { host.removeLast() }
        return hosts.contains { host == $0 || host.hasSuffix("." + $0) }
    }

    /// Whether the URL a mail names, as written in its markup or CSS, is at a listed host.
    func contains(url: String) -> Bool {
        RemoteImages.host(of: url).map(contains(host:)) ?? false
    }

    private static func isPlainHost(_ host: String) -> Bool {
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        return labels.allSatisfy { label in
            !label.isEmpty && !label.hasPrefix("-") && !label.hasSuffix("-")
                && label.allSatisfy { ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "-" }
        }
    }
}

/// Which of a mail's remote images are likely tracking pixels, decided from the markup alone before anything
/// loads (FR-25, decision 0063), and the mail's markup with those images taken out of loading.
///
/// An `<img>` is a likely tracking pixel when it is declared tiny (width and height both 0 or 1 pixels, or one of
/// them 0 or 1 and the other not declared), hidden (`hidden`, or `display:none`, `visibility:hidden` or `opacity:0`
/// in its own `style`), or at a tracker host. Only the image's own attributes and inline style count, never an
/// ancestor's or a stylesheet's. An image at a tracker host named any other way (CSS `url()`, `background`) is
/// blocked by the web view's content rule list instead, which `MailHTML.rules(trackers:)` makes from the same list.
enum RemoteImages {
    /// The markup with every likely tracking pixel unable to load and showing nothing: its `src` and `srcset` are
    /// renamed, and its alt text is emptied, so there's no broken-image mark and no alt text box; its declared size
    /// stays, so the layout doesn't move. A `<picture>` whose `<img>` is a pixel loses its `<source>`s' `srcset`
    /// too, and so does a `<source>` at a tracker host. Every `<link>` loses its `href` and `imagesrcset` (WebKit
    /// loads `<link rel="preload" as="image">` and `rel="icon"` as images), and every `<video>` its `poster`.
    static func filter(_ html: String, trackers: TrackerHosts) -> String {
        var scanner = TagScanner(html)
        // The output in pieces: the markup between changed tags, and each tag as it goes out.
        var pieces: [Substring] = []
        // Inside a `<picture>`: which pieces are its `<source>` tags, to neutralise if its `<img>` is a pixel.
        // Pictures don't nest.
        var pictureSources: [(piece: Int, tag: Tag)]?
        var copied = html.startIndex
        func emit(_ tag: Tag, as text: String) {
            pieces.append(html[copied..<tag.range.lowerBound])
            pieces.append(Substring(text))
            copied = tag.range.upperBound
        }
        while let tag = scanner.next() {
            if tag.isEnd {
                if tag.name == "picture" { pictureSources = nil }
                continue
            }
            switch tag.name {
            case "picture":
                pictureSources = []
            case "source":
                let atTracker = tag.value("srcset").map { srcsetURLs($0).contains(where: trackers.contains(url:)) }
                if atTracker == true {
                    emit(tag, as: tag.renaming(["srcset"]))
                } else if pictureSources != nil {
                    emit(tag, as: String(html[tag.range]))
                    pictureSources?.append((pieces.count - 1, tag))
                }
            case "img":
                guard isLikelyPixel(tag.attributes, trackers: trackers) else { continue }
                for source in pictureSources ?? [] {
                    pieces[source.piece] = Substring(source.tag.renaming(["srcset"]))
                }
                if pictureSources != nil { pictureSources = [] }
                emit(tag, as: tag.renaming(["src", "srcset", "alt"], adding: #" alt="""#))
            case "link":
                emit(tag, as: tag.renaming(["href", "imagesrcset"]))
            case "video":
                emit(tag, as: tag.renaming(["poster"]))
            default:
                continue
            }
        }
        pieces.append(html[copied...])
        return pieces.joined()
    }

    /// Whether an `<img>` with these attributes (names in lower case, values decoded) is a likely tracking pixel.
    static func isLikelyPixel(_ attributes: [String: String], trackers: TrackerHosts) -> Bool {
        let style = inlineStyle(attributes["style"] ?? "")
        if attributes["hidden"] != nil { return true }
        if style["display"] == "none" || ["hidden", "collapse"].contains(style["visibility"]) { return true }
        if let opacity = style["opacity"], number(opacity, allowing: "%") == 0 { return true }
        let width = smallest([attributes["width"], style["width"], style["max-width"]])
        let height = smallest([attributes["height"], style["height"], style["max-height"]])
        let tiny: (Double?) -> Bool = { $0.map { $0 <= 1 } ?? false }
        if tiny(width) && (tiny(height) || height == nil) { return true }
        if tiny(height) && width == nil { return true }
        let urls = [attributes["src"]].compactMap { $0 } + srcsetURLs(attributes["srcset"] ?? "")
        return urls.contains(where: trackers.contains(url:))
    }

    /// The host of a URL as a mail writes it: `https://`, `http://` or `//`, with tabs and newlines dropped as a
    /// browser drops them, any user name and port taken off, in lower case. Nil for any other URL.
    static func host(of url: String) -> String? {
        var text = url.filter { $0 != "\t" && $0 != "\n" && $0 != "\r" }
            .trimmingCharacters(in: .whitespaces.union(.controlCharacters)).lowercased()
            .replacingOccurrences(of: "\\", with: "/")
        if text.hasPrefix("https:") { text.removeFirst(6) } else if text.hasPrefix("http:") { text.removeFirst(5) }
        guard text.hasPrefix("//") else { return nil }
        var authority = text.dropFirst(2).prefix { !"/?#".contains($0) }
        if let at = authority.lastIndex(of: "@") { authority = authority[authority.index(after: at)...] }
        if authority.hasPrefix("[") { return nil }
        let host = authority.prefix { $0 != ":" }
        return host.isEmpty ? nil : String(host)
    }

    /// The URLs a `srcset` names: each comma-separated candidate's first word.
    static func srcsetURLs(_ srcset: String) -> [String] {
        srcset.split(separator: ",").compactMap { $0.split(whereSeparator: \.isWhitespace).first.map(String.init) }
    }

    /// An inline style's declarations, by lower-case property, with `!important` dropped and values in lower case.
    private static func inlineStyle(_ style: String) -> [String: String] {
        var declarations: [String: String] = [:]
        for declaration in style.split(separator: ";") {
            guard let colon = declaration.firstIndex(of: ":") else { continue }
            let property = declaration[..<colon].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let value = declaration[declaration.index(after: colon)...].lowercased()
                .replacingOccurrences(of: "!important", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
            declarations[property] = value
        }
        return declarations
    }

    /// The smallest of the lengths given in pixels or unitless; nil if none is.
    private static func smallest(_ lengths: [String?]) -> Double? {
        lengths.compactMap { $0.flatMap { number($0, allowing: "px") } }.min()
    }

    /// A non-negative number, optionally followed by `unit`; nil for anything else, such as `50%` or `2em`.
    private static func number(_ text: String, allowing unit: String) -> Double? {
        var text = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if text.hasSuffix(unit) { text.removeLast(unit.count) }
        text = text.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty, text.allSatisfy({ $0.isASCII && ($0.isNumber || $0 == ".") }),
              let value = Double(text.hasPrefix(".") ? "0" + text : text), value.isFinite else { return nil }
        return value
    }
}

/// A start or end tag found in a mail's markup, with its attributes.
struct Tag {
    let range: Range<String.Index>
    /// The tag's name in lower case.
    let name: String
    let isEnd: Bool
    /// Each attribute's name in lower case and where its name is in the markup, with its decoded value.
    let attributeList: [(name: String, nameRange: Range<String.Index>, value: String)]
    let source: String

    /// The attributes by name; the first of a repeated name wins, as in HTML.
    var attributes: [String: String] {
        var result: [String: String] = [:]
        for attribute in attributeList where result[attribute.name] == nil { result[attribute.name] = attribute.value }
        return result
    }

    func value(_ name: String) -> String? { attributes[name] }

    /// The tag's markup with each attribute named in `names` renamed to `data-pillar-<name>`, so it no longer does
    /// anything, and `adding` put before the tag's end.
    func renaming(_ names: Set<String>, adding: String = "") -> String {
        var text = ""
        var copied = range.lowerBound
        for attribute in attributeList where names.contains(attribute.name) {
            text += source[copied..<attribute.nameRange.lowerBound]
            text += "data-pillar-" + attribute.name
            copied = attribute.nameRange.upperBound
        }
        var rest = source[copied..<range.upperBound]
        // The tag's end: `>` or `/>`.
        rest.removeLast()
        let selfClosing = rest.hasSuffix("/")
        if selfClosing { rest.removeLast() }
        return text + rest + adding + (selfClosing ? "/>" : ">")
    }
}

/// Finds the tags in a mail's markup as an HTML parser would for the elements `RemoteImages` reads: skipping
/// comments, and the contents of `<script>`, `<style>`, `<textarea>`, `<title>`, `<xmp>` and `<iframe>`, which are
/// text, not markup.
struct TagScanner {
    private let html: String
    private var position: String.Index

    init(_ html: String) {
        self.html = html
        position = html.startIndex
    }

    private static let rawText: Set<String> = ["script", "style", "textarea", "title", "xmp", "iframe", "noembed"]

    mutating func next() -> Tag? {
        while let open = html[position...].firstIndex(of: "<") {
            let after = html.index(after: open)
            guard after < html.endIndex else { return nil }
            if html[after...].hasPrefix("!--") {
                let body = html.index(after, offsetBy: 3, limitedBy: html.endIndex) ?? html.endIndex
                position = html[body...].range(of: "-->")?.upperBound ?? html.endIndex
                continue
            }
            if html[after] == "!" || html[after] == "?" {
                position = html[after...].firstIndex(of: ">").map { html.index(after: $0) } ?? html.endIndex
                continue
            }
            let isEnd = html[after] == "/"
            let nameStart = isEnd ? html.index(after: after) : after
            guard nameStart < html.endIndex, html[nameStart].isASCII, html[nameStart].isLetter else {
                position = after
                continue
            }
            let tag = parse(from: open, nameStart: nameStart, isEnd: isEnd)
            position = tag.range.upperBound
            if !isEnd, Self.rawText.contains(tag.name) {
                position = html[position...].range(of: "</" + tag.name, options: .caseInsensitive)?.lowerBound
                    ?? html.endIndex
            }
            return tag
        }
        position = html.endIndex
        return nil
    }

    private func parse(from open: String.Index, nameStart: String.Index, isEnd: Bool) -> Tag {
        var index = nameStart
        while index < html.endIndex, !html[index].isWhitespace, html[index] != "/", html[index] != ">" {
            index = html.index(after: index)
        }
        let name = html[nameStart..<index].lowercased()
        var attributes: [(name: String, nameRange: Range<String.Index>, value: String)] = []
        while index < html.endIndex {
            let character = html[index]
            if character == ">" { break }
            if character.isWhitespace || character == "/" {
                index = html.index(after: index)
                continue
            }
            let attributeStart = index
            while index < html.endIndex, !html[index].isWhitespace, !"/>=".contains(html[index]) {
                index = html.index(after: index)
            }
            // A name may start with `=`, as a parser reads `<img =a>`; take it whole.
            if index == attributeStart { index = html.index(after: index) }
            let nameRange = attributeStart..<index
            index = skipWhitespace(from: index)
            var value = ""
            if index < html.endIndex, html[index] == "=" {
                index = skipWhitespace(from: html.index(after: index))
                if index < html.endIndex, html[index] == "\"" || html[index] == "'" {
                    let quote = html[index]
                    let valueStart = html.index(after: index)
                    let valueEnd = html[valueStart...].firstIndex(of: quote) ?? html.endIndex
                    value = String(html[valueStart..<valueEnd])
                    index = valueEnd < html.endIndex ? html.index(after: valueEnd) : valueEnd
                } else {
                    let valueStart = index
                    while index < html.endIndex, !html[index].isWhitespace, html[index] != ">" {
                        index = html.index(after: index)
                    }
                    value = String(html[valueStart..<index])
                }
            }
            attributes.append((html[nameRange].lowercased(), nameRange, Entities.decode(value)))
        }
        let end = index < html.endIndex ? html.index(after: index) : html.endIndex
        return Tag(range: open..<end, name: name, isEnd: isEnd, attributeList: attributes, source: html)
    }

    private func skipWhitespace(from start: String.Index) -> String.Index {
        var index = start
        while index < html.endIndex, html[index].isWhitespace { index = html.index(after: index) }
        return index
    }
}

/// Decodes the character references an attribute value may carry: numeric ones, and the few named ones a URL or a
/// size uses.
enum Entities {
    private static let named: [String: String] = [
        "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "colon": ":", "sol": "/", "period": ".",
        "tab": "\t", "newline": "\n", "nbsp": "\u{a0}",
    ]

    static func decode(_ text: String) -> String {
        guard text.contains("&") else { return text }
        var result = ""
        var index = text.startIndex
        while index < text.endIndex {
            guard text[index] == "&" else {
                result.append(text[index])
                index = text.index(after: index)
                continue
            }
            let rest = text[text.index(after: index)...]
            let body = rest.prefix { $0.isLetter || $0.isNumber || $0 == "#" }
            var decoded: String?
            if body.hasPrefix("#x") || body.hasPrefix("#X") {
                decoded = UInt32(body.dropFirst(2), radix: 16).flatMap(Unicode.Scalar.init).map { String($0) }
            } else if body.hasPrefix("#") {
                decoded = UInt32(body.dropFirst()).flatMap(Unicode.Scalar.init).map { String($0) }
            } else {
                decoded = named[body.lowercased()]
            }
            guard let decoded, !body.isEmpty else {
                result.append("&")
                index = text.index(after: index)
                continue
            }
            result += decoded
            index = body.endIndex
            if index < text.endIndex, text[index] == ";" { index = text.index(after: index) }
        }
        return result
    }
}
