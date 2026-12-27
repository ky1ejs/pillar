import CoreGraphics
import Foundation

/// The logo a company publishes for mail apps, an SVG file from any host, read by the app itself (decision 0135). It
/// takes a short list of elements, attributes and path commands, and refuses the whole file for anything else, so
/// nothing in one can run, load or name another file. Every cost a file can cause has a bound here.
struct CompanyLogoFile {
    /// The drawing's width and height in pixels, whatever size the file claims.
    static let side = 120
    static let byteLimit = 128 * 1024
    static let elementLimit = 2_000
    static let depthLimit = 32
    /// The most numbers in all of a file's paths and polygons together, each `z` counted as one. The time to
    /// fill one path grows with their square, and nothing can stop a fill once it has begun.
    static let numberLimit = 10_000
    /// The most characters in one number. Reading one of 100,000 digits is slow.
    private static let numberLength = 40
    /// The farthest a point may be from the drawing's corner, in its pixels.
    private static let reach = 100 * Double(side)
    /// Checked at every element, path command and shape. The longest step between two checks, filling one path of
    /// `numberLimit` numbers, took 0.8 seconds at most (decision 0135).
    static let timeLimit = Duration.seconds(2)
    /// How many lines each curve is drawn as. The system's own can take many seconds to fill where they cross.
    private static let curveLines = 16
    /// The shapes are filled this many times as large, with no smoothing of their edges, which is slow in the same
    /// way. Scaling the whole down smooths them.
    private static let scale = 4

    private let shapes: [Shape]
    private let deadline: ContinuousClock.Instant

    /// One filled outline, in the drawing's pixels.
    private struct Shape {
        let path: CGPath, color: CGColor, rule: CGPathFillRule
    }

    /// Nil unless every part of the file is one the reader knows, within the bounds and `timeLimit`, which also counts
    /// for `image`.
    init?(_ data: Data, timeLimit: Duration = timeLimit) {
        deadline = .now + timeLimit
        guard let markup = Self.markup(data) else { return nil }
        let elements = Elements(deadline: deadline)
        let parser = XMLParser(data: markup)
        // Already the default. `markup` has refused every way to declare an entity too.
        parser.shouldResolveExternalEntities = false
        parser.delegate = elements
        guard parser.parse(), !elements.isRefused else { return nil }
        shapes = elements.shapes
    }

