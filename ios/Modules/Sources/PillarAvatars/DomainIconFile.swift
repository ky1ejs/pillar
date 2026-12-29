import Foundation
import zlib

/// A site's icon file, read by the app itself before the system's image reader sees it (decision 0106). That reader
/// also unpacks what a file carries besides its image, such as compressed text, so 1 MiB could cost over 1 GB. Here the
/// container is checked and one image is written out again from the parts that draw it, so nothing else reaches it.
/// Only PNG, ICO and JPEG (decision 0161) are read, by their bytes and whatever type a site declares. The image's sides are
/// from 32 to 1024 pixels.
struct DomainIconFile {
    /// The most pixels a side may have.
    static let longestSide = 1024
    /// The rebuilt file: a PNG, a JPEG, or an ICO holding one bitmap.
    let data: Data
    /// The image's longer side, in pixels.
    let longerSide: Int

    /// The largest image in `data`. Nil when there is none to use, or the file isn't sound.
    init?(rebuilding data: Data) {
        let bytes = Bytes([UInt8](data)[...])
        guard let file = Self.png(bytes) ?? Self.ico(bytes) ?? Self.jpeg(bytes) else { return nil }
        self = file
    }

    private init(_ bytes: [UInt8], width: Int, height: Int) {
        data = Data(bytes)
        longerSide = max(width, height)
    }

    private static func mayUse(width: Int, height: Int) -> Bool {
        min(width, height) >= 32 && max(width, height) <= longestSide
    }

    /// Part of a file, whose every read is checked against its end.
    private struct Bytes {
        private let slice: ArraySlice<UInt8>
        var count: Int { slice.count }

        init(_ slice: ArraySlice<UInt8>) { self.slice = slice }

        subscript(_ start: Int, _ length: Int) -> ArraySlice<UInt8>? {
            guard start >= 0, length >= 0, start <= count, length <= count - start else { return nil }
            return slice[(slice.startIndex + start)...].prefix(length)
        }

        /// The unsigned number in `length` bytes, at most 4, the lowest first.
        func little(_ start: Int, _ length: Int) -> Int? {
            self[start, length]?.reversed().reduce(0) { $0 << 8 | Int($1) }
        }

        /// The unsigned number in `length` bytes, at most 4, the highest first.
        func big(_ start: Int, _ length: Int = 4) -> Int? { self[start, length]?.reduce(0) { $0 << 8 | Int($1) } }

        /// Where the pixels of a JPEG that begin at `start` end: at the first marker but a restart, which belongs to them.
        /// Nil if the file ends first.
        func endOfScan(from start: Int) -> Int? {
            slice.withUnsafeBufferPointer { bytes in
                var at = start
                while at + 1 < bytes.count {
                    if bytes[at] != 0xFF {
                        at += 1
                    } else if bytes[at + 1] == 0 || (0xD0...0xD7).contains(bytes[at + 1]) {
                        at += 2
                    } else {
                        return at
                    }
                }
                return nil
            }
        }
    }

    private static func little(_ value: Int, _ length: Int) -> [UInt8] {
        (0..<length).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
    }

    // MARK: PNG

