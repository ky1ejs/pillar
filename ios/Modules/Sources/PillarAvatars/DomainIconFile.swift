import Foundation
import zlib

/// A site's icon file, read by the app itself before the system's image reader sees it (decision 0106). That reader
/// also unpacks what a file carries besides its image, such as compressed text, so 1 MiB could cost over 1 GB. Here the
/// container is checked and one image is written out again from the parts that draw it, so nothing else reaches it.
/// Only PNG and ICO are read. The image's sides are from 32 to 1024 pixels.
struct DomainIconFile {
    /// The rebuilt file: a PNG, or an ICO holding one bitmap.
    let data: Data
    /// The image's longer side, in pixels.
    let longerSide: Int

    /// The largest image in `data`. Nil when there is none to use, or the file isn't sound.
    init?(rebuilding data: Data) {
        let bytes = Bytes([UInt8](data)[...])
        guard let file = Self.png(bytes) ?? Self.ico(bytes) else { return nil }
        self = file
    }

    private init(_ bytes: [UInt8], width: Int, height: Int) {
        data = Data(bytes)
        longerSide = max(width, height)
    }

    private static func mayUse(width: Int, height: Int) -> Bool {
        min(width, height) >= 32 && max(width, height) <= 1024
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

        /// The unsigned number in 4 bytes, the highest first.
        func big(_ start: Int) -> Int? { self[start, 4]?.reduce(0) { $0 << 8 | Int($1) } }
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
}
