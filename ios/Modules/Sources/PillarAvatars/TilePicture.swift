import CoreGraphics
import Foundation
import Synchronization

/// Finds a company's picture that is a tile: one colour, about as tall as wide, with clear or white around it (decision
/// 0179). In the white circle such a tile would show its cut corners and white beside them.
///
/// It takes a picture for a tile only when that is certain, since any other shows well enough as it is and could lose a part.
/// So all it paints over is what it can name: the white around the tile, the tile's own smoothed edge and one tiny mark.
///
/// It works on what the circle shows, so a clear pixel counts as white. It reads the picture once, at no more than
/// `sideLimit` pixels a side, and looks at each pixel a fixed number of times.
struct TilePicture {
    /// `picture` with the tile's colour out to every edge, or `picture` itself if it is no tile. The tile keeps
    /// its place and size, so what is on it stays as far from the circle's edge as it was. Call it off the main thread.
    static func filled(_ picture: CGImage) -> CGImage {
        #if DEBUG
        if Thread.isMainThread { runsOnMain.withLock { $0 += 1 } }
        #endif
        guard var pixels = TilePicture(picture), let tile = pixels.tile() else { return picture }
        for index in pixels.colors.indices where tile.isAround[index] { pixels.colors[index] = tile.color }
        return pixels.image() ?? picture
    }

    #if DEBUG
    /// How many pictures were looked at on the main thread, for the tests.
    static let runsOnMain = Mutex(0)
    #endif

    /// The longest side of a picture the app keeps.
    private static let sideLimit = DomainIconImage.keptSide
    /// The shortest longer side a tile's picture has. In a smaller one, the pixel or two that a smoothed edge takes could be a
    /// calendar's tabs or a border that shows in the circle.
    private static let smallestSide = 96

    /// Red, green and blue, from 0 to 255, and one unused.
    private typealias RGB = SIMD4<Int16>

    private let side: Int
    private var colors: [RGB]