    private static let signature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]

    /// Keeps `IHDR`, `PLTE`, `tRNS` and the pixels, as one `IDAT`. Every other chunk is stepped over unread, colour
    /// profiles and an animation's later frames among them.
    private static func png(_ file: Bytes) -> DomainIconFile? {
        guard file[0, signature.count].map(Array.init) == signature else { return nil }
        var header: Header?
        var kept: [String: ArraySlice<UInt8>] = [:]
        var pixels: [UInt8] = []
        var at = signature.count
        while let length = file.big(at), let name = file[at + 4, 4], let content = file[at + 8, length],
              let sum = file.big(at + 8 + length) {
            at += 12 + length
            let type = String(decoding: name, as: UTF8.self)
            guard header != nil || type == "IHDR" else { return nil }
            switch type {
            case "IHDR", "PLTE", "tRNS", "IDAT":
                guard checksum(name + content) == sum else { return nil }
                if type == "IDAT" {
                    pixels += content
                    continue
                }
                guard kept.updateValue(content, forKey: type) == nil else { return nil }
                if type == "IHDR" {
                    header = Header(Bytes(content))
                    if header == nil { return nil }
                }
            case "IEND":
                guard let header, let used = packedLength(pixels, unpacksTo: header.unpackedSize),
                      let colours = header.colours(palette: kept["PLTE"], transparency: kept["tRNS"]),
                      let start = kept["IHDR"] else { return nil }
                var rebuilt = signature + chunk("IHDR", start)
                for (type, content) in colours { rebuilt += chunk(type, content) }
                rebuilt += chunk("IDAT", pixels.prefix(used)) + chunk("IEND", [])
                return DomainIconFile(rebuilt, width: header.width, height: header.height)
            default:
                break
            }
        }
        return nil
    }

    /// What `IHDR` says of the image, when it is a kind PNG defines and a size an icon may have.
    private struct Header {
        let width: Int, height: Int
        private let bitsPerPixel: Int, kind: Int, isInterlaced: Bool

        init?(_ content: Bytes) {
            guard content.count == 13, let width = content.big(0), let height = content.big(4),
                  mayUse(width: width, height: height), let rest = content[8, 5].map(Array.init) else { return nil }
            let channels: Int, depths: Set<UInt8>
            switch rest[1] {
            case 0: (channels, depths) = (1, [1, 2, 4, 8, 16])
            case 2: (channels, depths) = (3, [8, 16])
            case 3: (channels, depths) = (1, [1, 2, 4, 8])
            case 4: (channels, depths) = (2, [8, 16])
            case 6: (channels, depths) = (4, [8, 16])
            default: return nil
            }
            guard depths.contains(rest[0]), rest[2] == 0, rest[3] == 0, rest[4] <= 1 else { return nil }
            self.width = width
            self.height = height
            bitsPerPixel = channels * Int(rest[0])
            kind = Int(rest[1])
            isInterlaced = rest[4] == 1
        }

        /// The exact size of the unpacked pixels: each row is a filter byte, then its pixels. At most about 8 MB.
        var unpackedSize: Int {
            func size(_ width: Int, _ height: Int) -> Int { height * (1 + (width * bitsPerPixel + 7) / 8) }
            guard isInterlaced else { return size(width, height) }
            // The seven passes: the first column and row of each, and the steps between them.
            let passes = [(0, 0, 8, 8), (4, 0, 8, 8), (0, 4, 4, 8), (2, 0, 4, 4), (0, 2, 2, 4), (1, 0, 2, 2), (0, 1, 1, 2)]
            return passes.reduce(0) { total, pass in
                total + size((width - pass.0 + pass.2 - 1) / pass.2, (height - pass.1 + pass.3 - 1) / pass.3)
            }
        }

        /// The colour chunks this kind of image draws with. Nil when one is missing or has the wrong length.
        func colours(palette: ArraySlice<UInt8>?, transparency: ArraySlice<UInt8>?) -> [(String, ArraySlice<UInt8>)]? {
            var chunks: [(String, ArraySlice<UInt8>)] = []
            let transparencyLengths: ClosedRange<Int>
            switch kind {
            case 0: transparencyLengths = 2...2
            case 2: transparencyLengths = 6...6
            case 3:
                guard let palette, palette.count.isMultiple(of: 3), (1...256).contains(palette.count / 3) else { return nil }
                chunks.append(("PLTE", palette))
                transparencyLengths = 0...palette.count / 3
            // The pixels hold their own transparency.
            default: return chunks
            }
            if let transparency {
                guard transparencyLengths.contains(transparency.count) else { return nil }
                chunks.append(("tRNS", transparency))
            }
            return chunks
        }
    }

    /// How many of `packed`'s bytes the zlib stream it starts with takes, when that is whole and unpacks to exactly
    /// `size` bytes. It stops soon after any more, and keeps none of what it unpacks.
    private static func packedLength(_ packed: [UInt8], unpacksTo size: Int) -> Int? {
        // zlib keeps this address, so it mustn't move.
        let stream = UnsafeMutablePointer<z_stream>.allocate(capacity: 1)
        stream.initialize(to: z_stream())
        defer { stream.deallocate() }
        guard inflateInit_(stream, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { return nil }
        defer { inflateEnd(stream) }
        var packed = packed
        return packed.withUnsafeMutableBufferPointer { input in
            stream.pointee.next_in = input.baseAddress
            stream.pointee.avail_in = uInt(input.count)
            return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 32_768) { output in
                var status = Z_OK
                while status == Z_OK, stream.pointee.total_out <= size {
                    stream.pointee.next_out = output.baseAddress
                    stream.pointee.avail_out = uInt(output.count)
                    status = inflate(stream, Z_NO_FLUSH)
                }
                return status == Z_STREAM_END && stream.pointee.total_out == size ? Int(stream.pointee.total_in) : nil
            }
        }
    }

    private static func chunk(_ type: String, _ content: ArraySlice<UInt8>) -> [UInt8] {
        let body = Array(type.utf8) + content
        return little(content.count, 4).reversed() + body + little(checksum(body[...]), 4).reversed()
    }

    private static func checksum(_ bytes: ArraySlice<UInt8>) -> Int {
        bytes.withUnsafeBufferPointer { Int(crc32(0, $0.baseAddress, uInt($0.count))) }
    }

    // MARK: ICO

    /// Takes the largest image the directory lists, and reads no other. A file with an image that overlaps another or
    /// the directory, or runs past the end, is refused.
    private static func ico(_ file: Bytes) -> DomainIconFile? {
        guard file.little(0, 2) == 0, file.little(2, 2) == 1, let count = file.little(4, 2) else { return nil }
        var images: [(range: Range<Int>, side: Int, depth: Int)] = []
        for entry in 0..<count {
            let at = 6 + 16 * entry
            guard let width = file.little(at, 1), let height = file.little(at + 1, 1), let depth = file.little(at + 6, 2),
                  let length = file.little(at + 8, 4), let start = file.little(at + 12, 4),
                  length > 0, file[start, length] != nil else { return nil }
            // A side of 256 or more is listed as 0.
            images.append((start..<start + length, min(width == 0 ? 256 : width, height == 0 ? 256 : height), depth))
        }
        var end = 6 + 16 * count
        for image in images.sorted(by: { $0.range.lowerBound < $1.range.lowerBound }) {
            guard image.range.lowerBound >= end else { return nil }
            end = image.range.upperBound
        }
        guard let largest = images.max(by: { ($0.side, $0.depth) < ($1.side, $1.depth) }),
              let image = file[largest.range.lowerBound, largest.range.count].map(Bytes.init) else { return nil }
        return png(image) ?? bitmap(image)
    }

    /// An uncompressed bitmap of at most 256 pixels a side, as icons hold them: a 40-byte header, a palette for 8 bits a
    /// pixel or fewer, the pixels, and a mask of one bit each. It is written out as an ICO with that image only.
    private static func bitmap(_ image: Bytes) -> DomainIconFile? {
        guard image.little(0, 4) == 40, let width = image.little(4, 4), let bothHeights = image.little(8, 4),
              let depth = image.little(14, 2), image.little(16, 4) == 0, let listed = image.little(32, 4),
              // The height counts the pixels and the mask.
              bothHeights.isMultiple(of: 2), mayUse(width: width, height: bothHeights / 2),
              max(width, bothHeights / 2) <= 256, [1, 4, 8, 24, 32].contains(depth) else { return nil }
        let height = bothHeights / 2, most = depth <= 8 ? 1 << depth : 0
        let colours = listed == 0 ? most : listed
        // Rows end on a multiple of 4 bytes.
        let maskLength = (width + 31) / 32 * 4 * height
        guard colours <= most, let palette = image[40, colours * 4],
              let pixels = image[40 + palette.count, (width * depth + 31) / 32 * 4 * height],
              // Some files leave the mask out where the pixels hold their own transparency.
              let mask = image[40 + palette.count + pixels.count, maskLength]
                ?? (depth == 32 ? [UInt8](repeating: 0, count: maskLength)[...] : nil) else { return nil }
        var header = little(40, 4) + little(width, 4) + little(bothHeights, 4) + little(1, 2) + little(depth, 2)
        header += [UInt8](repeating: 0, count: 24)
        // The system's reader expects a whole palette, however few colours the file listed.
        let whole = palette + [UInt8](repeating: 0, count: (most - colours) * 4)
        let length = header.count + whole.count + pixels.count + mask.count
        var file = little(0, 2) + little(1, 2) + little(1, 2)
        file += little(width, 1) + little(height, 1) + little(0, 2) + little(1, 2) + little(depth, 2)
        file += little(length, 4) + little(22, 4)
        return DomainIconFile(file + header + whole + pixels + mask, width: width, height: height)
    }

    // MARK: JPEG

    /// The most passes a progressive JPEG may take over its pixels. The usual encoders take about ten. A pass can be a few
    /// bytes long and still make the system's reader visit every block, so without a limit 1 MiB could hold 60,000.
    private static let scanLimit = 32

    /// Takes a baseline or progressive JPEG of 8 bits in grey or three colours. Keeps the frame's header, the tables and the
    /// pixels, each checked, in their order. Everything else is stepped over: Exif and its thumbnail, colour profiles and
    /// comments. Of those only what tells that the three colours are red, green and blue is read, and such a file is refused:
    /// they are nearly always a brightness and two tints, which a header of the app's own then says.
    private static func jpeg(_ file: Bytes) -> DomainIconFile? {
        guard file.big(0, 2) == 0xFFD8 else { return nil }
        var frame: Frame?, tables = Tables(), kept: [UInt8] = [], scans = 0
        var isJFIF = false, adobeTransform: UInt8?
        var at = 2
        while file.big(at, 1) == 0xFF, let marker = file.big(at + 1, 1) {
            // Any number of these may come before a marker.
            if marker == 0xFF {
                at += 1
                continue
            }
            if marker == 0xD9 {
                guard let frame, frame.isWhole, isJFIF || !(adobeTransform.map { $0 == 0 } ?? frame.isNamedRGB) || frame.isGrey
                else { return nil }
                let header = segment(0xE0, Array("JFIF".utf8) + [0, 1, 1, 0, 0, 1, 0, 1, 0, 0])
                return DomainIconFile([0xFF, 0xD8] + header + kept + [0xFF, 0xD9], width: frame.width, height: frame.height)
            }
            guard let length = file.big(at + 2, 2), length >= 2, let content = file[at + 4, length - 2].map(Array.init)
            else { return nil }
            at += 2 + length
            switch marker {
            case 0xE0: isJFIF = isJFIF || content.starts(with: Array("JFIF".utf8) + [0])
            case 0xEE: if content.count >= 12, content.starts(with: "Adobe".utf8) { adobeTransform = content[11] }
            case 0xE1...0xED, 0xEF, 0xFE: break
            case 0xDB:
                guard tables.addQuantization(content) else { return nil }
                kept += segment(marker, content)
            case 0xC4:
                guard tables.addHuffman(content) else { return nil }
                kept += segment(marker, content)
            case 0xDD:
                guard content.count == 2 else { return nil }
                kept += segment(marker, content)
            case 0xC0, 0xC2:
                guard frame == nil, let header = Frame(content, isProgressive: marker == 0xC2) else { return nil }
                frame = header
                kept += segment(marker, content)
            case 0xDA:
                scans += 1
                guard scans <= scanLimit, frame?.addScan(content, tables) == true, let end = file.endOfScan(from: at),
                      let pixels = file[at, end - at] else { return nil }
                kept += segment(marker, content) + pixels
                at = end
            default: return nil
            }
        }
        return nil
    }

    private static func segment(_ marker: Int, _ content: [UInt8]) -> [UInt8] {
        [0xFF, UInt8(marker)] + little(content.count + 2, 2).reversed() + content
    }

    /// Which of a JPEG's tables have come so far, by number. A later one may replace an earlier.
    private struct Tables {
        private(set) var quantization = Set<UInt8>(), direct = Set<UInt8>(), alternating = Set<UInt8>()

        /// Tables of 8 bits, each its number and 64 values. False if `content` is anything else.
        mutating func addQuantization(_ content: [UInt8]) -> Bool {
            guard !content.isEmpty, content.count.isMultiple(of: 65) else { return false }
            for at in stride(from: 0, to: content.count, by: 65) {
                guard content[at] <= 3 else { return false }
                quantization.insert(content[at])
            }
            return true
        }

        /// Huffman tables, each its kind and number, how many codes there are of each length from 1 to 16 bits, and their
        /// values. False if `content` is anything else, or more codes are given than their lengths have room for.
        mutating func addHuffman(_ content: [UInt8]) -> Bool {
            var rest = content[...]
            while let name = rest.first {
                let counts = rest.dropFirst().prefix(16)
                guard counts.count == 16, name & 0x0F <= 3, name >> 4 <= 1 else { return false }
                var room = 1, total = 0
                for count in counts {
                    room = room * 2 - Int(count)
                    total += Int(count)
                    guard room >= 0 else { return false }
                }
                rest = rest.dropFirst(17)
                guard (1...256).contains(total), rest.count >= total else { return false }
                rest = rest.dropFirst(total)
                if name >> 4 == 0 { direct.insert(name & 0x0F) } else { alternating.insert(name & 0x0F) }
            }
            return !content.isEmpty
        }
    }

    /// What a JPEG's frame header says of the image, and which of its colours have had pixels.
    private struct Frame {
        let width: Int, height: Int
        private let isProgressive: Bool
        /// Each colour's name and the number of its quantization table.
        private let colours: [(name: UInt8, table: UInt8)]
        private var drawn = Set<UInt8>()

        init?(_ content: [UInt8], isProgressive: Bool) {
            let bytes = Bytes(content[...])
            guard content.count >= 6, content[0] == 8, let height = bytes.big(1, 2), let width = bytes.big(3, 2),
                  mayUse(width: width, height: height), [1, 3].contains(content[5]),
                  content.count == 6 + 3 * Int(content[5]) else { return nil }
            var colours: [(name: UInt8, table: UInt8)] = [], blocks = 0
            for at in stride(from: 6, to: content.count, by: 3) {
                let name = content[at], across = content[at + 1] >> 4, down = content[at + 1] & 0x0F
                guard !colours.contains(where: { $0.name == name }), (1...4).contains(across), (1...4).contains(down)
                else { return nil }
                blocks += Int(across * down)
                colours.append((name, content[at + 2]))
            }
            // The format's own limit for colours drawn together.
            guard colours.count == 1 || blocks <= 10 else { return nil }
            self.width = width
            self.height = height
            self.isProgressive = isProgressive
            self.colours = colours
        }

        var isWhole: Bool { drawn.count == colours.count }
        var isGrey: Bool { colours.count == 1 }
        /// Whether the colours are named R, G and B, which in a file with no other word on it means what it says.
        var isNamedRGB: Bool { colours.map(\.name) == Array("RGB".utf8) }

        /// Whether the scan whose header is `content` is one the format allows here, with the tables it draws with. In a
        /// baseline file each colour has one, and in a progressive one the first gives its average shades.
        mutating func addScan(_ content: [UInt8], _ tables: Tables) -> Bool {
            guard let count = content.first.map(Int.init), (1...colours.count).contains(count),
                  content.count == 4 + 2 * count else { return false }
            let first = content[1 + 2 * count], last = content[2 + 2 * count]
            let high = content[3 + 2 * count] >> 4, low = content[3 + 2 * count] & 0x0F
            if isProgressive {
                guard first == 0 ? last == 0 : count == 1 && first <= last && last <= 63,
                      low <= 13, high == 0 || high == low + 1 else { return false }
            } else {
                guard first == 0, last == 63, high == 0, low == 0 else { return false }
            }
            let isLater = first > 0 || high > 0
            var names = Set<UInt8>()
            for at in stride(from: 1, to: 1 + 2 * count, by: 2) {
                let name = content[at], direct = content[at + 1] >> 4, alternating = content[at + 1] & 0x0F
                guard let colour = colours.first(where: { $0.name == name }), names.insert(name).inserted,
                      tables.quantization.contains(colour.table), isLater || tables.direct.contains(direct),
                      last == 0 || tables.alternating.contains(alternating), drawn.contains(name) == isLater
                else { return false }
            }
            drawn.formUnion(names)
            return true
        }
    }
}
