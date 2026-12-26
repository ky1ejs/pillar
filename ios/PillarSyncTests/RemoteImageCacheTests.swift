import Darwin
import Foundation
import Testing
@testable import PillarSync

struct RemoteImageCacheTests {
    private let a = URL(string: "https://images.example.com/image.png?a")!
    private let b = URL(string: "https://images.example.com/image.png?b")!
    private let c = URL(string: "https://images.example.com/image.png?c")!
    // A synthetic 1-by-1 PNG with an intrinsic size ImageIO can read.
    private let bytes = Data(base64Encoded: """
        iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+y9WQAAAAASUVORK5CYII=
        """)!
    private var folder: URL { FileManager.default.temporaryDirectory.appending(path: "RemoteImageCache-\(UUID())") }

    /// FR-25: only the latest two entries fit, including the bytes storing their MIME type.
    @Test func evictsLeastRecentlyReadFile() async throws {
        let folder = folder
        defer { try? FileManager.default.removeItem(at: folder) }
        let roomy = RemoteImageCache(folder: folder)
        try await roomy.store(bytes, mimeType: "image/png", at: a, generation: roomy.generation)
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey])
        let file = try #require(files.first)
        let size = try #require(file.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        let cache = RemoteImageCache(folder: folder, limit: size * 2)
        try await cache.store(bytes, mimeType: "image/png", at: b, generation: cache.generation)
        #expect(await cache.knownDimensions(for: [b], generation: cache.generation)[b]?.width == 1)
        // Age b so the subsequent read of a makes it unambiguously newer.
        for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSinceNow: -60)], ofItemAtPath: file.path)
        }
        #expect(await cache.knownDimensions(for: [a], generation: cache.generation)[a]?.width == 1)
        #expect(await cache.image(at: a, generation: cache.generation)?.data == bytes)
        try await cache.store(bytes, mimeType: "image/png", at: c, generation: cache.generation)
        #expect(await cache.image(at: a, generation: cache.generation)?.mimeType == "image/png")
        #expect(await cache.knownDimensions(for: [b], generation: cache.generation)[b] == nil)
        #expect(await cache.image(at: b, generation: cache.generation) == nil)
        #expect(await cache.image(at: c, generation: cache.generation)?.data == bytes)
        #expect(try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).count == 2)
    }

    @Test func restoresAndBackfillsLayoutHintsWithoutTouchingTheLastOpenedDate() async throws {
        let folder = folder
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = RemoteImageCache(folder: folder)
        try await cache.store(bytes, mimeType: "image/png", at: a, generation: cache.generation)
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        let file = try #require(files.first)
        let attribute = "dev.kylejs.pillar.image-dimensions"
        #expect(getxattr(file.path, attribute, nil, 0, 0, 0) > 0)
        let restarted = RemoteImageCache(folder: folder)
        let originalDate = Date(timeIntervalSince1970: 1_000_000_000)
        try FileManager.default.setAttributes([.modificationDate: originalDate], ofItemAtPath: file.path)
        #expect(await restarted.knownDimensions(for: [a], generation: restarted.generation)[a]?.width == 1)

        try #require(removexattr(file.path, attribute, 0) == 0)
        let legacy = RemoteImageCache(folder: folder)
        #expect(await legacy.knownDimensions(for: [a], generation: legacy.generation)[a]?.height == 1)
        #expect(getxattr(file.path, attribute, nil, 0, 0, 0) > 0)
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        #expect(attributes[.modificationDate] as? Date == originalDate)
    }

    @Test func precedingMissesPreserveWarmAndPersistedLayoutHints() async throws {
        let folder = folder
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = RemoteImageCache(folder: folder)
        try await cache.store(bytes, mimeType: "image/png", at: a, generation: cache.generation)
        try await cache.store(bytes, mimeType: "image/png", at: b, generation: cache.generation)
        let misses = (0..<513).map { URL(string: "https://images.example.com/missing/\($0)")! }
        let urls = misses + [a, b]
        let warm = await cache.knownDimensions(for: urls, generation: cache.generation)
        #expect(warm.count == 2)
        #expect(warm[a]?.width == 1)
        #expect(warm[b]?.width == 1)

        let restarted = RemoteImageCache(folder: folder)
        let cold = await restarted.knownDimensions(for: urls, generation: restarted.generation)
        #expect(cold.count == 2)
        #expect(cold[a]?.width == 1)
        #expect(cold[b]?.width == 1)
    }

    @Test func restoresBothLargeLegacyImagesInTheFirstBatch() async throws {
        let folder = folder
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = RemoteImageCache(folder: folder)
        // A 24-bit, 2048 × 1536 BMP with zero-filled pixels. Each file is just over 9 MiB.
        let header: [UInt8] = [
            0x42, 0x4D, 0x36, 0, 0x90, 0, 0, 0, 0, 0, 54, 0, 0, 0,
            40, 0, 0, 0, 0, 8, 0, 0, 0, 6, 0, 0, 1, 0, 24, 0,
            0, 0, 0, 0, 0, 0, 0x90, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        ]
        var bitmap = Data(header)
        bitmap.append(Data(count: 2048 * 1536 * 3))
        try await cache.store(bitmap, mimeType: "image/bmp", at: a, generation: cache.generation)
        try await cache.store(bitmap, mimeType: "image/bmp", at: b, generation: cache.generation)
        let attribute = "dev.kylejs.pillar.image-dimensions"
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        try #require(files.count == 2)
        for file in files {
            try #require(removexattr(file.path, attribute, 0) == 0)
        }

        let restarted = RemoteImageCache(folder: folder)
        let hints = await restarted.knownDimensions(for: [a, b], generation: restarted.generation)
        for url in [a, b] {
            #expect(hints[url]?.width == 2048)
            #expect(hints[url]?.height == 1536)
        }
        for file in files {
            #expect(getxattr(file.path, attribute, nil, 0, 0, 0) > 0)
        }
    }

    /// FR-25: neither an oversized entry nor an HTTP URL or non-image response can become a cache entry.
    @Test func oversizedAndRefusedEntriesStayOffDisk() async throws {
        let folder = folder
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = RemoteImageCache(folder: folder, limit: 1)
        try await cache.store(bytes, mimeType: "image/png", at: a, generation: cache.generation)
        #expect(await cache.image(at: a, generation: cache.generation) == nil)
        let roomy = RemoteImageCache(folder: folder)
        try await roomy.store(bytes, mimeType: "text/css", at: a, generation: roomy.generation)
        try await roomy.store(bytes, mimeType: "image/png", at: URL(string: "http://example.com/a")!,
                              generation: roomy.generation)
        #expect(!FileManager.default.fileExists(atPath: folder.path))
    }

    /// FR-25: sign-out removes the folder and rejects an answer from an earlier generation.
    @Test func signOutRejectsLateWrites() async throws {
        let folder = folder
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = RemoteImageCache(folder: folder)
        let previous = cache.generation
        try await cache.store(bytes, mimeType: "image/png", at: a, generation: previous)
        #expect(await cache.knownDimensions(for: [a], generation: previous)[a]?.height == 1)
        try await cache.removeAllFiles()
        try await cache.store(bytes, mimeType: "image/png", at: b, generation: previous)
        #expect(await cache.knownDimensions(for: [a], generation: previous)[a] == nil)
        #expect(await cache.knownDimensions(for: [a], generation: cache.generation)[a] == nil)
        #expect(await cache.knownDimensions(for: [b], generation: cache.generation)[b] == nil)
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        #expect(await cache.image(at: a, generation: cache.generation) == nil)
        try await cache.store(bytes, mimeType: "image/png", at: c, generation: cache.generation)
        #expect(await cache.image(at: c, generation: cache.generation)?.data == bytes)
    }
}
