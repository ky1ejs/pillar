import Foundation
import Testing
import UIKit
import zlib
@testable import Pillar

/// What of a site's icon file reaches the system's image reader (decision 0106). The files are written here byte by
/// byte, since no encoder writes most of them.
@Suite(.timeLimit(.minutes(1)))
struct DomainIconFileTests {
    // MARK: Files

    private static func number(_ value: Int, _ length: Int) -> Data {
        Data((0..<length).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) })
    }

    private static func chunk(_ type: String, _ content: Data) -> Data {
        let body = Data(type.utf8) + content
        let sum = body.withUnsafeBytes { crc32(0, $0.bindMemory(to: UInt8.self).baseAddress, uInt($0.count)) }
        return Data(number(content.count, 4).reversed()) + body + Data(number(Int(sum), 4).reversed())
    }

    private static func packed(_ data: Data) -> Data {
        var length = compressBound(uLong(data.count))
        var packed = [UInt8](repeating: 0, count: Int(length))
        _ = data.withUnsafeBytes {
            compress2(&packed, &length, $0.bindMemory(to: UInt8.self).baseAddress, uLong(data.count), 9)
        }
        return Data(packed.prefix(Int(length)))
    }

    /// A 64 by 64 PNG: rows of `pixels`, each `row` long, with `extra` before the pixels and `after` behind them.
    private static func png(kind: UInt8 = 6, depth: UInt8 = 8, row: Data = Data(repeating: 0xFF, count: 256),
                            rows: Int = 64, extra: Data = Data(), after: Data = Data()) -> Data {
        let header = Data([0, 0, 0, 64, 0, 0, 0, 64, depth, kind, 0, 0, 0])
        let pixels = (0..<rows).reduce(into: Data()) { all, _ in all += Data([0]) + row }
        return Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) + chunk("IHDR", header) + extra
            + chunk("IDAT", packed(pixels)) + after + chunk("IEND", Data())
    }

    /// 7 MB of text in 7 KB, which the system's reader unpacks.
    private static let text = chunk("zTXt", Data("Comment\0\0".utf8) + packed(Data(repeating: 0x41, count: 7 << 20)))

    /// An `.ico` file: `images` one after another, or all listed at the first one's place.
    private static func ico(_ images: [(side: Int, data: Data)], shared: Bool = false) -> Data {
        var directory = number(0, 2) + number(1, 2) + number(images.count, 2), body = Data()
        for image in images {
            let start = 6 + 16 * images.count + (shared ? 0 : body.count)
            directory += number(image.side, 1) + number(image.side, 1) + number(0, 2) + number(1, 2) + number(32, 2)
            directory += number(image.data.count, 4) + number(start, 4)
            if !shared || body.isEmpty { body += image.data }
        }
        return directory + body
    }

    /// A square bitmap as an `.ico` file holds it: `pixel` in every place, which a palette's `colours` explain.
    private static func bitmap(side: Int = 48, depth: Int, row: Data, colours: Data = Data(), listed: Int = 0,
                               compression: Int = 0, mask: Bool = true) -> Data {
        var data = number(40, 4) + number(side, 4) + number(side * 2, 4) + number(1, 2) + number(depth, 2)
        data += number(compression, 4) + number(0, 12) + number(listed, 4) + number(0, 4) + colours
        for _ in 0..<side { data += row }
        return mask ? data + Data(count: (side + 31) / 32 * 4 * side) : data
    }

    private static func chunkTypes(_ png: Data) -> [String] {
        var types: [String] = [], at = 8
        while at + 8 <= png.count {
            types.append(String(decoding: png[at + 4..<at + 8], as: UTF8.self))
            at += 12 + png[at..<at + 4].reduce(0) { $0 << 8 | Int($1) }
        }
        return types
    }

    /// The colour of the middle of `icon`, as red, green, blue and alpha.
    private static func colour(_ icon: Data?) throws -> [UInt8] {
        let image = try #require(icon.flatMap(UIImage.init(data:))?.cgImage)
        var pixel = [UInt8](repeating: 0, count: 4)
        let context = try #require(CGContext(
            data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: -image.width / 2, y: -image.height / 2, width: image.width, height: image.height))
        return pixel
    }

    // MARK: PNG

    /// The review's file: 14 chunks of text that each unpack to 7 MB took 121 MB to read.
    @Test func onlyThePartsThatDrawAPNGAreKept() throws {
        let texts = (0..<14).reduce(into: Data()) { all, _ in all += Self.text }
        let others = Self.chunk("iCCP", Data("x\0\0".utf8)) + Self.chunk("acTL", Data(count: 8)) + Self.chunk("abCd", Data())
        for file in [Self.png(extra: texts + others), Self.png(after: texts), Self.ico([(64, Self.png(extra: texts))])] {
            #expect(file.count > 90_000)
            let kept = try #require(DomainIconFile(rebuilding: file)).data
            #expect(Self.chunkTypes(kept) == ["IHDR", "IDAT", "IEND"])
            #expect(kept.count < 1_000)
            #expect(TestIcon.size(DomainIconImage.png(from: file)) == "64x64")
        }
    }

    @Test func aPNGKeepsItsColours() throws {
        let palette = Self.chunk("PLTE", Data([1, 2, 3, 200, 100, 50]))
        let faded = Self.chunk("tRNS", Data([255, 0]))
        #expect(try Self.colour(DomainIconImage.png(from: Self.png(
            kind: 3, depth: 1, row: Data(repeating: 0xFF, count: 8), extra: palette))) == [200, 100, 50, 255])
        #expect(try Self.colour(DomainIconImage.png(from: Self.png(
            kind: 3, depth: 1, row: Data(repeating: 0xFF, count: 8), extra: palette + faded))) == [0, 0, 0, 0])
        #expect(try Self.colour(DomainIconImage.png(from: Self.png(
            kind: 2, row: Data((0..<64).flatMap { _ in [200, 100, 50] as [UInt8] })))) == [200, 100, 50, 255])
        #expect(try Self.colour(DomainIconImage.png(from: Self.png(
            kind: 0, row: Data(count: 64), extra: Self.chunk("tRNS", Data([0, 0]))))) == [0, 0, 0, 0])
    }

    /// 16-bit grey with transparency, in the pixels or as a `tRNS` colour: the system can't write most thumbnails of it
    /// as a PNG, at 57 and 114 pixels among others.
    @Test func a16BitGreyPNGWithTransparencyIsTakenAtEverySize() throws {
        for (width, height) in (32...260).map({ ($0, $0) }) + [(180, 400), (256, 300), (1_024, 1_024)] {
            let scale = min(1, 120 / Double(max(width, height)))
            let kept = "\(Int((Double(width) * scale).rounded()))x\(Int((Double(height) * scale).rounded()))"
            let withAlpha = Self.grey16(width, height, alpha: [0xFF, 0xFF])
            let withKey = Self.grey16(width, height, extra: Self.chunk("tRNS", Data([0, 1])))
            for (name, file) in [("alpha", withAlpha), ("tRNS", withKey)] {
                let icon = DomainIconImage.png(from: file)
                #expect(TestIcon.size(icon) == kept, "\(name) at \(width)x\(height)")
            }
        }
        let pixel = try Self.colour(DomainIconImage.png(from: Self.grey16(57, 57, alpha: [0xFF, 0xFF])))
        #expect(pixel[0] == pixel[1] && pixel[1] == pixel[2] && pixel[3] == 255 && (100...156).contains(pixel[0]), "\(pixel)")
        #expect(try Self.colour(DomainIconImage.png(from: Self.grey16(57, 57, alpha: [0, 0]))) == [0, 0, 0, 0])
    }

    /// A 16-bit grey PNG of one mid grey, each pixel followed by `alpha` if there is any.
    private static func grey16(_ width: Int, _ height: Int, alpha: [UInt8] = [], extra: Data = Data()) -> Data {
        let header = Data(number(width, 4).reversed()) + Data(number(height, 4).reversed())
            + Data([16, alpha.isEmpty ? 0 : 4, 0, 0, 0])
        let row = Data([0]) + Data((0..<width).flatMap { _ in [0x80, 0x00] + alpha })
        let pixels = (0..<height).reduce(into: Data()) { all, _ in all += row }
        return Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) + chunk("IHDR", header) + extra
            + chunk("IDAT", packed(pixels)) + chunk("IEND", Data())
    }

    /// 1 MiB of pixels can unpack to 1 GB, and the system's reader draws an image that is cut short.
    @Test func thePixelsMustFillTheImageExactly() {
        #expect(DomainIconFile(rebuilding: Self.png()) != nil)
        for rows in [0, 63, 65, 100_000] {
            #expect(DomainIconFile(rebuilding: Self.png(rows: rows)) == nil, "\(rows) rows of 64")
        }
    }

    @Test func aPNGThatIsNotSoundIsRefused() {
        let sound = Self.png()
        var damaged = sound
        damaged[50] ^= 1
        let header = sound[8..<33]
        let cases: [(String, Data)] = [
            ("a wrong checksum", damaged),
            ("no end", sound.dropLast(12)),
            ("a chunk longer than the file", sound.prefix(33) + Data([0xFF, 0xFF, 0xFF, 0xFF]) + Data("IDAT".utf8) + Data(count: 99)),
            ("two headers", sound.prefix(33) + header + sound.dropFirst(33)),
            ("a header that isn't first", sound.prefix(8) + Self.chunk("tEXt", Data()) + sound.dropFirst(8)),
            ("a palette image with no palette", Self.png(kind: 3, row: Data(count: 64))),
            ("a palette too long", Self.png(kind: 3, row: Data(count: 64), extra: Self.chunk("PLTE", Data(count: 771)))),
            ("a kind there is none of", Self.png(kind: 5)),
        ]
        for (name, file) in cases { #expect(DomainIconFile(rebuilding: Data(file)) == nil, "\(name)") }
    }

    // MARK: ICO

    /// The review's other file: 32 entries at the same bytes, each of which was read again.
    @Test func imagesThatShareBytesAreRefused() {
        let image = Self.png()
        #expect(DomainIconFile(rebuilding: Self.ico([(64, image), (64, image)])) != nil)
        #expect(DomainIconFile(rebuilding: Self.ico(Array(repeating: (64, image), count: 32), shared: true)) == nil)
        #expect(DomainIconFile(rebuilding: Self.ico([(64, image)]).dropLast()) == nil, "Past the end")
        var early = Self.ico([(64, image)])
        early[18] = 21
        #expect(DomainIconFile(rebuilding: early) == nil, "In the directory")
        #expect(DomainIconFile(rebuilding: Self.ico([(64, Self.ico([(64, image)]))])) == nil, "A file in a file")
    }

    @Test func onlyTheLargestImageListedIsRead() {
        let junk = Data(repeating: 1, count: 50)
        #expect(TestIcon.size(DomainIconImage.png(from: Self.ico([(16, junk), (64, Self.png()), (48, junk)]))) == "64x64")
        #expect(DomainIconFile(rebuilding: Self.ico([(48, Self.png()), (64, junk)])) == nil)
    }

    /// A palette's colours, and a bitmap's, are blue, green, red.
    @Test func aBitmapKeepsItsColours() throws {
        let colours = Data([1, 2, 3, 0, 50, 100, 200, 0]), every = [200, 100, 50, 255] as [UInt8]
        let cases: [(depth: Int, row: Data, colours: Data, listed: Int)] = [
            (1, Data(repeating: 0xFF, count: 8), colours, 0),
            (4, Data(repeating: 0x11, count: 24), colours, 2),
            (8, Data(repeating: 1, count: 48), colours + Data(count: 1016), 0),
            (24, Data((0..<48).flatMap { _ in [50, 100, 200] as [UInt8] }), Data(), 0),
            (32, Data((0..<48).flatMap { _ in [50, 100, 200, 255] as [UInt8] }), Data(), 0),
        ]
        for (depth, row, colours, listed) in cases {
            let image = Self.bitmap(depth: depth, row: row, colours: colours, listed: listed)
            let icon = DomainIconImage.png(from: Self.ico([(48, image)]))
            #expect(TestIcon.size(icon) == "48x48", "\(depth) bits")
            #expect(try Self.colour(icon) == every, "\(depth) bits")
        }
        let unmasked = Self.bitmap(depth: 32, row: cases[4].row, mask: false)
        #expect(try Self.colour(DomainIconImage.png(from: Self.ico([(48, unmasked)]))) == every, "No mask")
    }

    @Test func anyOtherBitmapIsRefused() {
        let row = Data(count: 48 * 4)
        let cases: [(String, Data)] = [
            ("packed", Self.bitmap(depth: 8, row: Data(count: 48), colours: Data(count: 1024), compression: 1)),
            ("a PNG or JPEG inside", Self.bitmap(depth: 32, row: row, compression: 5)),
            ("a palette of 4 billion", Self.bitmap(depth: 8, row: row, listed: 0xFFFF_FFFF)),
            ("16 bits", Self.bitmap(depth: 16, row: row)),
            ("rows missing", Self.bitmap(depth: 32, row: row.dropLast(8), mask: false)),
            ("31 pixels", Self.bitmap(side: 31, depth: 32, row: Data(count: 31 * 4))),
            ("257 pixels", Self.bitmap(side: 257, depth: 32, row: Data(count: 257 * 4))),
        ]
        for (name, image) in cases {
            #expect(DomainIconFile(rebuilding: Self.ico([(48, image)])) == nil, "\(name)")
        }
        #expect(DomainIconFile(rebuilding: Self.ico([(0, Self.bitmap(side: 256, depth: 32, row: Data(count: 1024)))])) != nil)
    }
}
