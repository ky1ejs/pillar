import Foundation

/// A start or end tag found in a mail's markup, with its attributes. Its ranges are on Unicode scalar boundaries,
/// which needn't be `Character` boundaries: read the markup through `unicodeScalars` with them.
struct Tag {
    let range: Range<String.Index>
    /// The tag's name, with ASCII letters in lower case, as HTML's tokenizer makes it.
    let name: String
    let isEnd: Bool
    /// Whether the tag ends `/>` with the `/` outside any attribute value, which HTML calls self-closing.
    let isSelfClosing: Bool
    /// Each attribute's name (ASCII letters in lower case) and where its name is in the markup, with its decoded
    /// value.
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
    /// anything, and `adding` put before the tag's end. Nothing else changes, so HTML's parser reads the new tag as
    /// it read the old one: the same element, self-closing or not, with every other attribute as it was.
    func renaming(_ names: Set<String>, adding: String = "") -> String {
        let scalars = source.unicodeScalars
        var text = ""
        var copied = range.lowerBound
        for attribute in attributeList where names.contains(attribute.name) {
            text += String(scalars[copied..<attribute.nameRange.lowerBound])
            text += "data-pillar-" + attribute.name
            copied = attribute.nameRange.upperBound
        }
        var rest = scalars[copied..<range.upperBound]
        // The tag's end: `>`, or `/>` when it is self-closing. A `/` that ends an unquoted value stays where it is.
        rest.removeLast()
        if isSelfClosing { rest.removeLast() }
        return text + String(rest) + adding + (isSelfClosing ? "/>" : ">")
    }
}

/// Finds the tags in a mail's markup as WebKit's HTML parser does, for the elements `RemoteImages` and
/// `MailHTML.withoutViewport` read (decisions 0063 and 0066). It follows the HTML standard's tokenizer: comments
/// end where HTML ends them; `<!` and `<?` and `</` with no letter after are bogus comments to the next `>`; a tag
/// cut off by the end of the mail is no tag; the text of `<style>`, `<xmp>`, `<iframe>`, `<noembed>`, `<noframes>`,
/// `<textarea>` and `<title>` ends only at an end tag of exactly that name; and a `<script>`'s text follows the
/// script data states, escaped (`<!--`) and double-escaped (`<script>` inside that) included. Which elements are
/// text depends on where they are, so it also keeps the parser's stack of open elements (`OpenElements`): inside
/// `<svg>` or `<math>`, those elements are markup, and `<![CDATA[` starts text.
///
/// It reads Unicode scalars, as HTML's tokenizer reads code points, so a combining mark after a `<`, `"` or `>`
/// doesn't hide it, and only HTML's five whitespace characters separate attributes. Each scalar is read a bounded
/// number of times, and each element is pushed and popped once, so the time is linear in the mail's size.
struct TagScanner {
    private let source: String
    private let html: String.UnicodeScalarView
    private var position: String.Index
    private var tree = OpenElements()

    init(_ html: String) {
        source = html
        self.html = html.unicodeScalars
        position = self.html.startIndex
    }

    /// HTML's whitespace: tab, line feed, form feed, carriage return and space. Not U+00A0.
    static func isSpace(_ scalar: Unicode.Scalar) -> Bool {
        scalar == " " || scalar == "\t" || scalar == "\n" || scalar == "\u{0C}" || scalar == "\r"
    }

    /// What ends a tag's name in raw text and script data: whitespace, `/` or `>`.
    private static func endsName(_ scalar: Unicode.Scalar) -> Bool {
        isSpace(scalar) || scalar == "/" || scalar == ">"
    }

    static func isASCIILetter(_ scalar: Unicode.Scalar) -> Bool {
        ("a"..."z").contains(scalar) || ("A"..."Z").contains(scalar)
    }

