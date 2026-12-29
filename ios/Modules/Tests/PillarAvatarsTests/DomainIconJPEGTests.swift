import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import PillarAvatars

/// What of a site's JPEG icon reaches the system's image reader (decision 0161).
@Suite(.timeLimit(.minutes(10)))
struct DomainIconJPEGTests {
    // MARK: Files

    private static func segment(_ marker: UInt8, _ content: [UInt8]) -> [UInt8] {
        [0xFF, marker, UInt8((content.count + 2) >> 8), UInt8((content.count + 2) & 0xFF)] + content
    }

    /// `image` as the system writes it.
    private static func jpeg(_ image: CGImage, isProgressive: Bool = false, quality: Double = 0.9) throws -> [UInt8] {
        let file = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(file, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, [
            kCGImageDestinationLossyCompressionQuality: quality,
            kCGImagePropertyJFIFDictionary: [kCGImagePropertyJFIFIsProgressive: isProgressive],
        ] as CFDictionary)
        #expect(CGImageDestinationFinalize(destination))
        let bytes = [UInt8](file as Data)
        #expect(markers(bytes).contains(isProgressive ? 0xC2 : 0xC0))
        return bytes
    }

    /// One colour all over, `width` by `height` pixels.
    private static func plain(_ width: Int, _ height: Int, isProgressive: Bool = false) throws -> [UInt8] {
        try jpeg(#require(TestImage.read(TestImage.png(width, height) { context in
            context.setFillColor(red: 200 / 255, green: 100 / 255, blue: 50 / 255, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        })), isProgressive: isProgressive)
    }

    /// The markers of a file with no fill bytes, and where each is.
    private static func places(_ file: [UInt8]) -> [(marker: UInt8, at: Int)] {
        var places: [(marker: UInt8, at: Int)] = [], at = 2
        while at + 1 < file.count {
            // Pixels, up to the next marker.
            guard file[at] == 0xFF, file[at + 1] != 0, !(0xD0...0xD7).contains(file[at + 1]) else {
                at += 1
                continue
            }
            places.append((file[at + 1], at))
            guard file[at + 1] != 0xD9 else { break }
            at += 2 + Int(file[at + 2]) << 8 + Int(file[at + 3])
        }
        return places
    }

    private static func markers(_ file: [UInt8]) -> [UInt8] { places(file).map(\.marker) }

    /// `file` with every segment of `marker` taken out.
    private static func dropping(_ marker: UInt8, from file: [UInt8]) -> [UInt8] {
        places(file).reversed().filter { $0.marker == marker }.reduce(into: file) { file, place in
            file.removeSubrange(place.at..<place.at + 2 + Int(file[place.at + 2]) << 8 + Int(file[place.at + 3]))
        }
    }

    /// `file` with the byte `offset` after its first `marker` changed.
    private static func changing(_ marker: UInt8, _ offset: Int, to value: UInt8, in file: [UInt8]) throws -> [UInt8] {
        var file = file
        file[try #require(places(file).first { $0.marker == marker }).at + offset] = value
        return file
    }

    private static func icon(_ file: [UInt8]) -> Data? { DomainIconImage.png(from: Data(file)) }

    /// The colour of the middle of `icon`, as red, green and blue.
    private static func colour(_ icon: Data?) throws -> [Int] {
        let image = try #require(icon.flatMap(TestImage.read))
        var pixel = [UInt8](repeating: 0, count: 4)
        let context = try #require(CGContext(
            data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: -image.width / 2, y: -image.height / 2, width: image.width, height: image.height))
        return pixel.prefix(3).map(Int.init)
    }

    private static func isNear(_ colour: [Int], _ other: [Int]) -> Bool { zip(colour, other).allSatisfy { abs($0 - $1) <= 6 } }

    // MARK: What is taken

    @Test(arguments: [false, true])
    func aJPEGIsTaken(isProgressive: Bool) throws {
        for (width, height, kept) in [(32, 32, "32x32"), (180, 180, "120x120"), (400, 200, "120x60"), (1_024, 1_024, "120x120")] {
            let icon = Self.icon(try Self.plain(width, height, isProgressive: isProgressive))
            #expect(TestIcon.size(icon) == kept)
            #expect(try Self.isNear(Self.colour(icon), [200, 100, 50]), "\(width)x\(height)")
        }
    }

    @Test func aGreyJPEGIsTaken() throws {
        let context = try #require(CGContext(
            data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue))
        context.setFillColor(gray: 0.5, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        for isProgressive in [false, true] {
            #expect(TestIcon.size(Self.icon(try Self.jpeg(#require(context.makeImage()), isProgressive: isProgressive))) == "64x64")
        }
    }

    /// Exif with a thumbnail of its own, a colour profile, Photoshop's and any other maker's data and comments, before and
    /// between the parts that draw the image, and bytes after its end.
    @Test(arguments: [false, true])
    func onlyThePartsThatDrawAJPEGAreKept(isProgressive: Bool) throws {
        let plain = try Self.plain(64, 64, isProgressive: isProgressive), secret = Array("HIDDEN".utf8)
        let extras = [
            Self.segment(0xE1, Array("Exif\0\0".utf8) + secret + (try Self.plain(32, 32))),
            Self.segment(0xE1, Array("http://ns.adobe.com/xap/1.0/\0".utf8) + secret),
            Self.segment(0xE2, Array("ICC_PROFILE\0".utf8) + [1, 1] + secret), Self.segment(0xED, secret), Self.segment(0xEF, secret),
            Self.segment(0xFE, secret), Self.segment(0xE0, Array("JFXX\0".utf8) + secret),
        ].flatMap { $0 }
        let scan = try #require(Self.places(plain).first { $0.marker == 0xDA }).at
        var file = plain[..<2] + extras + plain[2..<scan]
        file += [0xFF, 0xFF, 0xFF] + extras + plain[scan...] + secret
        let kept = [UInt8](try #require(DomainIconFile(rebuilding: Data(file))).data)
        #expect(Data(kept).range(of: Data(secret)) == nil)
        #expect(Set(Self.markers(kept)).isSubset(of: [0xE0, 0xDB, 0xC4, 0xDD, 0xC0, 0xC2, 0xDA, 0xD9]))
        #expect(Self.markers(kept).filter { $0 == 0xE0 }.count == 1)
        #expect(try Self.isNear(Self.colour(Self.icon(Array(file))), [200, 100, 50]))
    }

    /// Without a word on it the three colours are a brightness and two tints. A header of Adobe's can say that they are red,
    /// green and blue, and so can their names, which the system's reader would take for the other kind. One of JFIF's says
    /// that they aren't.
    @Test func aJPEGOfRedGreenAndBlueIsRefused() throws {
        let plain = Self.dropping(0xE0, from: Self.dropping(0xEE, from: try Self.plain(64, 64)))
        let tints = [200, 100, 50]
        func adobe(_ transform: UInt8) -> [UInt8] {
            Self.segment(0xEE, Array("Adobe".utf8) + [0, 100, 0, 0, 0, 0, transform])
        }
        func with(_ header: [UInt8], _ file: [UInt8]) -> Data? { Self.icon(file[..<2] + header + file[2...]) }
        let jfif = Self.segment(0xE0, Array("JFIF\0".utf8) + [1, 1, 0, 0, 1, 0, 1, 0, 0])
        for header in [[], adobe(1), jfif, jfif + adobe(0)] {
            #expect(try Self.isNear(Self.colour(with(header, plain)), tints), "\(header)")
        }
        #expect(with(adobe(0), plain) == nil)
        // The names are in the frame's header and in each scan's.
        var named = plain
        let frame = try #require(Self.places(plain).first { $0.marker == 0xC0 }).at
        let scan = try #require(Self.places(plain).first { $0.marker == 0xDA }).at
        for (index, name) in "RGB".utf8.enumerated() {
            named[frame + 10 + 3 * index] = name
            named[scan + 5 + 2 * index] = name
        }
        #expect(with([], named) == nil && with(adobe(0), named) == nil)
        #expect(try Self.isNear(Self.colour(with(jfif, named)), tints))
    }

    // MARK: What is refused

    @Test func anyOtherJPEGIsRefused() throws {
        let sound = try Self.plain(64, 64), places = Self.places(sound)
        func at(_ marker: UInt8) throws -> Int { try #require(places.first { $0.marker == marker }).at }
        func inserting(_ bytes: [UInt8], at place: Int) -> [UInt8] { sound[..<place] + bytes + sound[place...] }
        let frame = Array(sound[try at(0xC0)..<(try at(0xC0)) + 19])
        let scan = try at(0xDA)
        var cases: [(String, [UInt8])] = [
            ("cut off in its pixels", Array(sound.dropLast(40))), ("no end", Array(sound.dropLast(2))),
            ("a segment longer than the file", Array(sound.prefix(2)) + [0xFF, 0xE1, 0xFF, 0xFF, 0]),
            ("a segment of no length", Array(sound.prefix(2)) + [0xFF, 0xE1, 0, 1] + sound.dropFirst(2)),
            ("bytes between segments", inserting([0], at: scan)), ("two frames", inserting(frame, at: scan)),
            ("a scan before the frame", Array(sound.prefix(2)) + sound[scan..<scan + 14] + sound.dropFirst(2)),
            ("a restart outside the pixels", inserting([0xFF, 0xD0], at: scan)),
            ("a second start", inserting([0xFF, 0xD8], at: scan)),
            ("no quantization tables", Self.dropping(0xDB, from: sound)), ("no Huffman tables", Self.dropping(0xC4, from: sound)),
            ("no frame", Self.dropping(0xC0, from: sound)),
            ("the same pixels twice", Array(sound.dropLast(2)) + sound[scan...]),
            ("a height to come later", try Self.changing(0xC0, 6, to: 0, in: sound)),
            ("12 bits", try Self.changing(0xC0, 4, to: 12, in: sound)), ("two names alike", try Self.changing(0xC0, 13, to: 1, in: sound)),
            ("a colour of no size", try Self.changing(0xC0, 11, to: 0x01, in: sound)),
            ("a colour too large", try Self.changing(0xC0, 11, to: 0x44, in: sound)),
            ("a table of 16 bits", try Self.changing(0xDB, 4, to: 0x10, in: sound)),
            ("a table numbered 4", try Self.changing(0xDB, 4, to: 4, in: sound)),
            ("more codes than there is room for", try Self.changing(0xC4, 5, to: 3, in: sound)),
            ("a scan of part of the image", try Self.changing(0xDA, 12, to: 5, in: sound)),
            ("a scan of a colour there is none of", try Self.changing(0xDA, 5, to: 9, in: sound)),
            ("31 pixels", try Self.plain(64, 31)), ("1025 pixels", try Self.plain(1_025, 40)),
            ("nothing", [0xFF, 0xD8]), ("only an end", [0xFF, 0xD8, 0xFF, 0xD9]),
        ]
        // Lossless, arithmetic, extended and other frames.
        for marker: UInt8 in [0xC1, 0xC3, 0xC5, 0xC9, 0xCA, 0xCF] {
            cases.append(("frame \(marker)", try Self.changing(0xC0, 1, to: marker, in: sound)))
        }
        #expect(DomainIconFile(rebuilding: Data(sound)) != nil)
        for (name, file) in cases { #expect(DomainIconFile(rebuilding: Data(file)) == nil, "\(name)") }
    }

    /// Four inks, as print files have, which a browser and the system draw differently.
    @Test func aJPEGOfFourInksIsRefused() throws {
        let context = try #require(CGContext(
            data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceCMYK(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue))
        #expect(DomainIconFile(rebuilding: Data(try Self.jpeg(#require(context.makeImage())))) == nil)
    }

    // MARK: What a decode may cost

    /// A 1024 by 1024 image in whole colours, whose every pass but the first is 17 bytes long and visits every block.
    private static func thinPasses(_ count: Int) -> [UInt8] {
        let one: [UInt8] = [1] + [UInt8](repeating: 0, count: 15)
        var file: [UInt8] = [0xFF, 0xD8] + segment(0xDB, [0] + [UInt8](repeating: 1, count: 64))
        file += segment(0xC2, [8, 4, 0, 4, 0, 3, 1, 0x11, 0, 2, 0x11, 0, 3, 0x11, 0])
        file += segment(0xC4, [0x00] + one + [0] + [0x10] + one + [0xE0])
        file += segment(0xDA, [3, 1, 0, 2, 0, 3, 0, 0, 0, 0x01]) + [UInt8](repeating: 0, count: 16_384 * 3 / 8)
        for pass in 1..<count { file += segment(0xDA, [1, UInt8(pass % 3 + 1), 0, 1, 63, 0x01]) + [0, 0, 0] }
        return file + [0xFF, 0xD9]
    }

    /// Without a limit, 1 MiB holds 60,000 passes, each over the whole image.
    @Test func thePassesAreBounded() {
        #expect(TestIcon.size(Self.icon(Self.thinPasses(32))) == "120x120")
        #expect(DomainIconFile(rebuilding: Data(Self.thinPasses(33))) == nil)
    }

    /// The largest images allowed, with as much in them as 1 MiB holds.
    @Test func theCostliestJPEGsAreReadInTime() throws {
        var random = SystemRandomNumberGenerator()
        let side = 1_024, pixels = Data((0..<side * side * 4).map { _ in UInt8.random(in: 28...228, using: &random) })
        let provider = try #require(CGDataProvider(data: pixels as CFData))
        let noise = try #require(CGImage(
            width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: side * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let plain = try Self.plain(side, side), scan = try #require(Self.places(plain).first { $0.marker == 0xDA }).at
        let table = Self.segment(0xC4, [0x03] + [UInt8](repeating: 0, count: 15) + [255] + [UInt8](repeating: 0, count: 255))
        var tables = Array(plain[..<scan]), restarts = tables
        for _ in 0..<3_600 { tables += table }
        tables += plain[scan...]
        restarts += Self.segment(0xDD, [0, 1]) + plain[scan..<scan + 14]
        for number in 0..<330_000 { restarts += [0, 0xFF, 0xD0 + UInt8(number % 8)] }
        restarts += [0xFF, 0xD9]
        var costs: [String] = []
        for (name, file) in [
            ("noise", try Self.jpeg(noise, quality: 0.6)), ("noise, progressive", try Self.jpeg(noise, isProgressive: true, quality: 0.6)),
            ("thin passes", Self.thinPasses(32)), ("tables", tables), ("restarts", restarts),
        ] {
            #expect(file.count <= DomainIconFetcher.byteLimit, "\(name): \(file.count) bytes")
            #expect(DomainIconFile(rebuilding: Data(file)) != nil, "\(name)")
            let start = ContinuousClock.now
            _ = Self.icon(file)
            let time = ContinuousClock.now - start
            costs.append("\(name), \(file.count) bytes: \(time)")
            // The slowest took 0.2 seconds at background priority, waits for other tests included.
            #expect(time < .seconds(10), "\(name)")
        }
        Attachment.record(Data(costs.joined(separator: "\n").utf8), named: "jpeg-costs.txt")
    }
}
