import Foundation

/// Reads the start of a company's home page for the icons it names (decision 0159). The page is untrusted, so this is no
/// HTML parser: it steps over the page a byte at a time, does the same small work for each, and keeps nothing but the
/// `link` elements that name an icon. It runs nothing and asks for nothing.
///
/// It follows the HTML standard where that decides which text is an element: quoted values that hold a `>`, comments, and
/// elements such as `script` whose content is text. It takes `noscript` as a browser that runs no scripts does.
struct HomePageReader {
    /// An icon as the page names it: its address, not checked yet, and how many pixels of a side an avatar can use.
    struct Icon: Equatable {
        let address: String
        let useful: Int
    }

    /// The most of a page that is read. The icons that led to this are about 25,000 bytes in, in pages of about 870,000.
    static let byteLimit = 256 * 1024
    /// The most icons taken from one page, so that a page of nothing else makes no long list to check.
    static let iconLimit = 64
    /// The most bytes of one attribute's value. A longer one, such as a picture in a `data:` URL, counts as empty.
    private static let valueLimit = 2_048
    /// The most bytes kept of an element's or attribute's name. Each name looked for is shorter.
    private static let nameLimit = 16
    /// The elements whose content is text up to their end tag. A `template`'s is no part of the page either.
    private static let textElements = ["script", "style", "title", "textarea", "template", "noframes", "iframe"]
        .map { Array($0.utf8) }

    private enum State {
        case text
        /// After `<`, `</`, `<!` and `<!-`.
        case tagOpen, endTagOpen, declaration, declarationDash
        /// Up to the next `>`, as after `<!doctype`.
        case ignored
        case comment
        /// In the content of one of `textElements`.
        case textElement
        case tagName
        /// Between two attributes, or before the first.
        case attributes
        case attributeName, afterAttributeName, beforeValue
        /// Up to `quote`, or to a space if there is none.
        case value(quote: UInt8?)
    }

    /// The content of a script that holds `<!--` can hold a whole other script.
    private enum ScriptNesting { case none, comment, scriptInComment }

    /// In the page's order.
    private(set) var icons: [Icon] = []
    /// Whether the head has ended or `byteLimit` bytes were read. Nothing after that is read.
    private(set) var isDone = false

    private var bytesRead = 0
    private var state = State.text
    private var isEndTag = false
    private var tag: [UInt8] = [], attribute: [UInt8] = [], value: [UInt8] = []
    private var rel: [UInt8]?, href: [UInt8]?, sizes: [UInt8]?, type: [UInt8]?
    private var dashes = 0, isCommentStart = false, isCommentBang = false
    /// The last 16 bytes of a text element's content, in lower case, and what ends it.
    private var window: UInt128 = 0, endTag = Mark("")
    private var isScript = false, nesting = ScriptNesting.none

    /// Text of at most 16 bytes, to compare with the end of `window`.
    private struct Mark {
        private let bytes: UInt128, mask: UInt128

        init(_ text: String) {
            var bytes: UInt128 = 0, mask: UInt128 = 0
            for byte in text.utf8 {
                bytes = bytes << 8 | UInt128(byte)
                mask = mask << 8 | 0xFF
            }
            self.bytes = bytes
            self.mask = mask
        }

        func ends(_ window: UInt128) -> Bool { window & mask == bytes }
    }

    private static let commentOpen = Mark("<!--"), commentEnd = Mark("--"), scriptOpen = Mark("<script")

    /// Reads the page's next bytes, wherever they were split.
    mutating func read(_ data: Data) {
        for byte in data {
            guard !isDone else { return }
            step(byte)
            bytesRead += 1
            if bytesRead == Self.byteLimit { isDone = true }
        }
    }

