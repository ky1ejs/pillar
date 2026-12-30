import Compression
import CoreGraphics
import Foundation

/// The logo a company publishes for mail apps, an SVG file from any host, read by the app itself (decisions 0135,
/// 0156, 0180 and 0185). It takes a short list of elements, attributes and path commands, and refuses the whole file for
/// anything else, so nothing in one can run, load or name another file. Every cost a file can cause has a bound here.
struct CompanyLogoFile {
    /// The drawing's width and height in pixels, whatever size the file claims.
    static let side = 120
    static let byteLimit = 128 * 1024
    static let elementLimit = 2_000
    static let depthLimit = 32
    /// The most numbers in all of a file's paths and polygons together, each `z` counted as one. The time to fill them
    /// grows with it.
    static let numberLimit = 10_000
    /// The most characters in one number. Reading one of 100,000 digits is slow.
    private static let numberLength = 40
    /// The farthest a point may be from the drawing's corner, in its pixels.
    private static let reach = 100 * Double(canvasSide)
    /// The most the parts of a point's or the origin's sum may come to, each counted as positive. Past it, adding a small
    /// number to a large one would lose enough of the small one to draw the shape in the wrong place.
    private static let sumLimit = 1e6 * reach
    /// The most lines all of a file's outlines are drawn as together. 10,000 numbers of `Q` give 320,000 at most. A `T`
    /// needs half as many numbers for a curve, and a circle none, so `numberLimit` alone doesn't bound them.
    static let lineLimit = 350_000
    /// The most processor time the reading and the drawing may take together (decision 0170). Checked at every element,
    /// path command and transform, and at every row of the drawing.
    static let timeLimit = Duration.seconds(2)
    /// How far a curve's lines may be from it, in the canvas's pixels: a sixteenth of one of the drawing's.
    private static let curveError = 0.25
    /// The most lines one curve is drawn as, which bounds the time to fill it. Only a curve far larger than the drawing
    /// needs more for `curveError`. A quarter of an ellipse counts as one curve.
    private static let curveLineLimit = 128
    /// The shapes are filled this many times as large, each pixel wholly in or out. Scaling the whole down smooths the
    /// edges.
    private static let scale = 4
    private static let canvasSide = side * scale
    /// The most stops one gradient may have. A search among them looks at 8 at most.
    static let stopLimit = 128
    /// What a gradient, and a stroke, count as among the file's lines, since either adds to a row's work. A row looks at each
    /// line once. For a gradient it looks at up to 8 stops for each pixel, and works out where the pixel is, which takes about
    /// as long. For a stroke it writes the pixels of the stroke and of the layer it may need.
    static let gradientLines = 16 * canvasSide, strokeLines = 3 * canvasSide

    /// What is drawn, in order.
    private let steps: [Step]
    /// What the shapes are cut by, each after the one around it.
    private let clips: [Clip]
    private let gradients: [Gradient]
    /// What the reading left of the limit, for the drawing.
    private let workLeft: Duration

    /// A pixel's red, green, blue and opacity from 0 to 1, the first three already multiplied by the last.
    private typealias Pixel = SIMD4<Float>

    /// One filled outline, in the canvas's pixels.
    private struct Shape {
        let lines: [Line]
        /// With a gradient, white: only its opacity counts.
        let color: Pixel
        /// In `gradients`.
        let gradient: Int?
        let isEvenOdd: Bool
        /// The innermost of the clips it is within, in `clips`.
        let clip: Int?
        let top: Int, bottom: Int

        init(lines: [Line], color: Pixel, gradient: Int? = nil, isEvenOdd: Bool, clip: Int?) {
            (self.lines, self.color, self.gradient) = (lines, color, gradient)
            (self.isEvenOdd, self.clip) = (isEvenOdd, clip)
            top = lines.map(\.top).min() ?? 0
            bottom = lines.map(\.bottom).max() ?? 0
        }
    }

    /// A rectangle that cuts what is drawn within it, turned or slanted as its element is, in the canvas's pixels.
    private struct Clip {
        /// Its sides. No more than two of them cross a row, since a rectangle has no dents.
        let lines: [Line]
        /// The clip around it, which cuts too.
        let outer: Int?

        /// The columns of `row` inside its sides.
        func columns(_ row: Int) -> Range<Int> {
            var first = canvasSide, last = 0
            for line in lines where line.top <= row && row < line.bottom {
                let column = line.column(row)
                (first, last) = (min(first, column), max(last, column))
            }
            return first < last ? first..<last : 0..<0
        }
    }

    /// The colours of a gradient, for each pixel.
    private struct Gradient {
        enum Spread { case pad, reflect, `repeat` }
        struct Stop {
            /// From 0 to 1, and no less than the one before.
            let offset: Double
            /// Not multiplied by its opacity, the last part: the four change between stops each on their own.
            let color: Pixel
        }

        /// At least one.
        let stops: [Stop]
        let spread: Spread
        /// From the canvas to where a linear gradient goes from 0 to 1 along `x`, and a radial one is the circle of radius 1
        /// around 0, 0.
        let toUnits: Map
        /// Where a radial gradient starts from, inside its circle. Nil for a linear one.
        let focus: (x: Double, y: Double)?

        /// Puts the colours of `columns` of `row` over the pixels of `layer`, faded by `opacity`.
        func paint(_ row: Int, _ columns: Range<Int>, on layer: UnsafeMutablePointer<Pixel>, opacity: Float) {
            // Counted one by one, as in `fill`.
            var looks = 0
            defer { CompanyLogoFile.count(columns.count + looks) }
            stops.withUnsafeBufferPointer { stops in
                for column in columns {
                    let place = place(Double(column) + 0.5, Double(row) + 0.5)
                    // How many stops are at or before it.
                    var low = 0, high = stops.count
                    while low < high {
                        looks &+= 1
                        let middle = (low + high) / 2
                        if stops[middle].offset <= place { low = middle + 1 } else { high = middle }
                    }
                    var color = stops[max(low - 1, 0)].color
                    if low > 0, low < stops.count {
                        let from = stops[low - 1].offset, part = (place - from) / (stops[low].offset - from)
                        color += (stops[low].color - color) * Float(part)
                    }
                    let shown = color.w * opacity
                    color *= shown
                    color.w = shown
                    layer[column] = color + layer[column] * (1 - shown)
                }
            }
        }

        /// How far along the gradient a point of the canvas is: from 0 to 1, or for `pad` also outside them.
        private func place(_ x: Double, _ y: Double) -> Double {
            let point = toUnits.unchecked(x, y)
            var place = point.x
            if let focus {
                // On the way from the focus through the point to the circle.
                let (x, y) = (point.x - focus.x, point.y - focus.y), along = x * focus.x + y * focus.y
                let room = 1 - focus.x * focus.x - focus.y * focus.y
                place = (along + (along * along + room * (x * x + y * y)).squareRoot()) / room
            }
            return switch spread {
            case .pad: place
            case .repeat: place - place.rounded(.down)
            case .reflect: abs(place - 2 * (place / 2).rounded())
            }
        }
    }

    /// `opacity` on a group applies to the group drawn as a whole, so what overlaps in it doesn't show through. Its
    /// shapes are drawn on a layer of their own, which is then put on the one below.
    private enum Step {
        case shape(Shape), beginLayer, endLayer(opacity: Float)

        /// The same, seen through `opacity` more.
        func faded(_ opacity: Float) -> Step {
            switch self {
            case .shape(let shape):
                .shape(Shape(lines: shape.lines, color: shape.color * opacity, gradient: shape.gradient,
                             isEvenOdd: shape.isEvenOdd, clip: shape.clip))
            case .beginLayer: self
            case .endLayer(let own): .endLayer(opacity: own * opacity)
            }
        }
    }

    /// A limit on the processor time of the thread that makes it, which only that thread may check. Time in which the
    /// thread doesn't run, as while the app is suspended or the phone is busy, doesn't count.
    private struct Work {
        private let end: UInt64

        init(limit: Duration) { end = Self.done + UInt64(max(0, limit / .nanoseconds(1))) }

        /// The thread's processor time so far, in nanoseconds.
        private static var done: UInt64 { clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) }

        var left: Duration { .nanoseconds(max(0, Int64(end) - Int64(Self.done))) }