    /// The file without its byte order mark and XML declaration, so that the system's parser sees only elements, text
    /// and comments in UTF-8. Nil for a DOCTYPE, which is where entities are declared, a processing instruction, a
    /// CDATA section or any encoding other than UTF-8.
    private static func markup(_ data: Data) -> Data? {
        guard data.count <= byteLimit, var text = String(validating: data, as: UTF8.self) else { return nil }
        if text.unicodeScalars.first == "\u{FEFF}" { text.unicodeScalars.removeFirst() }
        if text.hasPrefix("<?xml") {
            let declaration = /<\?xml\s+version\s*=\s*["']1\.0["'](\s+encoding\s*=\s*["'][Uu][Tt][Ff]-8["'])?(\s+standalone\s*=\s*["'](yes|no)["'])?\s*\?>/
            guard let match = text.prefixMatch(of: declaration) else { return nil }
            text.removeSubrange(match.range)
        }
        let bytes = Array(text.utf8)
        for (index, byte) in bytes.enumerated() {
            // UTF-16 has a zero byte in each ASCII character.
            if byte < 0x20, ![0x09, 0x0A, 0x0D].contains(byte) { return nil }
            guard byte == UInt8(ascii: "<") else { continue }
            let next = bytes[(index + 1)...].prefix(3)
            if next.first == UInt8(ascii: "?") { return nil }
            if next.first == UInt8(ascii: "!"), !next.elementsEqual("!--".utf8) { return nil }
        }
        return Data(bytes)
    }

    /// The drawing on white. Nil once the time is up, and when nothing of it can be seen there.
    func image() -> CGImage? {
        let side = Self.side
        guard let large = Self.canvas(side: side * Self.scale), let small = Self.canvas(side: side) else { return nil }
        large.setShouldAntialias(false)
        large.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        large.fill(CGRect(x: 0, y: 0, width: large.width, height: large.height))
        large.scaleBy(x: CGFloat(Self.scale), y: CGFloat(Self.scale))
        for shape in shapes {
            guard ContinuousClock.now < deadline else { return nil }
            large.setFillColor(shape.color)
            large.addPath(shape.path)
            large.fillPath(using: shape.rule)
        }
        guard ContinuousClock.now < deadline, let drawing = large.makeImage() else { return nil }
        // At this quality each pixel is the average of the pixels it covers. `high` adds halos at the edges.
        small.interpolationQuality = .medium
        small.draw(drawing, in: CGRect(x: 0, y: 0, width: side, height: side))
        guard let pixels = small.data else { return nil }
        // Each fourth byte is unused.
        let isBlank = UnsafeRawBufferPointer(start: pixels, count: side * side * 4).enumerated()
            .allSatisfy { $0.offset % 4 == 3 || $0.element == 0xFF }
        return isBlank ? nil : small.makeImage()
    }

    /// A square of `side` pixels in 8-bit colour, with no transparency.
    private static func canvas(side: Int) -> CGContext? {
        CGColorSpace(name: CGColorSpace.sRGB).flatMap {
            CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4, space: $0,
                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        }
    }

    // MARK: Elements

    /// Takes the elements as the system's parser finds them, and stops it at the first the reader doesn't know.
    private final class Elements: NSObject, XMLParserDelegate {
        private(set) var shapes: [Shape] = []
        private(set) var isRefused = false

        private let deadline: ContinuousClock.Instant
        private var frame: Frame?
        /// The elements open now, outermost first.
        private var open: [Element] = []
        private var elementCount = 0
        private var numbersLeft = numberLimit

        /// An open element, with the fill its children inherit.
        private struct Element {
            enum Kind { case container, shape, text }
            var kind = Kind.container
            var isDrawn = true
            /// Nil for `none`.
            var color: CGColor? = CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)
            var rule = CGPathFillRule.winding
        }

        private static let common: Set = ["id", "class", "xml:space"]
        private static let paint: Set = ["fill", "fill-rule"]
        /// Every element taken, with the attributes it may have besides `common`.
        private static let attributes: [String: Set<String>] = [
            "svg": paint.union([
                "xmlns", "xmlns:xlink", "version", "baseProfile", "viewBox", "x", "y", "width", "height",
            ]),
            "g": paint, "defs": [], "title": [], "desc": [],
            "path": paint.union(["d"]), "polygon": paint.union(["points"]),
            "rect": paint.union(["x", "y", "width", "height"]),
        ]

        init(deadline: ContinuousClock.Instant) { self.deadline = deadline }

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                    attributes: [String: String]) {
            guard !isRefused else { return }
            elementCount += 1
            if elementCount <= elementLimit, open.count < depthLimit, ContinuousClock.now < deadline,
               let element = element(name, attributes) {
                open.append(element)
            } else {
                isRefused = true
                parser.abortParsing()
            }
        }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            _ = open.popLast()
        }

        /// The element `name` begins, its shape kept if it has one. Nil refuses the file.
        private func element(_ name: String, _ attributes: [String: String]) -> Element? {
            guard let known = Self.attributes[name], (name == "svg") == open.isEmpty,
                  attributes.allSatisfy({ known.union(Self.common).contains($0.key) && !$0.value.lowercased().contains("url(") })
            else { return nil }
            var element = open.last ?? Element()
            // A shape may hold its own title and description, and those hold only text.
            let isText = name == "title" || name == "desc"
            guard element.kind == .container || (element.kind == .shape && isText) else { return nil }

            switch attributes["fill"] {
            case nil: break
            case "none": element.color = nil
            case let fill?:
                guard let color = Self.color(fill) else { return nil }
                element.color = color
            }
            switch attributes["fill-rule"] {
            case nil: break
            case "nonzero": element.rule = .winding
            case "evenodd": element.rule = .evenOdd
            default: return nil
            }

            let path: CGPath?
            switch name {
            case "svg":
                guard let frame = Self.frame(attributes) else { return nil }
                self.frame = frame
                return element
            case "g":
                return element
            case "defs":
                // Its shapes are for others to use, and nothing here can.
                element.isDrawn = false
                return element
            case "title", "desc":
                element.kind = .text
                return element
            case "rect": path = rect(attributes)
            case "polygon": path = outline(attributes["points"] ?? "") { $0.polygon() }
            default: path = outline(attributes["d"] ?? "") { $0.path() }
            }
            guard let path else { return nil }
            element.kind = .shape
            if element.isDrawn, let color = element.color {
                shapes.append(Shape(path: path, color: color, rule: element.rule))
            }
            return element
        }

        /// The root's own checks, and where its `viewBox` puts the drawing.
        private static func frame(_ attributes: [String: String]) -> Frame? {
            guard attributes["xmlns"] == "http://www.w3.org/2000/svg",
                  ["http://www.w3.org/1999/xlink", nil].contains(attributes["xmlns:xlink"]),
                  // Not used, and still not to be nonsense.
                  ["x", "y", "width", "height"].allSatisfy({ attributes[$0].map(isLength) ?? true })
            else { return nil }
            return attributes["viewBox"].flatMap(Frame.init(viewBox:))
        }

        private static func isLength(_ text: String) -> Bool {
            var text = Characters(text)
            text.skipSpaces()
            guard text.number() != nil else { return false }
            return ["", "px", "pt", "pc", "in", "cm", "mm", "em", "ex", "%"].contains(text.rest)
        }

        private func rect(_ attributes: [String: String]) -> CGPath? {
            var values: [Double] = []
            for name in ["x", "y", "width", "height"] {
                var text = Characters(attributes[name] ?? "0")
                text.skipSpaces()
                guard let value = text.number(), ["", "px"].contains(text.rest) else { return nil }
                values.append(value)
            }
            guard values[2] >= 0, values[3] >= 0, let start = frame?.point(values[0], values[1]),
                  let end = frame?.point(values[0] + values[2], values[1] + values[3]) else { return nil }
            return CGPath(rect: CGRect(
                x: start.x, y: end.y, width: end.x - start.x, height: start.y - end.y), transform: nil)
        }

        /// What `read` makes of `text`, its numbers taken from those the file has left.
        private func outline(_ text: String, _ read: (inout Outline) -> Bool) -> CGPath? {
            guard let frame else { return nil }
            var outline = Outline(text: Characters(text), frame: frame, deadline: deadline, numbersLeft: numbersLeft)
            guard read(&outline) else { return nil }
            numbersLeft = outline.numbersLeft
            return outline.drawn
        }

        /// Nil for any way to write a colour that the reader doesn't know.
        private static func color(_ text: String) -> CGColor? {
            var digits: Substring
            switch text {
            case "black": digits = "000000"
            case "white": digits = "ffffff"
            default:
                guard text.hasPrefix("#") else { return nil }
                digits = text.dropFirst()
            }
            if digits.utf8.count == 3 { digits = Substring(digits.flatMap { [$0, $0] }) }
            guard digits.utf8.count == 6, digits.allSatisfy({ $0.isASCII && $0.isHexDigit }),
                  let value = Int(digits, radix: 16) else { return nil }
            func part(_ shift: Int) -> CGFloat { CGFloat(value >> shift & 0xFF) / 255 }
            return CGColor(srgbRed: part(16), green: part(8), blue: part(0), alpha: 1)
        }
    }

    // MARK: Outlines

    /// Puts the `viewBox` in the middle of the drawing, as large as fits. The drawing's y axis points up.
    private struct Frame {
        private let scale: Double, left: Double, top: Double

        init?(viewBox text: String) {
            var text = Characters(text)
            text.skipSpaces()
            guard let x = text.number(), let y = text.number(afterSeparator: true),
                  let width = text.number(afterSeparator: true), let height = text.number(afterSeparator: true),
                  text.rest.isEmpty, width > 0, height > 0 else { return nil }
            let side = Double(CompanyLogoFile.side)
            scale = side / max(width, height)
            left = (side - width * scale) / 2 - x * scale
            top = (side - height * scale) / 2 - y * scale
            guard scale > 0, scale.isFinite, left.isFinite, top.isFinite else { return nil }
        }

        /// Nil for a point out of `reach`, as one that isn't finite is.
        func point(_ x: Double, _ y: Double) -> CGPoint? {
            let x = x * scale + left, y = y * scale + top
            guard abs(x) <= reach, abs(y) <= reach else { return nil }
            return CGPoint(x: x, y: Double(side) - y)
        }
    }

    /// Reads a path's commands or a polygon's points.
    private struct Outline {
        var text: Characters
        let frame: Frame
        let deadline: ContinuousClock.Instant
        var numbersLeft: Int
        let drawn = CGMutablePath()

        /// The `count` numbers of one command, the first after a separator if `isRepeat`. Nil if there aren't as many, or
        /// too many in all.
        private mutating func numbers(_ count: Int, isRepeat: Bool) -> [Double]? {
            numbersLeft -= max(count, 1)
            guard numbersLeft >= 0, ContinuousClock.now < deadline else { return nil }
            var numbers: [Double] = []
            for index in 0..<count {
                guard let number = text.number(afterSeparator: isRepeat || index > 0) else { return nil }
                numbers.append(number)
            }
            return numbers
        }

        /// Whether the whole text is pairs of numbers.
        mutating func polygon() -> Bool {
            text.skipSpaces()
            while text.next != nil {
                guard let pair = numbers(2, isRepeat: !drawn.isEmpty), let point = frame.point(pair[0], pair[1])
                else { return false }
                if drawn.isEmpty { drawn.move(to: point) } else { drawn.addLine(to: point) }
                text.skipSpaces()
            }
            if !drawn.isEmpty { drawn.closeSubpath() }
            return true
        }

        /// Whether the whole text is commands the reader knows, the first of them a move.
        mutating func path() -> Bool {
            /// Where the pen is and where its subpath began, in the file's own units.
            var pen = (x: 0.0, y: 0.0), start = pen
            var isClosed = false
            text.skipSpaces()
            while let letter = text.next {
                text.skip()
                guard !drawn.isEmpty || letter == UInt8(ascii: "M") || letter == UInt8(ascii: "m") else { return false }
                let isRelative = letter >= UInt8(ascii: "a"), command = Character(UnicodeScalar(letter | 0x20))
                guard letter < 0x80, let count = ["m": 2, "l": 2, "h": 1, "v": 1, "c": 6, "q": 4, "z": 0][command]
                else { return false }
                if command == "z" {
                    guard numbers(count, isRepeat: false) != nil else { return false }
                    drawn.closeSubpath()
                    pen = start
                    isClosed = true
                    text.skipSpaces()
                    continue
                }
                var isRepeat = false
                repeat {
                    text.skipSpaces()
                    guard let numbers = numbers(count, isRepeat: isRepeat) else { return false }
                    let origin = isRelative ? pen : (x: 0, y: 0)
                    switch command {
                    case "h": pen.x = origin.x + numbers[0]
                    case "v": pen.y = origin.y + numbers[0]
                    default: pen = (origin.x + numbers[count - 2], origin.y + numbers[count - 1])
                    }
                    guard let end = frame.point(pen.x, pen.y) else { return false }
                    var controls: [CGPoint] = []
                    for index in stride(from: 0, to: count - 2, by: 2) {
                        guard let point = frame.point(origin.x + numbers[index], origin.y + numbers[index + 1])
                        else { return false }
                        controls.append(point)
                    }
                    if command == "m", !isRepeat {
                        drawn.move(to: end)
                        start = pen
                    } else {
                        if isClosed, let point = frame.point(start.x, start.y) { drawn.move(to: point) }
                        if controls.isEmpty { drawn.addLine(to: end) } else { addCurve(to: end, by: controls) }
                    }
                    isClosed = false
                    isRepeat = true
                    text.skipSpaces()
                } while text.isAtNumberOrComma
            }
            return true
        }

        /// A curve with one or two control points, as lines between points along it.
        private func addCurve(to end: CGPoint, by controls: [CGPoint]) {
            let points = [drawn.currentPoint] + controls + [end]
            for step in 1..<curveLines {
                let part = CGFloat(step) / CGFloat(curveLines)
                // De Casteljau: between each point and the next, until one is left.
                var between = points
                while between.count > 1 {
                    between = zip(between, between.dropFirst()).map {
                        CGPoint(x: $0.x + ($1.x - $0.x) * part, y: $0.y + ($1.y - $0.y) * part)
                    }
                }
                drawn.addLine(to: between[0])
            }
            drawn.addLine(to: end)
        }
    }

    /// A text read byte by byte, as SVG writes numbers in it.
    private struct Characters {
        private let bytes: [UInt8]
        private var at = 0

        init(_ text: String) { bytes = Array(text.utf8) }

        var next: UInt8? { at < bytes.count ? bytes[at] : nil }
        /// What is left, without the spaces around it.
        var rest: String { String(decoding: bytes[at...], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) }
        var isAtNumberOrComma: Bool { next.map { Self.digits.contains($0) || "+-.,".utf8.contains($0) } ?? false }

        private static let digits = UInt8(ascii: "0")...UInt8(ascii: "9")

        mutating func skip() { at += 1 }

        mutating func skipSpaces() {
            while let next, [0x20, 0x09, 0x0A, 0x0D].contains(next) { at += 1 }
        }

        private mutating func skip(_ characters: String) -> Bool {
            guard let next, characters.utf8.contains(next) else { return false }
            at += 1
            return true
        }

        private mutating func skipDigits() -> Int {
            let start = at
            while let next, Self.digits.contains(next) { at += 1 }
            return at - start
        }

        /// The number here, after spaces and at most one comma if `afterSeparator`. Nil if there is none, or it is too
        /// long or not finite.
        mutating func number(afterSeparator: Bool = false) -> Double? {
            if afterSeparator {
                skipSpaces()
                if skip(",") { skipSpaces() }
            }
            let start = at
            _ = skip("+-")
            var digits = skipDigits()
            if skip(".") { digits += skipDigits() }
            guard digits > 0 else { return nil }
            let end = at
            // An `e` with no digits after it isn't part of the number.
            if skip("eE") {
                _ = skip("+-")
                if skipDigits() == 0 { at = end }
            }
            guard at - start <= numberLength,
                  let number = Double(String(decoding: bytes[start..<at], as: UTF8.self)), number.isFinite
            else { return nil }
            return number
        }
    }
}
