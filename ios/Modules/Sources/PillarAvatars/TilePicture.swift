import CoreGraphics
import Foundation
import Synchronization

/// Finds a company's picture that is a tile: one colour, about as tall as wide, with clear or white around it (decision
/// 0179). In the white circle such a tile would show its cut corners and white beside them.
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
        for index in pixels.colors.indices where !tile.isDrawnOn[index] { pixels.colors[index] = tile.color }
        return pixels.image() ?? picture
    }

    #if DEBUG
    /// How many pictures were looked at on the main thread, for the tests.
    static let runsOnMain = Mutex(0)
    #endif

    /// The longest side of a picture the app keeps.
    private static let sideLimit = DomainIconImage.keptSide

    /// Red, green and blue, from 0 to 255, and one unused.
    private typealias RGB = SIMD4<Int16>

    private let side: Int
    private var colors: [RGB]

    /// `picture` in the middle of a white square, as the circle has it.
    private init?(_ picture: CGImage) {
        let longer = max(picture.width, picture.height), scale = min(1, Double(Self.sideLimit) / Double(longer))
        side = Int((Double(longer) * scale).rounded())
        guard let context = Self.context(side: side) else { return nil }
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
    /// White has no channel below this.
    private static let white: Int16 = 240
    /// A tile's colour has a channel below this. A paler tile hardly differs from the circle's white.
    private static let palest: Int16 = 215

    private struct Tile {
        let color: RGB
        /// For each pixel, whether something is drawn on the tile there. Every other one gets the colour, those of the tile
        /// too, or its smoothed edge would show faintly.
        let isDrawnOn: [Bool]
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

        var left = side, right = -1, top = side, bottom = -1, colored = 0
        for index in colors.indices where isInside[index] {
            (left, right) = (min(left, index % side), max(right, index % side))
            (top, bottom) = (min(top, index / side), max(bottom, index / side))
            if isColor[index] { colored += 1 }
        }
        let width = right - left + 1, height = bottom - top + 1, area = width * height
        // White on all four sides, square give or take a tenth, and at least half as wide as the picture.
        guard left > 0, top > 0, right < side - 1, bottom < side - 1, left <= right,
              min(width, height) * 10 >= max(width, height) * 9, max(width, height) * 2 >= side,
              // A frame or an outline has less of its colour.
              colored * 10 >= area * 6 else { return nil }

        // All that the tile lacks of its square is its corners. A circle lacks a fifth of its own.
        var missing = 0, missingElsewhere = 0
        for row in top...bottom {
            for column in left...right where !isInside[row * side + column] {
                missing += 1
                let isAtSide = min(column - left, right - column) * 10 < width * 3
                let isAtEnd = min(row - top, bottom - row) * 10 < height * 3
                if !(isAtSide && isAtEnd) { missingElsewhere += 1 }
            }
        }
        guard missing * 100 <= area * 8, missingElsewhere * 200 <= area else { return nil }

        // Outside there is only the tile's smoothed edge, about two pixels wide, and a small mark.
        var edge = 0, mark = 0
        for index in colors.indices where !isInside[index] && !Self.isWhite(colors[index]) {
            if !isColor[index], Self.isBlend(colors[index], of: color) { edge += 1 } else { mark += 1 }
        }
        guard edge <= 4 * (width + height), mark * 50 <= colors.count else { return nil }
        return Tile(color: color, isDrawnOn: zip(isInside, isColor).map { $0 && !$1 })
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

    private static func isNear(_ color: RGB, _ other: RGB) -> Bool {
        let gap = color &- other
        return max(abs(gap.x), abs(gap.y), abs(gap.z)) <= tolerance
    }

    /// Whether `color` is one that a smoothed edge between `tile` and white has.
    private static func isBlend(_ color: RGB, of tile: RGB) -> Bool {
        let whole = RGB(repeating: 255) &- tile, part = RGB(repeating: 255) &- color
        // The channel in which the tile differs from white the most tells how much of it there is.
        let channel = (0..<3).max { whole[$0] < whole[$1] } ?? 0
        let share = Double(part[channel]) / Double(whole[channel])
        return (0..<3).allSatisfy { abs(Double(part[$0]) - share * Double(whole[$0])) <= Double(tolerance) }
    }
}
