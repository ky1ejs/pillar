import CryptoKit
import Darwin
import Foundation
import ImageIO
import Synchronization

/// Disk bytes and MIME type of an approved, completely fetched remote image (FR-25, decision 0072).
/// The cache never hands out a file: reads and writes finish on its actor before eviction can run.
public actor RemoteImageCache {
    private struct Entry: Codable {
        let data: Data
        let mimeType: String
    }

    public struct ImageDimensions: Sendable {
        public let width: Int
        public let height: Int
    }

    private struct State {
        var generation = 0
        // Only entries read or stored by this cache, keyed by the same digest as their files.
        var dimensions: [String: ImageDimensions] = [:]
        private var oldestFirst: [String] = []

        mutating func remember(_ size: ImageDimensions?, for key: String) {
            forget(key)
            guard let size else { return }
            // Limit this in-memory index independently of the disk byte budget.
            if oldestFirst.count == 512 {
                dimensions.removeValue(forKey: oldestFirst.removeFirst())
            }
            dimensions[key] = size
            oldestFirst.append(key)
        }

        mutating func forget(_ key: String) {
            if dimensions.removeValue(forKey: key) != nil {
                oldestFirst.removeAll { $0 == key }
            }
        }

        mutating func signOut() {
            generation += 1
            dimensions.removeAll()
            oldestFirst.removeAll()
        }
    }

    private static let dimensionAttribute = "dev.kylejs.pillar.image-dimensions"
    private static let maximumLayoutLookups = 512
    // Existing entries do not have the attribute. A single fetched image can be up to 10 MiB.
    private static let legacyLayoutBytes = 16 * 1024 * 1024

    private let folder: URL
    private let limit: Int
    // Pages capture the generation when they are made, including requests waiting for a fetch slot.
    private nonisolated let state = Mutex(State())

    public nonisolated var generation: Int { state.withLock { $0.generation } }

    /// Read layout hints without marking an image as opened or waiting for its scheme request.
    /// Bound cold lookups and the amount of older cache data decoded before first measurement.
    public func knownDimensions(for urls: [URL], generation: Int) -> [URL: ImageDimensions] {
        guard generation == self.generation else { return [:] }
        var hints: [URL: ImageDimensions] = [:]
        var seen: Set<URL> = []
        var legacyBytesLeft = Self.legacyLayoutBytes
        for url in urls where url.scheme?.lowercased() == "https" && seen.insert(url).inserted {
            if seen.count > Self.maximumLayoutLookups { break }
            let key = Self.key(url)
            if let dimensions = state.withLock({ $0.dimensions[key] }) {
                hints[url] = dimensions
                continue
            }
            let location = file(key: key)
            if let dimensions = readHint(from: location) {
                state.withLock { $0.remember(dimensions, for: key) }
                hints[url] = dimensions
                continue
            }
            // Recover hints from older files when the page's migration budget permits it.
            guard legacyBytesLeft > 0,
                  let size = try? location.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                  size <= legacyBytesLeft else { continue }
            legacyBytesLeft -= size
            if let entry = readEntry(from: location),
               let dimensions = rememberDimensions(of: entry.data, key: key, location: location) {
                hints[url] = dimensions
            }
        }
        return hints
    }

    /// 256 MiB, independently of the attachment cache (decision 0072).
    public init(folder: URL, limit: Int = 256 * 1024 * 1024) {
        self.folder = folder
        self.limit = max(0, limit)
    }

    /// Beside the attachments. The folder is made lazily and excluded from backups.
    public static func defaultFolder() throws -> URL {
        try FileManager.default
            .url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appending(path: "Pillar", directoryHint: .isDirectory)
            .appending(path: "RemoteImages", directoryHint: .isDirectory)
    }

    private func prepareFolder() throws {
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        var location = folder
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try location.setResourceValues(values)
    }

    private static func key(_ url: URL) -> String {
        // The complete URL, including its query, but no readable mail URL in a filename.
        SHA256.hash(data: Data(url.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func file(key: String) -> URL {
        folder.appending(path: key + ".image")
    }

    private static func dimensions(of data: Data) -> ImageDimensions? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, width > 0,
              let height = properties[kCGImagePropertyPixelHeight] as? Int, height > 0 else { return nil }
        let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
        return (5...8).contains(orientation)
            ? ImageDimensions(width: height, height: width)
            : ImageDimensions(width: width, height: height)
    }

    private func readHint(from location: URL) -> ImageDimensions? {
        // Two positive Ints written in ASCII with one separating space fit in this buffer.
        var bytes = [UInt8](repeating: 0, count: 48)
        let count = bytes.withUnsafeMutableBytes {
            getxattr(location.path, Self.dimensionAttribute, $0.baseAddress, $0.count, 0, 0)
        }
        guard count > 0, count <= bytes.count else { return nil }
        let parts = String(decoding: bytes.prefix(count), as: UTF8.self).split(separator: " ")
        guard parts.count == 2, let width = Int(parts[0]), let height = Int(parts[1]),
              width > 0, height > 0 else { return nil }
        return ImageDimensions(width: width, height: height)
    }

    @discardableResult
    private func rememberDimensions(of data: Data, key: String, location: URL) -> ImageDimensions? {
        let dimensions = Self.dimensions(of: data)
        state.withLock { $0.remember(dimensions, for: key) }
        if let dimensions {
            let bytes = Array("\(dimensions.width) \(dimensions.height)".utf8)
            bytes.withUnsafeBytes {
                // The hint shares the image file's lifetime and protection. If unavailable, the bytes still work.
                _ = setxattr(location.path, Self.dimensionAttribute, $0.baseAddress, $0.count, 0, 0)
            }
        }
        return dimensions
    }

    public func image(at url: URL, generation: Int) -> (data: Data, mimeType: String)? {
        guard generation == self.generation, url.scheme?.lowercased() == "https" else { return nil }
        let key = Self.key(url)
        let location = file(key: key)
        guard let entry = readEntry(from: location) else {
            state.withLock { $0.forget(key) }
            return nil
        }
        if state.withLock({ $0.dimensions[key] == nil }) {
            rememberDimensions(of: entry.data, key: key, location: location)
        }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: location.path)
        return (entry.data, entry.mimeType)
    }

    private func readEntry(from location: URL) -> Entry? {
        guard let data = try? Data(contentsOf: location),
              let entry = try? PropertyListDecoder().decode(Entry.self, from: data),
              entry.mimeType.hasPrefix("image/") else { return nil }
        return entry
    }

    /// Only a successful complete fetch calls this. A sign-out or a cancelled load invalidates its write.
    public func store(_ data: Data, mimeType: String, at url: URL, generation: Int) throws {
        guard generation == self.generation, !Task.isCancelled, url.scheme?.lowercased() == "https",
              mimeType.hasPrefix("image/") else { return }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let encoded = try encoder.encode(Entry(data: data, mimeType: mimeType))
        guard encoded.count <= limit else { return }
        try prepareFolder()
        let key = Self.key(url)
        let location = file(key: key)
        try encoded.write(to: location, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        rememberDimensions(of: data, key: key, location: location)
        try evict()
    }

    private func evict() throws {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey]
        let files = try FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles])
        let entries = try files.filter { $0.pathExtension == "image" }.map { file in
            let values = try file.resourceValues(forKeys: keys)
            return (file: file, size: values.fileSize ?? 0, date: values.contentModificationDate ?? .distantPast)
        }
        var size = entries.reduce(0) { $0 + $1.size }
        for entry in entries.sorted(by: { $0.date < $1.date }) where size > limit {
            try FileManager.default.removeItem(at: entry.file)
            let key = entry.file.deletingPathExtension().lastPathComponent
            state.withLock { $0.forget(key) }
            size -= entry.size
        }
    }

    /// Invalidate all pages and their pending fetches before deleting the cache. A late answer can never recreate it.
    public func removeAllFiles() throws {
        state.withLock { $0.signOut() }
        if FileManager.default.fileExists(atPath: folder.path) {
            try FileManager.default.removeItem(at: folder)
        }
    }
}