    private static func isSpace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0C || byte == 0x0D
    }

    private static func lowercase(_ byte: UInt8) -> UInt8 { byte >= 0x41 && byte <= 0x5A ? byte | 0x20 : byte }

    private static func isLetter(_ byte: UInt8) -> Bool {
        let byte = lowercase(byte)
        return byte >= 0x61 && byte <= 0x7A
    }

    private mutating func step(_ byte: UInt8) {
        switch state {
        case .text:
            if byte == UInt8(ascii: "<") { state = .tagOpen }
        case .tagOpen:
            switch byte {
            case UInt8(ascii: "/"): state = .endTagOpen
            case UInt8(ascii: "!"): state = .declaration
            case UInt8(ascii: "?"): state = .ignored
            case UInt8(ascii: "<"): break
            default: if Self.isLetter(byte) { openTag(byte, isEnd: false) } else { state = .text }
            }
        case .endTagOpen:
            if Self.isLetter(byte) { openTag(byte, isEnd: true) } else { ignoreToEnd(from: byte) }
        case .declaration:
            if byte == UInt8(ascii: "-") { state = .declarationDash } else { ignoreToEnd(from: byte) }
        case .declarationDash:
            guard byte == UInt8(ascii: "-") else { return ignoreToEnd(from: byte) }
            (state, dashes, isCommentStart, isCommentBang) = (.comment, 0, true, false)
        case .ignored:
            ignoreToEnd(from: byte)
        case .comment:
            stepInComment(byte)
        case .textElement:
            stepInTextElement(byte)
        case .tagName:
            if byte == UInt8(ascii: ">") {
                closeTag()
            } else if byte == UInt8(ascii: "/") || Self.isSpace(byte) {
                state = .attributes
            } else if tag.count < Self.nameLimit {
                tag.append(Self.lowercase(byte))
            }
        case .attributes:
            if byte == UInt8(ascii: ">") {
                closeTag()
            } else if byte != UInt8(ascii: "/"), !Self.isSpace(byte) {
                openAttribute(byte)
            }
        case .attributeName, .afterAttributeName:
            stepAfterAttributeStart(byte)
        case .beforeValue:
            if byte == UInt8(ascii: "\"") || byte == UInt8(ascii: "'") {
                state = .value(quote: byte)
            } else if byte == UInt8(ascii: ">") {
                closeTag()
            } else if !Self.isSpace(byte) {
                state = .value(quote: nil)
                value.append(byte)
            }
        case .value(let quote):
            if quote.map({ $0 == byte }) ?? Self.isSpace(byte) {
                keepAttribute()
                state = .attributes
            } else if quote == nil, byte == UInt8(ascii: ">") {
                keepAttribute()
                closeTag()
            } else if value.count <= Self.valueLimit {
                value.append(byte)
            }
        }
    }

    private mutating func ignoreToEnd(from byte: UInt8) { state = byte == UInt8(ascii: ">") ? .text : .ignored }

    private mutating func stepAfterAttributeStart(_ byte: UInt8) {
        switch byte {
        case UInt8(ascii: "="): state = .beforeValue
        case UInt8(ascii: "/"): state = .attributes
        case UInt8(ascii: ">"): closeTag()
        default:
            if Self.isSpace(byte) {
                state = .afterAttributeName
            } else if case .afterAttributeName = state {
                openAttribute(byte)
            } else if attribute.count < Self.nameLimit {
                attribute.append(Self.lowercase(byte))
            }
        }
    }

    private mutating func stepInComment(_ byte: UInt8) {
        switch byte {
        case UInt8(ascii: ">") where isCommentStart || isCommentBang || dashes >= 2:
            state = .text
        case UInt8(ascii: "-"):
            dashes += 1
            isCommentBang = false
        default:
            isCommentBang = byte == UInt8(ascii: "!") && dashes >= 2
            isCommentStart = false
            dashes = 0
        }
    }

    private mutating func stepInTextElement(_ byte: UInt8) {
        let endsName = byte == UInt8(ascii: ">") || byte == UInt8(ascii: "/") || Self.isSpace(byte)
        if endsName, endTag.ends(window) {
            guard nesting == .scriptInComment else {
                (tag, isEndTag, state) = ([], true, .attributes)
                step(byte)
                return
            }
            nesting = .comment
        } else if endsName, nesting == .comment, Self.scriptOpen.ends(window) {
            nesting = .scriptInComment
        } else if byte == UInt8(ascii: ">"), Self.commentEnd.ends(window) {
            nesting = .none
        }
        window = window << 8 | UInt128(Self.lowercase(byte))
        if isScript, nesting == .none, Self.commentOpen.ends(window) { nesting = .comment }
    }

    private mutating func openTag(_ byte: UInt8, isEnd: Bool) {
        (tag, isEndTag, state) = ([Self.lowercase(byte)], isEnd, .tagName)
        (rel, href, sizes, type) = (nil, nil, nil, nil)
    }

    private mutating func openAttribute(_ byte: UInt8) {
        (attribute, value, state) = ([Self.lowercase(byte)], [], .attributeName)
    }

    /// Of two attributes with one name, the first counts.
    private mutating func keepAttribute() {
        let kept = value.count > Self.valueLimit ? [] : value
        if attribute.elementsEqual("rel".utf8) { rel = rel ?? kept }
        if attribute.elementsEqual("href".utf8) { href = href ?? kept }
        if attribute.elementsEqual("sizes".utf8) { sizes = sizes ?? kept }
        if attribute.elementsEqual("type".utf8) { type = type ?? kept }
    }

    private mutating func closeTag() {
        state = .text
        if tag.elementsEqual("head".utf8) {
            isDone = isEndTag
        } else if isEndTag {
            return
        } else if tag.elementsEqual("body".utf8) {
            isDone = true
        } else if tag.elementsEqual("link".utf8) {
            keepIcon()
        } else if Self.textElements.contains(tag) {
            (state, window, endTag) = (.textElement, 0, Mark("</" + String(decoding: tag, as: UTF8.self)))
            (isScript, nesting) = (tag.elementsEqual("script".utf8), .none)
        }
    }

    // MARK: The icon a link names

    private mutating func keepIcon() {
        guard icons.count < Self.iconLimit, let rel, let href else { return }
        let names = Self.words(rel), isTouchIcon = names.contains(Array("apple-touch-icon".utf8))
        guard isTouchIcon || names.contains(Array("icon".utf8)),
              // The icon file check takes no drawing.
              type.map({ Self.words($0).contains(Array("image/svg+xml".utf8)) }) != true else { return }
        let address = Self.address(href)
        guard !address.isEmpty else { return }
        // Where the page doesn't say, an icon for a home screen is 180 pixels a side, and one for a tab 32.
        let side = sizes.flatMap(Self.largestSide) ?? (isTouchIcon ? 180 : 32)
        icons.append(Icon(
            address: address, useful: side > DomainIconFile.longestSide ? 0 : min(side, DomainIconImage.keptSide)))
    }

    /// The words of a value that lists them with spaces between, in lower case.
    private static func words(_ value: [UInt8]) -> [[UInt8]] {
        value.split(whereSeparator: isSpace).map { $0.map(lowercase) }
    }

    /// The largest of `sizes`, such as `16x16 32x32`, by its shorter side. Nil if it lists none, as `any` doesn't.
    private static func largestSide(_ sizes: [UInt8]) -> Int? {
        words(sizes).compactMap { size in
            let sides = size.split(separator: UInt8(ascii: "x"), omittingEmptySubsequences: false)
                .map { $0.count <= 5 ? Int(String(decoding: $0, as: UTF8.self)) : nil }
            guard sides.count == 2, let width = sides[0], let height = sides[1], min(width, height) > 0 else { return nil }
            return min(width, height)
        }.max()
    }

    /// `value` as an address: its character references resolved, then what a browser drops from one taken out, which is
    /// spaces at its ends and line breaks anywhere.
    private static func address(_ value: [UInt8]) -> String {
        var text: [UInt8] = [], at = 0
        while at < value.count {
            if value[at] == UInt8(ascii: "&"), let (character, length) = reference(value[at...]) {
                text += Array(String(character).utf8)
                at += length
            } else {
                text.append(value[at])
                at += 1
            }
        }
        text.removeAll { $0 == 0x09 || $0 == 0x0A || $0 == 0x0D }
        guard let first = text.firstIndex(where: { $0 > 0x20 }), let last = text.lastIndex(where: { $0 > 0x20 })
        else { return "" }
        return String(decoding: text[first...last], as: UTF8.self)
    }

    /// The character that a reference at the start of `value`, such as `&amp;` or `&#x2F;`, stands for, and the bytes it
    /// takes. Nil for any other name, which an address has no use for, and for a plain `&`.
    private static func reference(_ value: ArraySlice<UInt8>) -> (Unicode.Scalar, Int)? {
        guard let end = value.prefix(10).firstIndex(of: UInt8(ascii: ";")) else { return nil }
        let name = String(decoding: value[(value.startIndex + 1)..<end], as: UTF8.self), length = end - value.startIndex + 1
        if name.hasPrefix("#") {
            let isHex = name.hasPrefix("#x") || name.hasPrefix("#X")
            return UInt32(name.dropFirst(isHex ? 2 : 1), radix: isHex ? 16 : 10).flatMap(Unicode.Scalar.init)
                .map { ($0, length) }
        }
        let named: [String: Unicode.Scalar] = ["amp": "&", "quot": "\"", "apos": "'", "lt": "<", "gt": ">"]
        return named[name].map { ($0, length) }
    }
}
