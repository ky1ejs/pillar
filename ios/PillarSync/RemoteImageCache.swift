import CryptoKit
import Foundation
import Synchronization

/// Disk bytes and MIME type of an approved, completely fetched remote image (FR-25, decision 0072).
/// The cache never hands out a file: reads and writes finish on its actor before eviction can run.
public actor RemoteImageCache {
    private struct Entry: Codable {
        let data: Data
        let mimeType: String
    }

    private let folder: URL
    private let limit: Int
    // Pages capture the generation when they are made, including requests waiting for a fetch slot.
    private nonisolated let epoch = Mutex(0)

    public nonisolated var generation: Int { epoch.withLock { $0 } }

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

    private func file(_ url: URL) -> URL {
        // The complete URL, including its query, but no readable mail URL in a filename.
        let key = SHA256.hash(data: Data(url.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined()
        return folder.appending(path: key + ".image")
    }

    public func image(at url: URL, generation: Int) -> (data: Data, mimeType: String)? {
        guard generation == self.generation, url.scheme?.lowercased() == "https" else { return nil }
        let location = file(url)
        guard let data = try? Data(contentsOf: location),
              let entry = try? PropertyListDecoder().decode(Entry.self, from: data),
              entry.mimeType.hasPrefix("image/") else { return nil }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: location.path)
        return (entry.data, entry.mimeType)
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
        try encoded.write(to: file(url), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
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
            size -= entry.size
        }
    }

    /// Invalidate all pages and their pending fetches before deleting the cache. A late answer can never recreate it.
    public func removeAllFiles() throws {
        epoch.withLock { $0 += 1 }
        if FileManager.default.fileExists(atPath: folder.path) {
            try FileManager.default.removeItem(at: folder)
        }
    }
}