    /// `text` with ASCII letters in lower case and every other character as it is, as HTML lowers names.
    static func asciiLowercased(_ text: some StringProtocol) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            scalars.append(("A"..."Z").contains(scalar) ? Unicode.Scalar(scalar.value | 0x20)! : scalar)
        }
        return String(scalars)
    }

    mutating func next() -> Tag? {
        while let open = html[position...].firstIndex(of: "<") {
            let after = html.index(after: open)
            guard after < html.endIndex else { break }
            if starts(with: "!--", at: after) {
                position = commentEnd(from: html.index(after, offsetBy: 3))
                continue
            }
            if html[after] == "!", tree.isForeign, starts(with: "[CDATA[", at: html.index(after: after)) {
                // In SVG or MathML, a CDATA section is text to its `]]>`.
                position = find("]]>", from: after).map { html.index($0, offsetBy: 3) } ?? html.endIndex
                continue
            }
            if html[after] == "!" || html[after] == "?" {
                position = bogusCommentEnd(from: after)
                continue
            }
            let isEnd = html[after] == "/"
            let nameStart = isEnd ? html.index(after: after) : after
            guard nameStart < html.endIndex else { break }
            guard Self.isASCIILetter(html[nameStart]) else {
                if !isEnd {
                    // `<` and no letter is text.
                    position = after
                } else if html[nameStart] == ">" {
                    // `</>` is nothing.
                    position = html.index(after: nameStart)
                } else {
                    // `</` and anything else is a bogus comment.
                    position = bogusCommentEnd(from: nameStart)
                }
                continue
            }
            // A tag the mail's end cuts off is dropped, as HTML drops it.
            guard let tag = parse(from: open, nameStart: nameStart, isEnd: isEnd) else { break }
            position = tag.range.upperBound
            switch tree.process(tag) {
            case .rawText:
                position = endTag(named: tag.name, from: position) ?? html.endIndex
            case .scriptData:
                position = scriptEnd(from: position) ?? html.endIndex
            case nil:
                break
            }
            return tag
        }
        position = html.endIndex
        return nil
    }

    /// Where a comment whose text starts at `body` ends, as HTML ends it: `<!-->` and `<!--->` are whole comments,
    /// and otherwise the first `-->` or `--!>` ends it.
    private func commentEnd(from body: String.Index) -> String.Index {
        if starts(with: ">", at: body) { return html.index(after: body) }
        if starts(with: "->", at: body) { return html.index(body, offsetBy: 2) }
        var index = body
        while index < html.endIndex {
            if starts(with: "-->", at: index) { return html.index(index, offsetBy: 3) }
            if starts(with: "--!>", at: index) { return html.index(index, offsetBy: 4) }
            index = html.index(after: index)
        }
        return html.endIndex
    }

    /// Just past the `>` that ends a bogus comment (or a doctype) starting at `start`.
    private func bogusCommentEnd(from start: String.Index) -> String.Index {
        html[start...].firstIndex(of: ">").map { html.index(after: $0) } ?? html.endIndex
    }

    private func starts(with text: String, at index: String.Index) -> Bool {
        html[index...].starts(with: text.unicodeScalars)
    }

    /// Whether `name` (in lower case) is at `index`, in any ASCII case, followed by whitespace, `/` or `>`.
    private func isName(_ name: String, at index: String.Index) -> Bool {
        var index = index
        for letter in name.unicodeScalars {
            guard index < html.endIndex, Self.isASCIILetter(html[index]),
                  html[index].value | 0x20 == letter.value else { return false }
            index = html.index(after: index)
        }
        return index < html.endIndex && Self.endsName(html[index])
    }

    /// Whether an end tag named `name` starts at `index`: `</`, the name in any ASCII case, then whitespace, `/`
    /// or `>`. This is the "appropriate end tag" of raw text and script data: `</titlex` doesn't end a `<title>`.
    private func isEndTag(_ name: String, at index: String.Index) -> Bool {
        guard starts(with: "</", at: index) else { return false }
        return isName(name, at: html.index(index, offsetBy: 2))
    }

    /// Where the end tag that ends raw text or RCDATA opened by `name` starts, from `start`.
    private func endTag(named name: String, from start: String.Index) -> String.Index? {
        var index = start
        while let open = html[index...].firstIndex(of: "<") {
            if isEndTag(name, at: open) { return open }
            index = html.index(after: open)
        }
        return nil
    }

    /// Where the `</script` that ends a script's text starts, from `start`, following HTML's script data states: a
    /// `<!--` escapes the text, a `<script` inside that double-escapes it, and inside that a `</script` only ends the
    /// double escape. `-->` ends either escape.
    private func scriptEnd(from start: String.Index) -> String.Index? {
        enum State { case data, escaped, doubleEscaped }
        var state = State.data
        // Dashes just read, up to 2: `>` after two ends an escape.
        var dashes = 0
        var index = start
        while index < html.endIndex {
            let scalar = html[index]
            switch (state, scalar) {
            case (.data, "<"):
                if isEndTag("script", at: index) { return index }
                if starts(with: "<!--", at: index) {
                    state = .escaped
                    dashes = 2
                    index = html.index(index, offsetBy: 4)
                    continue
                }
            case (.escaped, "<"):
                dashes = 0
                if isEndTag("script", at: index) { return index }
                if isName("script", at: html.index(after: index)) {
                    state = .doubleEscaped
                    index = html.index(index, offsetBy: 7)
                    continue
                }
            case (.doubleEscaped, "<"):
                dashes = 0
                if isEndTag("script", at: index) {
                    state = .escaped
                    index = html.index(index, offsetBy: 8)
                    continue
                }
            case (.escaped, "-"), (.doubleEscaped, "-"):
                dashes = min(dashes + 1, 2)
            case (.escaped, ">"), (.doubleEscaped, ">"):
                if dashes == 2 { state = .data }
                dashes = 0
            case (.escaped, _), (.doubleEscaped, _):
                dashes = 0
            default:
                break
            }
            index = html.index(after: index)
        }
        return nil
    }

    /// Where `text` next starts from `start`, exactly.
    private func find(_ text: String, from start: String.Index) -> String.Index? {
        let first = text.unicodeScalars.first!
        var index = start
        while let candidate = html[index...].firstIndex(of: first) {
            if starts(with: text, at: candidate) { return candidate }
            index = html.index(after: candidate)
        }
        return nil
    }

    /// The tag starting at `open`, or nil if the mail ends before its `>`.
    private func parse(from open: String.Index, nameStart: String.Index, isEnd: Bool) -> Tag? {
        var index = nameStart
        while index < html.endIndex, !Self.isSpace(html[index]), html[index] != "/", html[index] != ">" {
            index = html.index(after: index)
        }
        let name = Self.asciiLowercased(String(html[nameStart..<index]))
        var attributes: [(name: String, nameRange: Range<String.Index>, value: String)] = []
        var isSelfClosing = false
        while index < html.endIndex {
            let scalar = html[index]
            if scalar == ">" { break }
            if scalar == "/" {
                index = html.index(after: index)
                if index < html.endIndex, html[index] == ">" { isSelfClosing = true }
                continue
            }
            if Self.isSpace(scalar) {
                index = html.index(after: index)
                continue
            }
            let attributeStart = index
            while index < html.endIndex, !Self.isSpace(html[index]), !"/>=".unicodeScalars.contains(html[index]) {
                index = html.index(after: index)
            }
            // A name may start with `=`, as a parser reads `<img =a>`; take it whole.
            if index == attributeStart { index = html.index(after: index) }
            let nameRange = attributeStart..<index
            index = skipSpace(from: index)
            var value = ""
            if index < html.endIndex, html[index] == "=" {
                index = skipSpace(from: html.index(after: index))
                if index < html.endIndex, html[index] == "\"" || html[index] == "'" {
                    let quote = html[index]
                    let valueStart = html.index(after: index)
                    let valueEnd = html[valueStart...].firstIndex(of: quote) ?? html.endIndex
                    value = String(html[valueStart..<valueEnd])
                    index = valueEnd < html.endIndex ? html.index(after: valueEnd) : valueEnd
                } else {
                    let valueStart = index
                    while index < html.endIndex, !Self.isSpace(html[index]), html[index] != ">" {
                        index = html.index(after: index)
                    }
                    value = String(html[valueStart..<index])
                }
            }
            attributes.append((Self.asciiLowercased(String(html[nameRange])), nameRange, Entities.decode(value)))
        }
        guard index < html.endIndex else { return nil }
        return Tag(range: open..<html.index(after: index), name: name, isEnd: isEnd, isSelfClosing: isSelfClosing,
                   attributeList: attributes, source: source)
    }

    private func skipSpace(from start: String.Index) -> String.Index {
        var index = start
        while index < html.endIndex, Self.isSpace(html[index]) { index = html.index(after: index) }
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