        var isOver: Bool {
            #if DEBUG
            if CompanyLogoFile.onCheck?() == true { return true }
            #endif
            return Self.done >= end
        }
    }

    #if DEBUG
    /// For tests: called on the reading thread at each check of the limit, where it can hold the thread. True ends the
    /// limit there.
    @TaskLocal static var onCheck: (@Sendable () -> Bool)?
    /// For tests: called with each part of the work between two checks, as `count` has it.
    @TaskLocal static var onWork: (@Sendable (Int) -> Void)?
    #endif

    /// Tells a test of work done: lines made, lines looked at to fill a row, or pixels written.
    private static func count(_ work: Int) {
        #if DEBUG
        onWork?(work)
        #endif
    }

    /// Nil unless every part of the file is one the reader knows, within the bounds and `timeLimit`, which also counts
    /// for `image`. All of it runs on the caller's thread, the system's parser included.
    init?(_ data: Data, timeLimit: Duration = timeLimit) {
        let work = Work(limit: timeLimit)
        guard let data = Self.unpacked(data), let markup = Self.markup(data) else { return nil }
        let elements = Elements(work: work)
        let parser = XMLParser(data: markup)
        // Already the default. `markup` has refused every way to declare an entity too.
        parser.shouldResolveExternalEntities = false
        parser.delegate = elements
        guard parser.parse(), !elements.isRefused, let clips = elements.clips(),
              let gradients = elements.gradients() else { return nil }
        (steps, self.clips, self.gradients, workLeft) = (elements.steps, clips, gradients, work.left)
    }

    /// What a gzip file holds, or `data` itself if it isn't one. Nil if that is more than `byteLimit`, past which no more than one
    /// byte is unpacked, or not as long as the file says.
    private static func unpacked(_ data: Data) -> Data? {
        guard data.starts(with: [0x1F, 0x8B]) else { return data }
        guard data.count <= byteLimit else { return nil }
        let bytes = [UInt8](data)
        // Ten bytes, then what the flags say there is, the packed bytes, their checksum and their length once unpacked.
        guard bytes.count > 18, bytes[2] == 8, bytes[3] < 0x20 else { return nil }
        var start = 10
        if bytes[3] & 4 != 0 { start += 2 + Int(bytes[10]) + Int(bytes[11]) << 8 }
        // A name and a comment, each up to a zero.
        for flag in [8, 16] as [UInt8] where bytes[3] & flag != 0 {
            guard let end = bytes.dropFirst(start).firstIndex(of: 0) else { return nil }
            start = end + 1
        }
        if bytes[3] & 2 != 0 { start += 2 }
        let end = bytes.count - 8
        guard start < end else { return nil }
        let length = bytes[(end + 4)...].reversed().reduce(0) { $0 << 8 | Int($1) }
        guard length <= byteLimit else { return nil }
        let unpacked = [UInt8](unsafeUninitializedCapacity: byteLimit + 1) { buffer, count in
            count = bytes[start..<end].withUnsafeBufferPointer { packed in
                guard let from = packed.baseAddress, let to = buffer.baseAddress else { return 0 }
                return compression_decode_buffer(to, buffer.count, from, packed.count, nil, COMPRESSION_ZLIB)
            }
        }
        // Cut short, damaged or with more after it, the lengths differ. The checksum isn't read: what it would catch is still only
        // a file the rest of the reader judges.
        return unpacked.count == length ? Data(unpacked) : nil
    }

    /// The file without its byte order mark and XML declaration, so that the system's parser sees only elements, text
    /// and comments in UTF-8. Nil for a DOCTYPE, which is where entities are declared, a processing instruction, a
    /// CDATA section, a name that isn't ASCII or any encoding other than UTF-8. A file may call itself ISO-8859-1 or
    /// US-ASCII if all of it is ASCII, which is the same bytes in UTF-8. The parser never sees what it calls itself. Text
    /// is compared as bytes or once it is known to be ASCII: to compare or hash one long run of combining marks as a
    /// `String` takes seconds.
    private static func markup(_ data: Data) -> Data? {
        guard data.count <= byteLimit, var text = String(validating: data, as: UTF8.self) else { return nil }
        if text.unicodeScalars.first == "\u{FEFF}" { text.unicodeScalars.removeFirst() }
        if text.utf8.starts(with: "<?xml".utf8) {
            let declaration = /<\?xml\s+version\s*=\s*["']1\.0["'](\s+encoding\s*=\s*["'](?<encoding>[A-Za-z0-9._-]+)["'])?(\s+standalone\s*=\s*["'](yes|no)["'])?\s*\?>/
            guard let match = text.prefixMatch(of: declaration.matchingSemantics(.unicodeScalar)) else { return nil }
            // The pattern takes only ASCII here, so this is each letter in lower case.
            let encoding = match.output.encoding.map { $0.utf8.map { $0 | 0x20 } } ?? Array("utf-8".utf8)
            let isASCII = ["iso-8859-1", "us-ascii"].contains { encoding.elementsEqual($0.utf8) }
            guard encoding.elementsEqual("utf-8".utf8) || (isASCII && data.allSatisfy { $0 < 0x80 }) else { return nil }
            text.removeSubrange(match.range)
        }
        let bytes = Array(text.utf8)
        // `quote` is the one around the attribute's value being read. Every `<` begins anew, since no value may hold one.
        var isTag = false, quote: UInt8?
        for (index, byte) in bytes.enumerated() {
            // UTF-16 has a zero byte in each ASCII character.
            if byte < 0x20, ![0x09, 0x0A, 0x0D].contains(byte) { return nil }
            if isTag, quote == nil {
                if byte >= 0x80 { return nil }
                if byte == UInt8(ascii: "'") || byte == UInt8(ascii: "\"") { quote = byte }
                if byte == UInt8(ascii: ">") { isTag = false }
            } else if byte == quote {
                quote = nil
            }
            guard byte == UInt8(ascii: "<") else { continue }
            let next = bytes[(index + 1)...].prefix(3)
            if next.first == UInt8(ascii: "?") { return nil }
            if next.first == UInt8(ascii: "!"), !next.elementsEqual("!--".utf8) { return nil }
            (isTag, quote) = (next.first != UInt8(ascii: "!"), nil)
        }
        return Data(bytes)
    }

    /// The drawing on white. Nil once the limit is reached, and when nothing of it can be seen there.
    func image() -> CGImage? {
        let side = Self.side, work = Work(limit: workLeft)
        guard let large = Self.canvas(side: Self.canvasSide, isFloat: true), let small = Self.canvas(side: side),
              let start = large.data else { return nil }
        let length = Self.canvasSide
        let canvas = start.bindMemory(to: Pixel.self, capacity: length * length)
        // One row for each group that can be open at once and is drawn on its own.
        let layers = UnsafeMutablePointer<Pixel>.allocate(capacity: length * Self.depthLimit)
        defer { layers.deallocate() }
        var crossings = Crossings(), open = [Range<Int>](repeating: 0..<Self.canvasSide, count: clips.count)
        for row in 0..<length {
            // Once a row is enough: one takes about a millisecond in the costliest file. Asking at each shape too made the
            // whole take up to 1.7 times as long.
            guard !work.isOver else { return nil }
            draw(row, on: canvas + row * length, layers, &crossings, &open)
        }
        guard !work.isOver, let drawing = large.makeImage() else { return nil }
        // At this quality each pixel is the average of the pixels it covers. `high` adds halos at the edges.
        small.interpolationQuality = .medium
        small.draw(drawing, in: CGRect(x: 0, y: 0, width: side, height: side))
        guard let pixels = small.data else { return nil }
        // Each fourth byte is unused.
        let isBlank = UnsafeRawBufferPointer(start: pixels, count: side * side * 4).enumerated()
            .allSatisfy { $0.offset % 4 == 3 || $0.element == 0xFF }
        return isBlank ? nil : small.makeImage()
    }

    /// For each column of a row, how much the winding number changes there, and a bit for each column a line crosses at.
    private struct Crossings {
        var turns = [Int](repeating: 0, count: canvasSide + 1)
        var columns = [UInt64](repeating: 0, count: canvasSide / 64 + 1)
    }

    /// Draws one row of the whole drawing on `canvas`, with `layers` for its groups. `open` gets the columns that each clip
    /// leaves open.
    private func draw(_ row: Int, on canvas: UnsafeMutablePointer<Pixel>, _ layers: UnsafeMutablePointer<Pixel>,
                      _ crossings: inout Crossings, _ open: inout [Range<Int>]) {
        let length = Self.canvasSide
        for (index, clip) in clips.enumerated() {
            Self.count(clip.lines.count)
            open[index] = clip.columns(row).clamped(to: clip.outer.map { open[$0] } ?? 0..<length)
        }
        // How many layers are open.
        var depth = 0, layer = canvas
        Self.set(.one, at: canvas, count: length)
        for step in steps {
            switch step {
            case .shape(let shape):
                guard shape.top <= row, row < shape.bottom else { continue }
                let columns = shape.clip.map { open[$0] } ?? 0..<length
                if !columns.isEmpty { fill(shape, row, columns, on: layer, &crossings) }
            case .beginLayer:
                layer = layers + depth * length
                depth += 1
                Self.set(.zero, at: layer, count: length)
            case .endLayer(let opacity):
                depth -= 1
                let below = depth == 0 ? canvas : layer - length
                Self.count(length)
                for column in 0..<length {
                    let pixel = layer[column] * opacity
                    below[column] = pixel + below[column] * (1 - pixel.w)
                }
                layer = below
            }
        }
    }

    /// Fills `columns` of one row of `shape`: a pixel is in it if its centre is. The app does this itself because
    /// nothing can stop the system's own fill, which takes many seconds for some small files. Here a row costs no more than a
    /// look at each line and a write to each pixel, whatever the shape.
    private func fill(_ shape: Shape, _ row: Int, _ columns: Range<Int>, on layer: UnsafeMutablePointer<Pixel>,
                      _ crossings: inout Crossings) {
        // Counted one by one, so that a second look counts too. A Release build drops it with `count`.
        var looks = 0
        defer { Self.count(looks) }
        for line in shape.lines {
            looks &+= 1
            guard line.top <= row && row < line.bottom else { continue }
            let column = line.column(row)
            crossings.turns[column] += line.turn
            crossings.columns[column / 64] |= 1 << UInt64(column % 64)
        }
        var winding = 0, start = 0
        for word in crossings.columns.indices {
            while crossings.columns[word] != 0 {
                let column = word * 64 + crossings.columns[word].trailingZeroBitCount
                crossings.columns[word] &= crossings.columns[word] - 1
                if shape.isEvenOdd ? !winding.isMultiple(of: 2) : winding != 0 {
                    let painted = (start..<column).clamped(to: columns)
                    if let gradient = shape.gradient {
                        gradients[gradient].paint(row, painted, on: layer, opacity: shape.color.w)
                    } else {
                        Self.paint(shape.color, at: layer + painted.lowerBound, count: painted.count)
                    }
                }
                winding += crossings.turns[column]
                crossings.turns[column] = 0
                start = column
            }
        }
    }

    /// Puts `color` over the pixels.
    private static func paint(_ color: Pixel, at start: UnsafeMutablePointer<Pixel>, count: Int) {
        if color.w == 1 {
            set(color, at: start, count: count)
        } else {
            self.count(count)
            for index in 0..<count { start[index] = color + start[index] * (1 - color.w) }
        }
    }

    private static func set(_ color: Pixel, at start: UnsafeMutablePointer<Pixel>, count: Int) {
        self.count(count)
        withUnsafePointer(to: color) { memset_pattern16(start, $0, count * MemoryLayout<Pixel>.stride) }
    }

    /// A square of `side` pixels with no transparency, each a `Pixel` if `isFloat` and else in 8-bit colour.
    private static func canvas(side: Int, isFloat: Bool = false) -> CGContext? {
        let format = CGImageAlphaInfo.noneSkipLast.rawValue
            | (isFloat ? CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder32Little.rawValue : 0)
        return CGColorSpace(name: CGColorSpace.sRGB).flatMap {
            CGContext(data: nil, width: side, height: side, bitsPerComponent: isFloat ? 32 : 8,
                      bytesPerRow: side * (isFloat ? MemoryLayout<Pixel>.stride : 4), space: $0, bitmapInfo: format)
        }
    }

    // MARK: Elements

    /// Takes the elements as the system's parser finds them, and stops it at the first the reader doesn't know.
    private final class Elements: NSObject, XMLParserDelegate {
        private(set) var steps: [Step] = []
        private(set) var isRefused = false

        private let work: Work
        /// What an `id` names.
        private enum Target {
            /// A `clipPath`, by the corners of its rectangle, where the root alone puts them.
            case clip([CGPoint])
            case gradient(GradientElement)
            /// Anything else, or more than one element.
            case other
        }
        /// By the bytes of the `id`, since text made for the purpose is slow to compare.
        private var targets: [[UInt8]: Target] = [:]
        /// Each `clip-path`, in the order of the file: the bytes of the `id` it names, where its element's units are, and the
        /// one around it. What it names may come later in the file.
        private var clipUses: [(id: [UInt8], map: Map, outer: Int?)] = []
        /// Each fill that names a gradient: the bytes of the `id`, where its shape's units are, and the box around the shape in
        /// them. What it names may come later in the file.
        private var gradientUses: [(id: [UInt8], map: Map, box: CGRect)] = []
        /// The `id` in every reference to a gradient, also one that colours nothing.
        private var gradientNames: [[UInt8]] = []
        /// The gradient whose stops are being read.
        private var gradient: GradientElement?
        private var rootMap: Map?
        /// The width and height of the root's `viewBox`.
        private var rootSize = (width: 0.0, height: 0.0)

        /// The elements open now, outermost first.
        private var open: [Element] = []
        private var elementCount = 0
        private var numbersLeft = numberLimit
        private var linesLeft = lineLimit
        /// The corners of the last outline read, if it is one rectangle.
        private var lastCorners: [CGPoint]?

        /// What an element says of a gradient. Nil, or not there, for what it leaves to `source` or to SVG's defaults.
        private struct GradientElement {
            let isRadial: Bool
            /// Whether its numbers are the shape's units, not parts of the box around it.
            var isInUnits: Bool?
            var transform: Map?
            var spread: Gradient.Spread?
            var lengths: [String: Length] = [:]
            var stops: [Gradient.Stop] = []
            /// The `id` of the gradient it takes the rest from.
            var source: [UInt8]?
        }

        private struct Length {
            /// From 0 to 1 for a percentage.
            let value: Double
            let isPart: Bool
        }

        private enum Paint { case none, color(SIMD3<Float>), gradient([UInt8]) }

        /// An open element, with what its children inherit.
        private struct Element {
            enum Kind { case container, clipPath, gradient, shape, text }
            var kind = Kind.container
            var isDrawn = true
            /// Where its units are on the canvas. Nil outside the root.
            var map: Map?
            var fill = Paint.color(.zero)
            /// Red, green and blue. Nil for `none`.
            var stroke: SIMD3<Float>?
            var strokeWidth = 1.0, strokeOpacity: Float = 1
            var isMitred = true, miterLimit = 4.0, isDashed = false
            var fillOpacity: Float = 1
            var isEvenOdd = false
            /// The innermost clip, in `clipUses`.
            var clip: Int?
            /// The element's own, which its children don't inherit.
            var opacity: Float = 1
            /// Where its steps begin, and how many shapes and layers they are, not counting those within a layer.
            var start = 0, drawn = 0
            /// The `id` of a `clipPath` or a gradient, and the corners of a clip's rectangle.
            var id: [UInt8]?, corners: [CGPoint]?
        }

        private static let shapes: Set = ["path", "polygon", "rect", "circle", "ellipse"]
        private static let common: Set = ["id", "class", "xml:space"]
        private static let paint: Set = [
            "fill", "fill-rule", "fill-opacity", "opacity", "stroke", "stroke-width", "stroke-opacity", "stroke-linejoin",
            "stroke-linecap", "stroke-miterlimit", "stroke-dasharray", "stroke-dashoffset",
        ]
        private static let gradient: Set = ["gradientUnits", "gradientTransform", "spreadMethod", "href", "xlink:href"]
        /// Where a gradient lies.
        private static let linear: Set = ["x1", "y1", "x2", "y2"], radial: Set = ["cx", "cy", "r", "fx", "fy"]
        private static let placed = paint.union(["transform", "clip-path"])
        /// Every element taken, with the attributes it may have besides `common`.
        private static let attributes: [String: Set<String>] = [
            "svg": paint.union([
                "xmlns", "xmlns:xlink", "version", "baseProfile", "viewBox", "x", "y", "width", "height",
            ]),
            "g": placed, "defs": [], "clipPath": ["clipPathUnits"], "title": [], "desc": [],
            "path": placed.union(["d"]), "polygon": placed.union(["points"]),
            "rect": placed.union(["x", "y", "width", "height"]),
            "linearGradient": gradient.union(linear), "radialGradient": gradient.union(radial),
            "stop": ["offset", "stop-color", "stop-opacity"],
            "circle": placed.union(["cx", "cy", "r"]), "ellipse": placed.union(["cx", "cy", "rx", "ry"]),
        ]

        init(work: Work) { self.work = work }

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                    attributes: [String: String]) {
            guard !isRefused else { return }
            elementCount += 1
            if elementCount <= elementLimit, open.count < depthLimit, !work.isOver,
               let element = element(name, attributes) {
                open.append(element)
            } else {
                isRefused = true
                parser.abortParsing()
            }
        }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            guard let element = open.popLast(), !isRefused else { return }
            if element.kind == .clipPath {
                guard let corners = element.corners else {
                    isRefused = true
                    return parser.abortParsing()
                }
                if let id = element.id { setTarget(id, .clip(corners)) }
            }
            if element.kind == .gradient, let gradient {
                guard !gradient.stops.isEmpty || gradient.source != nil else {
                    isRefused = true
                    return parser.abortParsing()
                }
                if let id = element.id { setTarget(id, .gradient(gradient)) }
            }
            guard element.kind == .container else { return }
            var drawn = element.drawn
            if element.opacity == 0 || drawn == 0 {
                steps.removeSubrange(element.start...)
                drawn = 0
            } else if element.opacity < 1 {
                if drawn == 1, let last = steps.popLast() {
                    // One shape or layer alone needs no other around it: fading it gives the same pixels.
                    steps.append(last.faded(element.opacity))
                    steps.remove(at: element.start)
                } else {
                    steps.append(.endLayer(opacity: element.opacity))
                }
                drawn = 1
            }
            if !open.isEmpty { open[open.count - 1].drawn += drawn }
        }

        private func setTarget(_ id: [UInt8], _ target: Target) { targets[id] = targets[id] == nil ? target : .other }

        /// The clips of the file, once it is read. Nil if one names anything but a single `clipPath`, or puts it out of reach,
        /// or there are too many lines.
        func clips() -> [Clip]? {
            guard !clipUses.isEmpty else { return [] }
            guard let toUnits = rootMap?.inverse else { return nil }
            var clips: [Clip] = []
            for use in clipUses {
                guard !work.isOver, case .clip(let corners)? = targets[use.id], let map = use.map.with(toUnits),
                      let lines = outline("", map, { $0.quadrilateral(corners) }) else { return nil }
                clips.append(Clip(lines: lines, outer: use.outer))
            }
            return clips
        }

        /// The gradients of the file's fills, once it is read. Nil if a reference names anything but a single gradient, or one is
        /// where rounding would show.
        func gradients() -> [Gradient]? {
            for id in gradientNames {
                guard case .gradient? = targets[id] else { return nil }
            }
            var gradients: [Gradient] = []
            for use in gradientUses {
                guard !work.isOver, case .gradient(let own)? = targets[use.id],
                      let gradient = gradient(own, use.map, use.box) else { return nil }
                gradients.append(gradient)
            }
            return gradients
        }

        /// `own` as it colours a shape with `box` around it, in units that `map` puts on the canvas.
        private func gradient(_ own: GradientElement, _ map: Map, _ box: CGRect) -> Gradient? {
            var source: GradientElement?
            if let id = own.source {
                // One step only, so there is no ring.
                guard case .gradient(let named)? = targets[id], named.source == nil else { return nil }
                source = named
            }
            let stops = own.stops.isEmpty ? source?.stops ?? [] : own.stops
            guard let last = stops.last else { return nil }
            let isInUnits = own.isInUnits ?? source?.isInUnits ?? false
            // The box's sides are 1 each.
            let whole = isInUnits ? rootSize : (width: 1, height: 1)
            func length(_ name: String, of whole: Double) -> Double? {
                let length = own.lengths[name] ?? (source?.isRadial == own.isRadial ? source?.lengths[name] : nil)
                return length.map { $0.isPart ? $0.value * whole : $0.value }
            }
            func solid(_ color: Pixel) -> Gradient {
                Gradient(stops: [.init(offset: 0, color: color)], spread: .pad, toUnits: Map(), focus: nil)
            }

            let units: Map, focus: (x: Double, y: Double)?
            if own.isRadial {
                let x = length("cx", of: whole.width) ?? whole.width / 2, y = length("cy", of: whole.height) ?? whole.height / 2
                let diagonal = ((whole.width * whole.width + whole.height * whole.height) / 2).squareRoot()
                let radius = length("r", of: diagonal) ?? diagonal / 2
                guard radius != 0 else { return solid(last.color) }
                let point = (x: ((length("fx", of: whole.width) ?? x) - x) / radius,
                             y: ((length("fy", of: whole.height) ?? y) - y) / radius)
                // The versions of SVG differ on a focus that isn't inside the circle.
                guard point.x * point.x + point.y * point.y < 0.99 else { return nil }
                (units, focus) = (Map(radius, 0, 0, radius, x, y), point)
            } else {
                let (x, y) = (length("x1", of: whole.width) ?? 0, length("y1", of: whole.height) ?? 0)
                let across = (length("x2", of: whole.width) ?? whole.width) - x, down = (length("y2", of: whole.height) ?? 0) - y
                guard across != 0 || down != 0 else { return solid(last.color) }
                (units, focus) = (Map(across, down, -down, across, x, y), nil)
            }
            var place = map
            if !isInUnits {
                // Too thin to see, and with a side of 0 there is no gradient.
                guard map.length(box.width, 0) > 0.001, map.length(0, box.height) > 0.001 else { return solid(.zero) }
                guard let boxed = place.with(Map(box.width, 0, 0, box.height, box.minX, box.minY)) else { return nil }
                place = boxed
            }
            guard let turned = place.with(own.transform ?? source?.transform ?? Map()),
                  let toUnits = turned.with(units)?.fromCanvas else { return nil }
            return Gradient(stops: stops, spread: own.spread ?? source?.spread ?? .pad, toUnits: toUnits, focus: focus)
        }

        /// The element `name` begins, its shape kept if it has one. Nil refuses the file.
        private func element(_ name: String, _ attributes: [String: String]) -> Element? {
            guard let known = Self.attributes[name]?.union(Self.common), (name == "svg") == open.isEmpty,
                  attributes.allSatisfy({ name, value in
                      // For the page's scripts, which nothing here runs.
                      name.utf8.starts(with: "data-".utf8)
                          // The name of a design tool's own parts. An element or attribute with that name refuses the file.
                          || (open.isEmpty && name.utf8.starts(with: "xmlns:".utf8) || known.contains(name))
                          && (name == "clip-path" || name == "fill" || !value.lowercased().utf8.contains("url(".utf8))
                          && (name == "id" || name == "class" || value.utf8.allSatisfy { $0 < 0x80 })
                  })
            else { return nil }
            var element = open.last ?? Element()
            // A shape may hold its own title and description, and those hold only text.
            let isText = name == "title" || name == "desc"
            switch element.kind {
            case .container: break
            case .clipPath:
                // One shape, which nothing else cuts.
                guard isText || Self.shapes.contains(name) && element.corners == nil && attributes["clip-path"] == nil
                else { return nil }
            case .gradient: guard isText || name == "stop" else { return nil }
            case .shape: guard isText else { return nil }
            case .text: return nil
            }
            guard name != "stop" || element.kind == .gradient else { return nil }
            let isInClipPath = element.kind == .clipPath
            let isGradient = name == "linearGradient" || name == "radialGradient"
            let id = attributes["id"].map { Array($0.utf8) }
            if let id, name != "clipPath", !isGradient { setTarget(id, .other) }
            (element.start, element.drawn, element.opacity) = (steps.count, 0, 1)

            switch attributes["fill"] {
            case nil: break
            case "none": element.fill = .none
            case let fill?:
                if let color = Self.color(fill) {
                    element.fill = .color(color)
                } else if let id = Self.reference(fill) {
                    element.fill = .gradient(id)
                    gradientNames.append(id)
                } else {
                    return nil
                }
            }
            guard readStroke(attributes, into: &element) else { return nil }
            switch attributes["fill-rule"] {
            case nil: break
            case "nonzero": element.isEvenOdd = false
            case "evenodd": element.isEvenOdd = true
            default: return nil
            }
            if let text = attributes["fill-opacity"] {
                guard let opacity = Self.opacity(text) else { return nil }
                element.fillOpacity = opacity
            }
            if let text = attributes["opacity"] {
                guard let opacity = Self.opacity(text) else { return nil }
                element.opacity = opacity
            }
            if let text = attributes["transform"] {
                guard let map = element.map?.transformed(by: text, work: work) else { return nil }
                element.map = map
            }
            if let text = attributes["clip-path"] {
                // In the element's own units, its transform included.
                guard let id = Self.reference(text), let map = element.map else { return nil }
                clipUses.append((id, map, element.clip))
                element.clip = clipUses.count - 1
            }

            // For a gradient, which may be a part of the box around the shape.
            var isFilledByGradient = false
            if case .gradient = element.fill { isFilledByGradient = element.isDrawn }
            let lines: [Line]?
            /// A rectangle's place and size.
            var sides: [Double]?
            switch name {
            case "svg":
                guard let (map, size) = Self.map(attributes) else { return nil }
                (element.map, rootMap, rootSize) = (map, map, size)
                if element.opacity < 1 { steps.append(.beginLayer) }
                return element
            case "g":
                if element.opacity < 1 { steps.append(.beginLayer) }
                return element
            case "defs":
                // Its shapes are for others to use, and nothing here can.
                element.isDrawn = false
                return element
            case "clipPath":
                guard ["userSpaceOnUse", nil].contains(attributes["clipPathUnits"]) else { return nil }
                // It is placed by what names it, not by what it is in.
                (element.kind, element.isDrawn, element.map) = (.clipPath, false, rootMap)
                // Only `clips()` knows where that is, and checks it there.
                element.map?.checksReach = false
                (element.id, element.corners) = (id, nil)
                return element
            case "linearGradient", "radialGradient":
                guard let gradient = gradient(isRadial: name == "radialGradient", attributes) else { return nil }
                (element.kind, element.id, self.gradient) = (.gradient, id, gradient)
                return element
            case "stop":
                guard let stop = Self.stop(attributes, after: gradient?.stops.last?.offset ?? 0),
                      gradient?.stops.count ?? 0 < stopLimit else { return nil }
                gradient?.stops.append(stop)
                element.kind = .text
                return element
            case "title", "desc":
                element.kind = .text
                return element
            case "rect":
                guard let box = Self.lengths(["x", "y", "width", "height"], attributes), box[2] >= 0, box[3] >= 0
                else { return nil }
                sides = box
                lines = outline("", element.map, hasBox: isFilledByGradient) {
                    $0.rect(x: box[0], y: box[1], width: box[2], height: box[3])
                }
            case "circle":
                guard let circle = Self.lengths(["cx", "cy", "r"], attributes), circle[2] >= 0 else { return nil }
                lines = outline("", element.map, hasBox: isFilledByGradient) {
                    $0.ellipse(x: circle[0], y: circle[1], radii: (circle[2], circle[2]))
                }
            case "ellipse":
                // The versions of SVG differ on what one radius alone means.
                guard (attributes["rx"] == nil) == (attributes["ry"] == nil),
                      let oval = Self.lengths(["cx", "cy", "rx", "ry"], attributes), oval[2] >= 0, oval[3] >= 0
                else { return nil }
                lines = outline("", element.map, hasBox: isFilledByGradient) {
                    $0.ellipse(x: oval[0], y: oval[1], radii: (oval[2], oval[3]))
                }
            case "polygon":
                lines = outline(attributes["points"] ?? "", element.map, hasBox: isFilledByGradient) { $0.polygon() }
            default:
                lines = outline(attributes["d"] ?? "", element.map, hasBox: isFilledByGradient) { $0.path() }
            }
            guard let lines else { return nil }
            element.kind = .shape
            if isInClipPath {
                guard let corners = lastCorners else { return nil }
                open[open.count - 1].corners = corners
            }
            guard element.isDrawn, element.opacity > 0 else { return element }
            var shapes: [Shape] = []
            func add(_ lines: [Line], _ color: SIMD3<Float>, _ opacity: Float, gradient: Int? = nil, isEvenOdd: Bool) {
                guard !lines.isEmpty, opacity > 0 else { return }
                shapes.append(Shape(lines: lines, color: Pixel(color, 1) * opacity, gradient: gradient, isEvenOdd: isEvenOdd,
                                    clip: element.clip))
            }
            switch element.fill {
            case .none: break
            case .color(let color): add(lines, color, element.fillOpacity, isEvenOdd: element.isEvenOdd)
            case .gradient(let id):
                linesLeft -= gradientLines
                guard linesLeft >= 0, let map = element.map, let box = lastBox else { return nil }
                gradientUses.append((id, map, box))
                add(lines, .one, element.fillOpacity, gradient: gradientUses.count - 1, isEvenOdd: element.isEvenOdd)
            }
            if let color = element.stroke, element.strokeWidth > 0, element.strokeOpacity > 0 {
                guard let sides, let lines = strokeLines(sides, element) else { return nil }
                add(lines, color, element.strokeOpacity, isEvenOdd: true)
            }
            if shapes.count > 1, element.opacity < 1 {
                // The stroke lies over half its width of the fill, which is hidden behind it.
                steps += [.beginLayer] + shapes.map(Step.shape) + [.endLayer(opacity: element.opacity)]
                open[open.count - 1].drawn += 1
            } else {
                steps += shapes.map { element.opacity < 1 ? .shape($0).faded(element.opacity) : .shape($0) }
                open[open.count - 1].drawn += shapes.count
            }
            return element
        }

        /// The outline of the stroke of a rectangle with `sides`: one larger by half the stroke's width all round, and one
        /// smaller, if there is room for it. Nil for corners that aren't sharp, and for dashes. Any other shape's needs the
        /// outline of a line along a path, which the reader doesn't make.
        private func strokeLines(_ sides: [Double], _ element: Element) -> [Line]? {
            // A corner of 90 degrees sticks out by the root of 2.
            guard element.isMitred, element.miterLimit >= 2.0.squareRoot(), !element.isDashed else { return nil }
            // Without both, SVG has no rectangle.
            guard sides[2] > 0, sides[3] > 0 else { return [] }
            linesLeft -= CompanyLogoFile.strokeLines
            let half = element.strokeWidth / 2, (x, y, width, height) = (sides[0], sides[1], sides[2], sides[3])
            return outline("", element.map) {
                $0.rect(x: x - half, y: y - half, width: width + 2 * half, height: height + 2 * half)
                    && (width <= 2 * half || height <= 2 * half
                        || $0.rect(x: x + half, y: y + half, width: width - 2 * half, height: height - 2 * half))
            }
        }

        /// What `attributes` say of strokes, whether or not anything is stroked. False for a value the reader doesn't know.
        private func readStroke(_ attributes: [String: String], into element: inout Element) -> Bool {
            if let text = attributes["stroke"] {
                element.stroke = Self.color(text)
                guard text == "none" || element.stroke != nil else { return false }
            }
            if attributes["stroke-width"] != nil {
                guard let width = Self.lengths(["stroke-width"], attributes)?[0], width >= 0 else { return false }
                element.strokeWidth = width
            }
            if let text = attributes["stroke-opacity"] {
                guard let opacity = Self.opacity(text) else { return false }
                element.strokeOpacity = opacity
            }
            if let join = attributes["stroke-linejoin"] {
                guard ["miter", "round", "bevel"].contains(join) else { return false }
                element.isMitred = join == "miter"
            }
            if let text = attributes["stroke-miterlimit"] {
                var text = Characters(text)
                text.skipSpaces()
                guard let limit = text.number(), text.rest.isEmpty, limit >= 1 else { return false }
                element.miterLimit = limit
            }
            // Of no effect where there are no ends.
            guard ["butt", "round", "square", nil].contains(attributes["stroke-linecap"]) else { return false }
            if let dashes = attributes["stroke-dasharray"] { element.isDashed = dashes != "none" }
            return true
        }

        /// A gradient's own attributes. Nil for a value the reader doesn't know.
        private func gradient(isRadial: Bool, _ attributes: [String: String]) -> GradientElement? {
            var gradient = GradientElement(isRadial: isRadial)
            switch attributes["gradientUnits"] {
            case nil: break
            case "objectBoundingBox": gradient.isInUnits = false
            case "userSpaceOnUse": gradient.isInUnits = true
            default: return nil
            }
            switch attributes["spreadMethod"] {
            case nil: break
            case "pad": gradient.spread = .pad
            case "reflect": gradient.spread = .reflect
            case "repeat": gradient.spread = .repeat
            default: return nil
            }
            if let text = attributes["gradientTransform"] {
                guard let map = Map().transformed(by: text, work: work) else { return nil }
                gradient.transform = map
            }
            if let text = attributes["href"] ?? attributes["xlink:href"] {
                guard attributes["href"] == nil || attributes["xlink:href"] == nil, text.utf8.first == UInt8(ascii: "#"),
                      let id = Self.reference("url(\(text))") else { return nil }
                gradient.source = id
                gradientNames.append(id)
            }
            for name in isRadial ? Self.radial : Self.linear {
                guard let text = attributes[name] else { continue }
                guard let length = Self.length(text), name != "r" || length.value >= 0 else { return nil }
                gradient.lengths[name] = length
            }
            return gradient
        }

        /// A stop no nearer the start than `least`, as SVG has it.
        private static func stop(_ attributes: [String: String], after least: Double) -> Gradient.Stop? {
            guard let offset = length(attributes["offset"] ?? "0", units: [""]), let color = color(attributes["stop-color"] ?? "black"),
                  let opacity = opacity(attributes["stop-opacity"] ?? "1") else { return nil }
            return Gradient.Stop(offset: max(min(max(offset.value, 0), 1), least), color: Pixel(color, opacity))
        }

        /// A number in one of `units`, or a percentage.
        private static func length(_ text: String, units: [String] = ["", "px"]) -> Length? {
            var text = Characters(text)
            text.skipSpaces()
            guard let value = text.number() else { return nil }
            let unit = text.rest
            if unit == "%" { return Length(value: value / 100, isPart: true) }
            return units.contains(unit) ? Length(value: value, isPart: false) : nil
        }

        /// The bytes of the `id` that `url(#id)` names. Nil for any other way to write it, and for an `id` with a character that
        /// would need quotes or an escape there.
        private static func reference(_ text: String) -> [UInt8]? {
            let bytes = Array(text.utf8), start = Array("url(#".utf8), end = UInt8(ascii: ")")
            guard bytes.starts(with: start), bytes.last == end else { return nil }
            let id = bytes.dropFirst(start.count).dropLast()
            let isPlain = id.allSatisfy { byte in
                (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
                    || (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte | 0x20) || "-_.:".utf8.contains(byte)
            }
            return isPlain && !id.isEmpty ? Array(id) : nil
        }

        /// The root's own checks, where its `viewBox` puts the drawing, or its `width` and `height` if it has none, and the size
        /// of that.
        private static func map(_ attributes: [String: String]) -> (Map, size: (width: Double, height: Double))? {
            guard attributes["xmlns"] == "http://www.w3.org/2000/svg",
                  ["http://www.w3.org/1999/xlink", nil].contains(attributes["xmlns:xlink"]),
                  // Not used, and still not to be nonsense.
                  ["x", "y", "width", "height"].allSatisfy({ attributes[$0].map(isLength) ?? true })
            else { return nil }
            var box = [0, 0, 0, 0.0]
            if let viewBox = attributes["viewBox"] {
                var text = Characters(viewBox)
                text.skipSpaces()
                for index in box.indices {
                    guard let number = text.number(afterSeparator: index > 0) else { return nil }
                    box[index] = number
                }
                guard text.rest.isEmpty else { return nil }
            } else {
                guard attributes["width"] != nil, attributes["height"] != nil,
                      let size = lengths(["width", "height"], attributes) else { return nil }
                box = [0, 0] + size
            }
            return Map(x: box[0], y: box[1], width: box[2], height: box[3]).map { ($0, (box[2], box[3])) }
        }

        private static func isLength(_ text: String) -> Bool {
            var text = Characters(text)
            text.skipSpaces()
            guard text.number() != nil else { return false }
            return ["", "px", "pt", "pc", "in", "cm", "mm", "em", "ex", "%"].contains(text.rest)
        }

        /// The attributes as numbers, 0 for one that isn't there. Nil for a unit other than `px`.
        private static func lengths(_ names: [String], _ attributes: [String: String]) -> [Double]? {
            var values: [Double] = []
            for name in names {
                var text = Characters(attributes[name] ?? "0")
                text.skipSpaces()
                guard let value = text.number(), ["", "px"].contains(text.rest) else { return nil }
                values.append(value)
            }
            return values
        }

        /// A number, taken as 0 below that and as 1 above it, as SVG has it.
        private static func opacity(_ text: String) -> Float? {
            var text = Characters(text)
            text.skipSpaces()
            guard let value = text.number(), text.rest.isEmpty else { return nil }
            return Float(min(max(value, 0), 1))
        }

        /// The box around the last outline read, in its element's units, if it was asked for.
        private var lastBox: CGRect?

        /// What `read` makes of `text`, its numbers and lines taken from those the file has left.
        private func outline(_ text: String, _ map: Map?, hasBox: Bool = false, _ read: (inout Outline) -> Bool) -> [Line]? {
            guard let map else { return nil }
            var outline = Outline(text: Characters(text), map: map, work: work, numbersLeft: numbersLeft,
                                  linesLeft: linesLeft)
            if hasBox {
                guard let toUnits = map.inverse else { return nil }
                outline.toUnits = toUnits
            }
            guard read(&outline) else { return nil }
            outline.end()
            guard outline.linesLeft >= 0 else { return nil }
            (numbersLeft, linesLeft, lastCorners) = (outline.numbersLeft, outline.linesLeft, outline.corners)
            lastBox = hasBox ? outline.box : nil
            return outline.lines
        }

        /// CSS's 16 basic colours.
        private static let colors = [
            "aqua": "00ffff", "black": "000000", "blue": "0000ff", "fuchsia": "ff00ff", "gray": "808080", "green": "008000",
            "lime": "00ff00", "maroon": "800000", "navy": "000080", "olive": "808000", "purple": "800080", "red": "ff0000",
            "silver": "c0c0c0", "teal": "008080", "white": "ffffff", "yellow": "ffff00",
        ]

        /// Red, green and blue from 0 to 1. Nil for any way to write a colour that the reader doesn't know.
        private static func color(_ text: String) -> SIMD3<Float>? {
            if text.utf8.starts(with: "rgb(".utf8) {
                var text = Characters(text)
                return text.rgb().map { SIMD3($0) / 255 }
            }
            var digits: Substring
            if let known = colors[text] {
                digits = known[...]
            } else {
                guard text.hasPrefix("#") else { return nil }
                digits = text.dropFirst()
            }
            if digits.utf8.count == 3 { digits = Substring(digits.flatMap { [$0, $0] }) }
            guard digits.utf8.count == 6, digits.allSatisfy({ $0.isASCII && $0.isHexDigit }),
                  let value = UInt32(digits, radix: 16) else { return nil }
            return SIMD3(Float(value >> 16), Float(value >> 8 & 0xFF), Float(value & 0xFF)) / 255
        }
    }

    // MARK: Outlines

    /// A line of an outline, as the rows of pixels it crosses the middle of, from `top` to before `bottom`.
    private struct Line {
        let top: Int, bottom: Int
        /// 1 for a line that goes down, -1 for one that goes up.
        let turn: Int
        private let x: Double, y: Double, slope: Double

        /// Nil for a line that crosses no row, as a level one doesn't.
        init?(from start: CGPoint, to end: CGPoint) {
            func row(_ y: Double) -> Int { Int(min(max((y - 0.5).rounded(.up), 0), Double(canvasSide))) }
            top = row(min(start.y, end.y))
            bottom = row(max(start.y, end.y))
            guard top < bottom else { return nil }
            turn = start.y < end.y ? 1 : -1
            (x, y, slope) = (start.x, start.y, (end.x - start.x) / (end.y - start.y))
        }

        /// The first column whose pixel's centre isn't left of the line in `row`, or the one after the last.
        func column(_ row: Int) -> Int {
            let x = x + (Double(row) + 0.5 - y) * slope
            return Int(min(max((x - 0.5).rounded(.up), 0), Double(canvasSide)))
        }
    }

    /// Where an element's units are on the canvas: `x` goes to `a * x + c * y + e`, and `y` to `b * x + d * y + f`.
    private struct Map {
        private(set) var a = 1.0, b = 0.0, c = 0.0, d = 1.0
        private var e = 0.0, f = 0.0
        /// The same six with every part of every sum counted as positive: what rounding may have lost grows with these,
        /// also where large parts cancelled.
        private var sizes = (a: 1.0, b: 0.0, c: 0.0, d: 1.0, e: 0.0, f: 0.0)
        /// False only for points that are checked once they are placed for good, and not drawn before.
        var checksReach = true

        /// Changes nothing.
        init() {}

        /// Puts that part of the drawing in the middle of the canvas, as large as fits.
        init?(x: Double, y: Double, width: Double, height: Double) {
            guard width > 0, height > 0 else { return nil }
            let side = Double(canvasSide), scale = side / max(width, height)
            (a, d) = (scale, scale)
            e = (side - width * scale) / 2 - x * scale
            f = (side - height * scale) / 2 - y * scale
            sizes = (scale, 0, 0, scale, abs(e), abs(f))
            guard isUsable else { return nil }
        }

        init(_ a: Double, _ b: Double, _ c: Double, _ d: Double, _ e: Double, _ f: Double) {
            (self.a, self.b, self.c, self.d, self.e, self.f) = (a, b, c, d, e, f)
            sizes = (abs(a), abs(b), abs(c), abs(d), abs(e), abs(f))
        }

        /// The way back. Nil if the axes are so nearly one line that rounding would show in it.
        var inverse: Map? {
            let largest = max(abs(a), abs(b), abs(c), abs(d))
            let one = (a / largest) * (d / largest), other = (b / largest) * (c / largest), area = (one - other) * largest
            guard abs(one - other) > 1e-6 * (abs(one) + abs(other)) else { return nil }
            let (a2, b2, c2, d2) = (d / largest / area, -b / largest / area, -c / largest / area, a / largest / area)
            return Map(a2, b2, c2, d2, -(a2 * e + c2 * f), -(b2 * e + d2 * f))
        }

        /// The way back from every pixel of the canvas, with room for rounding in each. Nil if there isn't, as for something far
        /// smaller than a pixel or far away.
        var fromCanvas: Map? {
            guard let back = inverse else { return nil }
            let side = Double(canvasSide)
            let size = (abs(back.a) + abs(back.b)) * (side + sizes.e) + (abs(back.c) + abs(back.d)) * (side + sizes.f)
            return size <= 1e7 ? back : nil
        }

        /// `inner`, then this. Nil if that isn't usable.
        func with(_ inner: Map) -> Map? {
            var map = self
            map.apply(inner)
            return map.isUsable ? map : nil
        }

        /// As `point`, but wherever it is.
        func unchecked(_ x: Double, _ y: Double) -> (x: Double, y: Double) { (a * x + c * y + e, b * x + d * y + f) }

        /// Finite, with an inverse, and with the origin within `sumLimit`. The inverse is judged on numbers near 1, so
        /// that no product runs over or under, and with room for rounding.
        private var isUsable: Bool {
            let largest = max(abs(a), abs(b), abs(c), abs(d))
            guard largest > 0, largest.isFinite, sizes.e <= sumLimit, sizes.f <= sumLimit else { return false }
            let one = (a / largest) * (d / largest), other = (b / largest) * (c / largest)
            return abs(one - other) > 1e-12 * (abs(one) + abs(other))
        }

        /// Nil for a point out of `reach`, as one that isn't finite is, or one whose sum's parts are past `sumLimit`.
        func point(_ x: Double, _ y: Double) -> CGPoint? {
            guard sizes.a * abs(x) + sizes.c * abs(y) + sizes.e <= sumLimit,
                  sizes.b * abs(x) + sizes.d * abs(y) + sizes.f <= sumLimit else { return nil }
            let (x, y) = unchecked(x, y)
            guard !checksReach || abs(x) <= reach && abs(y) <= reach else { return nil }
            return CGPoint(x: x, y: y)
        }

        /// How long an arrow of the element's units is on the canvas.
        func length(_ x: Double, _ y: Double) -> Double { hypot(a * x + c * y, b * x + d * y) }

        /// With the transforms `text` lists, the last of them nearest the shape. Nil for one the reader doesn't know, or
        /// if the map isn't usable after any of them.
        func transformed(by text: String, work: Work) -> Map? {
            var text = Characters(text), map = self, isFirst = true
            text.skipSpaces()
            while text.next != nil {
                if !isFirst { text.skipSeparator() }
                isFirst = false
                guard !work.isOver, let (name, values) = text.function() else { return nil }
                switch (name, values.count) {
                case ("matrix", 6): map.apply(values[0], values[1], values[2], values[3], values[4], values[5])
                case ("translate", 1): map.apply(1, 0, 0, 1, values[0], 0)
                case ("translate", 2): map.apply(1, 0, 0, 1, values[0], values[1])
                case ("scale", 1): map.apply(values[0], 0, 0, values[0], 0, 0)
                case ("scale", 2): map.apply(values[0], 0, 0, values[1], 0, 0)
                case ("rotate", 1), ("rotate", 3):
                    // Around the point the last two numbers give, or the origin.
                    let (x, y) = values.count == 3 ? (values[1], values[2]) : (0, 0)
                    let angle = values[0].truncatingRemainder(dividingBy: 360) * .pi / 180
                    map.apply(1, 0, 0, 1, x, y)
                    guard map.isUsable else { return nil }
                    map.apply(cos(angle), sin(angle), -sin(angle), cos(angle), 0, 0)
                    map.apply(1, 0, 0, 1, -x, -y)
                default: return nil
                }
                guard map.isUsable else { return nil }
                text.skipSpaces()
            }
            return map
        }

        private mutating func apply(_ a: Double, _ b: Double, _ c: Double, _ d: Double, _ e: Double, _ f: Double) {
            apply(Map(a, b, c, d, e, f))
        }

        private mutating func apply(_ inner: Map) {
            let (a2, b2, c2, d2, e2, f2) = (inner.a, inner.b, inner.c, inner.d, inner.e, inner.f)
            (a, b, c, d, e, f) = (a * a2 + c * b2, b * a2 + d * b2, a * c2 + c * d2, b * c2 + d * d2,
                                  a * e2 + c * f2 + e, b * e2 + d * f2 + f)
            let i = inner.sizes, s = sizes
            sizes = (s.a * i.a + s.c * i.b, s.b * i.a + s.d * i.b, s.a * i.c + s.c * i.d, s.b * i.c + s.d * i.d,
                     s.a * i.e + s.c * i.f + s.e, s.b * i.e + s.d * i.f + s.f)
        }
    }

    /// An ellipse's two radii, as arrows from its centre in the file's units.
    private struct Axes {
        let first: (x: Double, y: Double), second: (x: Double, y: Double)

        /// `turn` in degrees.
        init(_ radii: (Double, Double), turn: Double = 0) {
            let angle = turn.truncatingRemainder(dividingBy: 360) * .pi / 180
            first = (radii.0 * cos(angle), radii.0 * sin(angle))
            second = (-radii.1 * sin(angle), radii.1 * cos(angle))
        }
    }

    /// Reads a path's commands or a polygon's points, or takes a rectangle or an ellipse.
    private struct Outline {
        var text: Characters
        let map: Map
        let work: Work
        var numbersLeft: Int
        /// Below 0 once there are too many, which refuses the file.
        var linesLeft: Int
        private(set) var lines: [Line] = []
        /// The first points it goes to, but for one in the place of the last, up to one more than a rectangle's four and the
        /// first again.
        private var points: [CGPoint] = []
        private var hasCurve = false
        /// From the canvas to the file's units, if `box` is asked for.
        var toUnits: Map?
        /// The box around all its lines in the file's units, from its lowest corner to its highest.
        private var corner = (low: SIMD2(repeating: Double.infinity), high: SIMD2(repeating: -Double.infinity))
        /// Where the subpath being drawn began and where it has got to. Nil before the first move.
        private var ends: (first: CGPoint, last: CGPoint)?

        /// The four corners, if it is one rectangle of straight lines, turned or slanted by transforms or not.
        var corners: [CGPoint]? {
            guard !hasCurve, points.count == 5, Self.isSame(points[0], points[4]),
                  // Opposite sides are the same arrow.
                  Self.isSame(CGPoint(x: points[0].x + points[2].x, y: points[0].y + points[2].y),
                              CGPoint(x: points[1].x + points[3].x, y: points[1].y + points[3].y)) else { return nil }
            return Array(points.prefix(4))
        }

        /// Empty if there is no line.
        var box: CGRect {
            guard corner.low.x <= corner.high.x else { return .zero }
            let size = corner.high - corner.low
            return CGRect(x: corner.low.x, y: corner.low.y, width: size.x, height: size.y)
        }

        private mutating func extendBox(to point: CGPoint) {
            guard let place = toUnits?.unchecked(point.x, point.y) else { return }
            let units = SIMD2(place.x, place.y)
            corner = (pointwiseMin(corner.low, units), pointwiseMax(corner.high, units))
        }

        /// Up to rounding, as where relative commands add up.
        private static func isSame(_ one: CGPoint, _ other: CGPoint) -> Bool {
            abs(one.x - other.x) < 0.001 && abs(one.y - other.y) < 0.001
        }

        private mutating func note(_ point: CGPoint) {
            if points.count < 6, points.last.map({ !Self.isSame($0, point) }) ?? true { points.append(point) }
        }

        private mutating func move(to point: CGPoint) {
            end()
            note(point)
            ends = (point, point)
        }

        /// With `isInBox` false, `box` leaves the line out.
        private mutating func addLine(to point: CGPoint, isInBox: Bool = true) {
            linesLeft -= 1
            CompanyLogoFile.count(1)
            note(point)
            if isInBox, toUnits != nil, let last = ends?.last {
                extendBox(to: last)
                extendBox(to: point)
            }
            if linesLeft >= 0, let last = ends?.last, let line = Line(from: last, to: point) { lines.append(line) }
            ends?.last = point
        }

        /// Draws the subpath back to where it began, which is also where a line after it starts.
        mutating func close() {
            if let first = ends?.first { addLine(to: first) }
        }

        /// The same where the file doesn't ask for it. Where nothing follows a move, there is nothing for `box`.
        mutating func end() {
            if let ends { addLine(to: ends.first, isInBox: ends.first != ends.last) }
        }

        /// The `count` numbers of one command, the first after a separator if `isRepeat`. Nil if there aren't as many, or
        /// too many in all.
        private mutating func numbers(_ count: Int, isRepeat: Bool) -> [Double]? {
            numbersLeft -= max(count, 1)
            guard numbersLeft >= 0, linesLeft >= 0, !work.isOver else { return nil }
            var numbers: [Double] = []
            for index in 0..<count {
                // Only an arc has 7, and two of them are flags.
                let isFlag = count == 7 && (index == 3 || index == 4)
                guard let number = isFlag ? text.flag() : text.number(afterSeparator: isRepeat || index > 0)
                else { return nil }
                numbers.append(number)
            }
            return numbers
        }

        /// False if a corner is out of reach.
        mutating func rect(x: Double, y: Double, width: Double, height: Double) -> Bool {
            guard let start = map.point(x, y), let second = map.point(x + width, y),
                  let third = map.point(x + width, y + height), let last = map.point(x, y + height) else { return false }
            move(to: start)
            for point in [second, third, last] { addLine(to: point) }
            return true
        }

        /// `corners` are four. False if one is out of reach.
        mutating func quadrilateral(_ corners: [CGPoint]) -> Bool {
            for (index, corner) in corners.enumerated() {
                guard let point = map.point(corner.x, corner.y) else { return false }
                if index == 0 { move(to: point) } else { addLine(to: point) }
            }
            return true
        }

        /// Nothing is drawn if a radius is 0. False if a point is out of reach.
        mutating func ellipse(x: Double, y: Double, radii: (Double, Double)) -> Bool {
            guard let start = map.point(x + radii.0, y) else { return false }
            guard radii.0 > 0, radii.1 > 0 else { return true }
            move(to: start)
            return addArc(from: (x + radii.0, y), to: start, Axes(radii), angle: 0, sweep: 2 * .pi)
        }

        /// Whether the whole text is pairs of numbers.
        mutating func polygon() -> Bool {
            text.skipSpaces()
            while text.next != nil {
                guard let pair = numbers(2, isRepeat: ends != nil), let point = map.point(pair[0], pair[1])
                else { return false }
                if ends == nil { move(to: point) } else { addLine(to: point) }
                text.skipSpaces()
            }
            return true
        }

        /// The path commands taken, in lower case, and how many numbers each has.
        private static let numberCounts: [Character: Int] = [
            "m": 2, "l": 2, "h": 1, "v": 1, "c": 6, "s": 4, "q": 4, "t": 2, "a": 7, "z": 0,
        ]

        /// Whether the whole text is commands the reader knows, the first of them a move.
        mutating func path() -> Bool {
            /// Where the pen is and where its subpath began, in the file's own units.
            var pen = (x: 0.0, y: 0.0), start = pen
            /// The last command, in lower case, and its last control point if it was a curve.
            var previous: Character = "m", control = pen
            text.skipSpaces()
            while let letter = text.next {
                text.skip()
                guard ends != nil || letter == UInt8(ascii: "M") || letter == UInt8(ascii: "m") else { return false }
                let isRelative = letter >= UInt8(ascii: "a"), command = Character(UnicodeScalar(letter | 0x20))
                guard letter < 0x80, let count = Self.numberCounts[command]
                else { return false }
                if command == "z" {
                    guard numbers(count, isRepeat: false) != nil else { return false }
                    close()
                    (pen, previous) = (start, command)
                    text.skipSpaces()
                    continue
                }
                var isRepeat = false
                repeat {
                    text.skipSpaces()
                    guard let numbers = numbers(count, isRepeat: isRepeat) else { return false }
                    let from = pen, origin = isRelative ? pen : (x: 0, y: 0)
                    switch command {
                    case "h": pen.x = origin.x + numbers[0]
                    case "v": pen.y = origin.y + numbers[0]
                    default: pen = (origin.x + numbers[count - 2], origin.y + numbers[count - 1])
                    }
                    guard let end = map.point(pen.x, pen.y) else { return false }
                    var controls: [CGPoint] = []
                    if command == "s" || command == "t" {
                        // The last curve's control point, mirrored at the pen, if that curve was of the same kind.
                        let isSmooth = (command == "s" ? "cs" : "qt").contains(previous)
                        control = isSmooth ? (2 * from.x - control.x, 2 * from.y - control.y) : from
                        guard let point = map.point(control.x, control.y) else { return false }
                        controls.append(point)
                    }
                    for index in stride(from: 0, to: command == "a" ? 0 : count - 2, by: 2) {
                        control = (origin.x + numbers[index], origin.y + numbers[index + 1])
                        guard let point = map.point(control.x, control.y) else { return false }
                        controls.append(point)
                    }
                    previous = command
                    if command == "a" {
                        guard addArc(numbers, from: from, to: pen, end) else { return false }
                    } else if command == "m", !isRepeat {
                        move(to: end)
                        start = pen
                    } else if controls.isEmpty {
                        addLine(to: end)
                    } else {
                        addCurve(to: end, by: controls)
                    }
                    isRepeat = true
                    text.skipSpaces()
                } while text.isAtNumberOrComma
            }
            return true
        }

        /// A curve with one or two control points, as lines between points along it.
        private mutating func addCurve(to end: CGPoint, by controls: [CGPoint]) {
            hasCurve = true
            guard let start = ends?.last, var first = controls.first, var second = controls.last else { return }
            if controls.count == 1 {
                // The same curve with two control points, each two thirds of the way to its only one.
                first = CGPoint(x: (start.x + 2 * first.x) / 3, y: (start.y + 2 * first.y) / 3)
                second = CGPoint(x: (end.x + 2 * second.x) / 3, y: (end.y + 2 * second.y) / 3)
            }
            // How much the curve bends. Drawn as `count` lines, it is at most 0.75 * bend / count² from them.
            let bend = max(hypot(start.x - 2 * first.x + second.x, start.y - 2 * first.y + second.y),
                           hypot(first.x - 2 * second.x + end.x, first.y - 2 * second.y + end.y))
            let count = min(Int((0.75 * bend / curveError).squareRoot().rounded(.up)), curveLineLimit)
            for step in stride(from: 1, to: count, by: 1) {
                let part = Double(step) / Double(count), left = 1 - part
                let (a, b, c, d) = (left * left * left, 3 * left * left * part, 3 * left * part * part, part * part * part)
                addLine(to: CGPoint(x: a * start.x + b * first.x + c * second.x + d * end.x,
                                    y: a * start.y + b * first.y + c * second.y + d * end.y))
            }
            addLine(to: end)
        }

        /// The arc of a path's `a` command, by the rules of SVG 1.1's appendix F.6. Its first five numbers are the radii,
        /// their turn and the two flags. `end` is `to` on the canvas. False if a point is out of reach.
        private mutating func addArc(_ numbers: [Double], from: (x: Double, y: Double), to: (x: Double, y: Double),
                                     _ end: CGPoint) -> Bool {
            guard from != to else { return true }
            var radii = (abs(numbers[0]), abs(numbers[1]))
            guard radii.0 > 0, radii.1 > 0 else {
                addLine(to: end)
                return true
            }
            let isLarge = numbers[3] == 1, isForward = numbers[4] == 1
            // Half the way from `to` to `from`, in units where the ellipse is a circle of radius 1.
            let unit = Axes((1, 1), turn: numbers[2]), x = (from.x - to.x) / 2, y = (from.y - to.y) / 2
            var half = (x: (x * unit.first.x + y * unit.first.y) / radii.0,
                        y: (x * unit.second.x + y * unit.second.y) / radii.1)
            var length = hypot(half.x, half.y)
            guard length > 0, length.isFinite else { return false }
            if length > 1 {
                // Too small to reach both ends, so both radii grow until they just do.
                (radii, half) = ((radii.0 * length, radii.1 * length), (half.x / length, half.y / length))
                length = 1
            }
            // The centre is this many times `half` away from the point halfway between the ends, at a right angle to it.
            let away = (1 - length * length).squareRoot() / length * (isLarge == isForward ? -1 : 1)
            let angle = atan2(half.y + away * half.x, half.x - away * half.y)
            let sweep = isLarge ? 2 * (.pi - asin(length)) : 2 * asin(length)
            return addArc(from: from, to: end, Axes(radii, turn: numbers[2]), angle: angle, sweep: isForward ? sweep : -sweep)
        }

        /// Part of an ellipse as lines, from `angle` on for `sweep`, both in radians. False if a point is out of reach.
        private mutating func addArc(from start: (x: Double, y: Double), to end: CGPoint, _ axes: Axes, angle: Double,
                                     sweep: Double) -> Bool {
            hasCurve = true
            // No less than the largest radius on the canvas. A line that spans an angle `s` is at most radius * s² / 8
            // from the arc.
            let radius = hypot(map.length(axes.first.x, axes.first.y), map.length(axes.second.x, axes.second.y))
            let needed = abs(sweep) * (radius / (8 * curveError)).squareRoot()
            guard needed.isFinite else { return false }
            // At least a line for each quarter.
            let quarters = (abs(sweep) / (.pi / 2)).rounded(.up)
            let count = Int(min(max(needed.rounded(.up), quarters), quarters * Double(curveLineLimit)))
            for step in stride(from: 1, to: count, by: 1) {
                // The way from the start. From the centre, the sums would lose too much where the radius is huge.
                let half = sweep * Double(step) / Double(count) / 2, chord = 2 * sin(half)
                let first = -sin(angle + half) * chord, second = cos(angle + half) * chord
                guard let point = map.point(start.x + first * axes.first.x + second * axes.second.x,
                                            start.y + first * axes.first.y + second * axes.second.y) else { return false }
                addLine(to: point)
            }
            addLine(to: end)
            return true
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

        /// Spaces, with at most one comma among them.
        mutating func skipSeparator() {
            skipSpaces()
            if skip(",") { skipSpaces() }
        }

        /// The 0 or 1 here, after a separator. Nothing need stand between it and the next number.
        mutating func flag() -> Double? {
            skipSeparator()
            return skip("0") ? 0 : skip("1") ? 1 : nil
        }

        /// A name and its numbers in brackets, at most 6 of them.
        mutating func function() -> (name: String, values: [Double])? {
            let start = at
            while let next, (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(next) { at += 1 }
            let name = String(decoding: bytes[start..<at], as: UTF8.self)
            skipSpaces()
            guard skip("(") else { return nil }
            skipSpaces()
            var values: [Double] = []
            while !skip(")") {
                guard values.count < 6, let value = number(afterSeparator: !values.isEmpty) else { return nil }
                values.append(value)
                skipSpaces()
            }
            return (name, values)
        }

        /// The numbers of `rgb(r, g, b)`: from 0 to 255, in digits alone, since the versions of CSS differ on others, with a comma
        /// between two of them and spaces around each.
        mutating func rgb() -> [Float]? {
            at += 4
            var parts: [Float] = []
            for end in [",", ",", ")"] {
                skipSpaces()
                let start = at
                guard 1...numberLength ~= skipDigits(), let part = Float(String(decoding: bytes[start..<at], as: UTF8.self)),
                      part <= 255 else { return nil }
                skipSpaces()
                guard skip(end) else { return nil }
                parts.append(part)
            }
            skipSpaces()
            return next == nil ? parts : nil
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
            if afterSeparator { skipSeparator() }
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