    /// `picture` in the middle of a white square, as the circle has it.
    private init?(_ picture: CGImage) {
        let longer = max(picture.width, picture.height), scale = min(1, Double(Self.sideLimit) / Double(longer))
        side = Int((Double(longer) * scale).rounded())
        guard side >= Self.smallestSide, let context = Self.context(side: side) else { return nil }
        let width = max(1, (Double(picture.width) * scale).rounded()), height = max(1, (Double(picture.height) * scale).rounded())
        context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: side, height: side))
        context.interpolationQuality = .high
        // On whole pixels, so that a picture that isn't scaled stays as it is.
        context.draw(picture, in: CGRect(
            x: ((Double(side) - width) / 2).rounded(.down), y: ((Double(side) - height) / 2).rounded(.down),
            width: width, height: height))
        guard let bytes = context.data?.bindMemory(to: UInt8.self, capacity: side * side * 4) else { return nil }
        colors = (0..<side * side).map {
            RGB(Int16(bytes[$0 * 4]), Int16(bytes[$0 * 4 + 1]), Int16(bytes[$0 * 4 + 2]), 0)
        }
    }

    private static func context(side: Int) -> CGContext? {
        CGColorSpace(name: CGColorSpace.sRGB).flatMap {
            CGContext(
                data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4, space: $0,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        }
    }

    private func image() -> CGImage? {
        guard let context = Self.context(side: side),
              let bytes = context.data?.bindMemory(to: UInt8.self, capacity: side * side * 4) else { return nil }
        for (index, color) in colors.enumerated() {
            for channel in 0..<3 { bytes[index * 4 + channel] = UInt8(clamping: color[channel]) }
            bytes[index * 4 + 3] = 255
        }
        return context.makeImage()
    }

    // MARK: What makes a tile

    /// How far a channel may be from the tile's colour, for the noise of a JPEG.
    private static let tolerance: Int16 = 20
    /// The same for an edge, into which a JPEG lets more of the colour beside it run.
    private static let bleed = 40.0
    /// White has no channel below this.
    private static let white: Int16 = 240
    /// A tile's colour has a channel below this. A paler tile hardly differs from the circle's white.
    private static let palest: Int16 = 215
    /// How far a channel may be from the tile's colour along its edge.
    private static let seam: Int16 = 8

    private struct Tile {
        let color: RGB
        /// For each pixel, whether it gets the colour: all outside the tile, and the tile's own edge, which would show faintly.
        /// The rest of the tile stays as it is.
        let isAround: [Bool]
    }

    private func tile() -> Tile? {
        guard let color = mainColor() else { return nil }
        let isColor = colors.map { Self.isNear($0, color) }
        // What the picture's border leads to without crossing the tile's colour is outside: the white, the corners cut off
        // the tile, their smoothed edge and a mark beside it.
        var isOutside = [Bool](repeating: false, count: colors.count)
        for index in 0..<side {
            for start in [index, (side - 1) * side + index, index * side, index * side + side - 1] {
                spread(from: start, over: { !isColor[$0] }, marking: &isOutside)
            }
        }
        // A mark in the tile's own colour is a part by itself.
        let isInside = largestPart(outside: isOutside)
        guard let box = box(of: isInside), isTileShaped(isInside, in: box),
              // A thin frame or a thin outline has less of its colour.
              zip(isInside, isColor).count(where: { $0 && $1 }) * 10 >= box.area * 6,
              hasOnlyAnEdgeAndAMark(around: isInside, width: box.width, color: color) else { return nil }

        let edge = grown(grown(isInside.map(!)))
        guard isEven(isInside, isColor, within: edge, color: color), hasDrawing(on: isInside, isColor, area: box.area)
        else { return nil }
        return Tile(color: color, isAround: colors.indices.map { !isInside[$0] || edge[$0] && isColor[$0] })
    }

    private struct Box {
        var left: Int, right: Int, top: Int, bottom: Int
        var width: Int { right - left + 1 }
        var height: Int { bottom - top + 1 }
        var area: Int { width * height }

        mutating func add(_ column: Int, _ row: Int) {
            (left, right) = (min(left, column), max(right, column))
            (top, bottom) = (min(top, row), max(bottom, row))
        }
    }

    /// The smallest box around the pixels that `isMarked`, if there is any.
    private func box(of isMarked: [Bool]) -> Box? {
        var box: Box?
        for index in isMarked.indices where isMarked[index] {
            let column = index % side, row = index / side
            if box == nil { box = Box(left: column, right: column, top: row, bottom: row) } else { box?.add(column, row) }
        }
        return box
    }

    /// Whether `isInside`, in `box`, is a square whose four corners may be rounded, all by the same amount, with white around
    /// it. A folded corner, a notch or a drawing that is cut out to the edge makes it another shape.
    private func isTileShaped(_ isInside: [Bool], in box: Box) -> Bool {
        let width = Double(box.width), height = Double(box.height)
        // Square give or take a tenth, and at least half as wide as the picture.
        guard box.left > 0, box.top > 0, box.right < side - 1, box.bottom < side - 1,
              min(width, height) * 10 >= max(width, height) * 9, max(width, height) * 2 >= Double(side) else { return false }
        // The corners lack at most 8% of the square. A circle lacks 21% of its own.
        let missing = box.area - isInside.count(where: \.self)
        guard missing * 100 <= box.area * 8 else { return false }
        // What a square with corners of this radius lacks. No pixel may be further from its outline on the wrong side of it.
        let radius = (Double(missing) / (4 - .pi)).squareRoot(), slack = max(1, width / 70)
        for row in box.top...box.bottom {
            for column in box.left...box.right {
                let x = abs(Double(column - box.left) + 0.5 - width / 2) - width / 2 + radius
                let y = abs(Double(row - box.top) + 0.5 - height / 2) - height / 2 + radius
                // Below 0 within the outline.
                let distance = (max(x, 0) * max(x, 0) + max(y, 0) * max(y, 0)).squareRoot() + min(max(x, y), 0) - radius
                if isInside[row * side + column] ? distance > slack : distance < -slack { return false }
            }
        }
        return true
    }

    /// Whether there is nothing around the tile that anyone would miss: its smoothed edge, at most two pixels wide and paler
    /// further out, and one mark away from it, as small as a trademark sign. A JPEG may have an odd pixel at each corner.
    private func hasOnlyAnEdgeAndAMark(around isInside: [Bool], width: Int, color: RGB) -> Bool {
        let touches = grown(isInside), isClose = grown(touches)
        var odd = 0, mark: Box?
        for index in colors.indices where !isInside[index] && !Self.isWhite(colors[index]) {
            if isClose[index] {
                let share = Self.share(of: color, in: colors[index])
                if share.map({ $0 > (touches[index] ? 1 : 0.4) }) ?? true { odd += 1 }
            } else {
                let column = index % side, row = index / side
                if mark == nil { mark = Box(left: column, right: column, top: row, bottom: row) } else { mark?.add(column, row) }
            }
        }
        return odd * 24 <= width && mark.map { max($0.width, $0.height) * 8 <= side } ?? true
    }

    /// Whether the tile has the one colour all along the inside of its `edge`, so that no seam shows where the colour goes on.
    private func isEven(_ isInside: [Bool], _ isColor: [Bool], within edge: [Bool], color: RGB) -> Bool {
        let isNext = grown(grown(edge))
        var all = 0, off = 0
        for index in colors.indices where isNext[index] && !edge[index] && isInside[index] && isColor[index] {
            all += 1
            if !Self.isNear(colors[index], color, within: Self.seam) { off += 1 }
        }
        return off * 10 <= all
    }

    /// Whether the largest thing drawn on the tile is more than a speck and no plain rectangle. With nothing on it, the circle
    /// would be a blank disc. Around a rectangle, the tile could as well be a frame or a heavy letter, whose shape would go.
    private func hasDrawing(on isInside: [Bool], _ isColor: [Bool], area: Int) -> Bool {
        // The tile's colour from its edge on. What that doesn't reach is drawn, with all it encloses.
        var isReached = isInside.map(!)
        let isAtEdge = grown(isReached)
        for index in colors.indices where isAtEdge[index] && isColor[index] {
            spread(from: index, over: { isColor[$0] }, marking: &isReached)
        }
        let drawing = largestPart(outside: isReached), size = drawing.count(where: \.self)
        guard let box = box(of: drawing), size * 200 >= area else { return false }
        return size * 100 < box.area * 95
    }

    /// `isMarked` with every pixel beside one of its own, at a corner too.
    private func grown(_ isMarked: [Bool]) -> [Bool] {
        var grown = isMarked
        for index in isMarked.indices where isMarked[index] {
            let column = index % side, row = index / side
            for nextRow in max(0, row - 1)...min(side - 1, row + 1) {
                for nextColumn in max(0, column - 1)...min(side - 1, column + 1) { grown[nextRow * side + nextColumn] = true }
            }
        }
        return grown
    }

    /// The colour of the most pixels that aren't white, if it is strong enough to tell from it.
    private func mainColor() -> RGB? {
        var counts: [RGB: Int] = [:]
        for color in colors where !Self.isWhite(color) { counts[color, default: 0] += 1 }
        // By the colour too, since a dictionary's order changes from run to run.
        func order(_ color: RGB) -> Int { Int(color.x) << 16 | Int(color.y) << 8 | Int(color.z) }
        let most = counts.max { ($0.value, order($0.key)) < ($1.value, order($1.key)) }
        guard let color = most?.key, min(color.x, color.y, color.z) < Self.palest else { return nil }
        return color
    }

    /// The largest connected part of the pixels that aren't `isOutside`.
    private func largestPart(outside isOutside: [Bool]) -> [Bool] {
        var isSeen = isOutside, largest: [Int] = []
        for start in colors.indices where !isSeen[start] {
            let part = spread(from: start, over: { !isOutside[$0] }, marking: &isSeen)
            if part.count > largest.count { largest = part }
        }
        var isInside = [Bool](repeating: false, count: colors.count)
        for index in largest { isInside[index] = true }
        return isInside
    }

    /// Marks and returns `start` and all that `isOpen` joins to it, side by side. Each pixel is marked once.
    @discardableResult
    private func spread(from start: Int, over isOpen: (Int) -> Bool, marking isMarked: inout [Bool]) -> [Int] {
        guard isOpen(start), !isMarked[start] else { return [] }
        isMarked[start] = true
        var found = [start], next = 0
        func visit(_ index: Int) {
            guard isOpen(index), !isMarked[index] else { return }
            isMarked[index] = true
            found.append(index)
        }
        while next < found.count {
            let index = found[next], column = index % side
            next += 1
            if column > 0 { visit(index - 1) }
            if column < side - 1 { visit(index + 1) }
            if index >= side { visit(index - side) }
            if index + side < colors.count { visit(index + side) }
        }
        return found
    }

    private static func isWhite(_ color: RGB) -> Bool { min(color.x, color.y, color.z) >= white }

    private static func isNear(_ color: RGB, _ other: RGB, within tolerance: Int16 = tolerance) -> Bool {
        let gap = color &- other
        return max(abs(gap.x), abs(gap.y), abs(gap.z)) <= tolerance
    }

    /// How much of `tile` there is in `color`, from 0 to 1, if that is one a smoothed edge between `tile` and white has.
    private static func share(of tile: RGB, in color: RGB) -> Double? {
        let whole = RGB(repeating: 255) &- tile, part = RGB(repeating: 255) &- color
        // The channel in which the tile differs from white the most tells it best.
        let channel = (0..<3).max { whole[$0] < whole[$1] } ?? 0
        let share = Double(part[channel]) / Double(whole[channel])
        // A darker one is no blend.
        guard share <= 1.1, (0..<3).allSatisfy({ abs(Double(part[$0]) - share * Double(whole[$0])) <= bleed })
        else { return nil }
        return min(share, 1)
    }
}
