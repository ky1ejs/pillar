import Foundation
import PillarStore

/// Serves the bytes of a stored message's parts, inline images and attachments, as files (FR-24, FR-27).
///
/// The live cache (`AttachmentCaches.live`) fetches a part's bytes once and keeps them on disk; tests and previews
/// use `FakeAttachmentCache`.
public protocol AttachmentCaching: Sendable {
    /// A file holding the bytes of part `partID` of message `messageID`, fetched from Gmail the first time and read
    /// from disk after that. Throws `AttachmentError` when the store has no such part or no way to its bytes, and
    /// passes on the Gmail client's errors, such as `GmailError.notFound` for an attachment Gmail no longer has.
    func file(messageID: String, partID: String) async throws -> URL

    /// The bytes of the part, read while the cache still protects its file from eviction, so a fetch of another
    /// part can't remove it between the cache handing the file out and this read.
    func contents(messageID: String, partID: String) async throws -> Data

    /// The part's file under its own safe name, for Quick Look: see `AttachmentFileName.safe`. The name is linked
    /// beside the cache's file, while the cache still protects that file from eviction.
    func file(messageID: String, partID: String, filename: String?, mimeType: String) async throws -> URL

    /// Of `parts`, those with no file on disk yet, in their order. For sync's fetch ahead of inline images
    /// (`InlineImageFetch`). Reads the disk only; a fetch under way isn't on disk yet.
    func partsNotOnDisk(_ parts: [PartKey]) async -> [PartKey]

    /// Puts the part's bytes on disk if they aren't there yet, as `file(messageID:partID:)` would, joining a fetch
    /// of the part already under way. Unlike a request, it doesn't count as opening the part: a file already on
    /// disk is left as it is. Throws what `file(messageID:partID:)` throws.
    func prefetch(messageID: String, partID: String) async throws

    /// Enforces the disk limit after a batch of fetch-ahead writes.
    func finishPrefetch() async

    /// Removes the files of every message the store no longer holds.
    func removeFilesOfDeletedMessages() async throws

    /// For sign-out, after the store is erased: stops every fetch under way so it writes nothing, and removes every
    /// file. A request that was waiting on such a fetch throws `CancellationError`, whatever the transport threw.
    func removeAllFiles() async throws
}

#if DEBUG
/// Debug builds only, where the fakes are: the live cache has its own, and Release has no other cache.
extension AttachmentCaching {
    /// For caches that don't keep files on disk between requests, such as the fake: every part.
    public func partsNotOnDisk(_ parts: [PartKey]) async -> [PartKey] { parts }

    /// For caches that don't keep files on disk between requests, such as the fake: a request.
    public func prefetch(messageID: String, partID: String) async throws {
        _ = try await file(messageID: messageID, partID: partID)
    }

    public func finishPrefetch() async {}
}
#endif

/// Internal until a caller outside PillarSync tells these errors apart, such as PILLAR-125's attachment list.
enum AttachmentError: Error, Sendable, Equatable {
    /// The store has no such part: the message is gone, its body isn't stored, or it has no part by that id.
    case partNotFound
    /// The part has neither an attachment id nor bytes of its own, such as a text body part.
    case noBytes
}

public enum AttachmentCaches {
    /// The cache the app uses: files in `folder`, created if needed, or in `Application Support/Pillar/Attachments`
    /// when it is nil; bytes from `client`. The eviction limit is 256 MiB, with protected files kept (decision 0058).
    public static func live(
        store: MailStore, client: GmailClient, folder: URL? = nil
    ) throws -> any AttachmentCaching {
        let folder = try folder.map {
            try FileManager.default.createDirectory(at: $0, withIntermediateDirectories: true)
            return $0
        } ?? AttachmentCache.defaultFolder()
        return AttachmentCache(folder: folder, store: store, client: client)
    }
}

/// Keeps each part's bytes in a file at `<folder>/<message id>/<part id>`, both percent-encoded. A part is looked
/// up in the store: its bytes come from the store when Gmail sent them inside the message, and otherwise from
/// Gmail by its attachment id. Concurrent requests for one part share one fetch.
actor AttachmentCache: AttachmentCaching {
    private struct Key: Hashable {
        var messageID: String
        var partID: String
    }

    private let folder: URL
    private let store: MailStore
    private let client: GmailClient
    private let limit: Int
    /// Fetches under way, which a second request for the same part waits on rather than fetching again.
    private var inFlight: [Key: Task<URL, any Error>] = [:]
    /// For tests: told each time a request waits on a fetch already under way. Nothing in the app sets it.
    private var onJoinedRunningFetch: (@Sendable () -> Void)?
    /// Requests that have not finished with a part's file, by part: a part in here is never evicted, so a request
    /// that waits on a fetch, then reads or links the file, finds it where the fetch wrote it.
    private var pins: [Key: Int] = [:]
    /// The part handed out last as a file, not as bytes. It stays out of eviction until another file is handed out,
    /// so the file Quick Look shows survives the fetches that image loads make.
    private var lastHandedOut: Key?
    /// Counts the times `removeAllFiles()` ran. A fetch writes its file only if no such call ran since it began.
    private var generation = 0
    #if DEBUG
    private var onLimitCheck: (@Sendable (Int) -> Void)?

    /// For tests: reports how many stored messages each limit check scans for inline images.
    func setObserver(limitCheck: (@Sendable (Int) -> Void)?) {
        onLimitCheck = limitCheck
    }

    /// For tests: awaited by each fetch once it has its bytes and before it checks whether it may write them.
    private var beforeWrite: (@Sendable () async -> Void)?

    /// For tests, which build Debug: sets the hook `beforeWrite` describes.
    func setObserver(beforeWrite: (@Sendable () async -> Void)?) {
        self.beforeWrite = beforeWrite
    }

    /// For tests: can throw before an individual write attempt, without changing the device's free space.
    private var beforeWriteAttempt: (@Sendable () throws -> Void)?

    func setObserver(beforeWriteAttempt: (@Sendable () throws -> Void)?) {
        self.beforeWriteAttempt = beforeWriteAttempt
    }
    #endif

    #if DEBUG
    /// For tests: awaited by each request once it has its file, before it reads or links it.
    private var afterFetch: (@Sendable () async -> Void)?

    /// For tests, which build Debug: sets the hook `afterFetch` describes.
    func setObserver(afterFetch: (@Sendable () async -> Void)?) {
        self.afterFetch = afterFetch
    }

    /// For tests, which build Debug: sets what `onJoinedRunningFetch` describes.
    func setObserver(joinedRunningFetch: (@Sendable () -> Void)?) {
        onJoinedRunningFetch = joinedRunningFetch
    }
    #endif

    /// The cap on the folder's total size, in bytes (decision 0058): 256 MiB.
    static let defaultLimit = 256 * 1024 * 1024

    init(folder: URL, store: MailStore, client: GmailClient, limit: Int = AttachmentCache.defaultLimit) {
        self.limit = limit
        self.folder = folder
        self.store = store
        self.client = client
    }

    /// `Application Support/Pillar/Attachments` in the app's container, created if needed. Like the store's
    /// database, its files stay readable after the first unlock, so a background sync can write them while the
    /// phone is locked. It is left out of backups: every file in it can be fetched again.
    static func defaultFolder() throws -> URL {
        var folder = try FileManager.default
            .url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appending(path: "Pillar", directoryHint: .isDirectory)
            .appending(path: "Attachments", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
        return folder
    }

    func file(messageID: String, partID: String) async throws -> URL {
        let key = Key(messageID: messageID, partID: partID)
        pins[key, default: 0] += 1
        defer { unpin(key) }
        let url = try await fetchedFileForUse(key)
        lastHandedOut = key
        return url
    }

    func contents(messageID: String, partID: String) async throws -> Data {
        let key = Key(messageID: messageID, partID: partID)
        pins[key, default: 0] += 1
        defer { unpin(key) }
        let url = try await fetchedFileForUse(key)
        // Not `lastHandedOut`: the caller gets bytes, not a file, so an image load must not take the slot of the
        // file Quick Look shows. On the actor with the part pinned, so no eviction runs during the read.
        return try Data(contentsOf: url)
    }

    func file(messageID: String, partID: String, filename: String?, mimeType: String) async throws -> URL {
        let key = Key(messageID: messageID, partID: partID)
        pins[key, default: 0] += 1
        defer { unpin(key) }
        let url = try await fetchedFileForUse(key)
        lastHandedOut = key
        // Nothing suspends between the fetch's result and the link, and the part is pinned throughout.
        return try AttachmentFileName.link(url, filename: filename, mimeType: mimeType)
    }

    func partsNotOnDisk(_ parts: [PartKey]) -> [PartKey] {
        parts.filter { part in
            !FileManager.default.fileExists(
                atPath: fileURL(Key(messageID: part.messageID, partID: part.partID)).path(percentEncoded: false))
        }
    }

    func prefetch(messageID: String, partID: String) async throws {
        try Task.checkCancellation()
        let key = Key(messageID: messageID, partID: partID)
        // Not an open: a file on disk keeps its last-opened date, which eviction goes by (decision 0058).
        if FileManager.default.fileExists(atPath: fileURL(key).path(percentEncoded: false)) { return }
        // Unpinned once written: the file is an inline image of inbox mail, which eviction keeps while its thread
        // is in the inbox, and may evict like any other once it has left.
        _ = try await fetchedFile(key, enforceLimitAfterWrite: false)
    }

    func finishPrefetch() async {
        try? enforceLimit()
    }

    /// `fetchedFile`, then (Debug, for tests) the `afterFetch` hook, which stands in for whatever could run between a
    /// request getting its file and using it.
    private func fetchedFileForUse(_ key: Key) async throws -> URL {
        let url = try await fetchedFile(key)
        #if DEBUG
        await afterFetch?()
        #endif
        return url
    }

    private func unpin(_ key: Key) {
        pins[key, default: 1] -= 1
        if pins[key] == 0 { pins[key] = nil }
    }

    private func fetchedFile(_ key: Key, enforceLimitAfterWrite: Bool = true) async throws -> URL {
        let (messageID, partID) = (key.messageID, key.partID)
        let url = fileURL(key)
        let requestedIn = generation
        if FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) {
            // Opened now: the order eviction goes by. A hard link shares the file's dates.
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path(percentEncoded: false))
            return url
        }
        if let running = inFlight[key] {
            onJoinedRunningFetch?()
            return try await wait(for: running, since: requestedIn)
        }

        guard let part = try store.bodyPart(messageID: messageID, partID: partID) else {
            throw AttachmentError.partNotFound
        }
        let client = client
        let startedIn = generation
        let task = Task<URL, any Error> {
            let data: Data
            if let inline = part.inlineData {
                data = inline
            } else if let attachmentID = part.attachmentID {
                data = try await client.attachment(messageID: messageID, attachmentID: attachmentID)
            } else {
                throw AttachmentError.noBytes
            }
            #if DEBUG
            await beforeWrite?()
            #endif
            // This body runs on the actor and nothing below suspends, so `removeAllFiles()` can't run between this
            // check and the write.
            guard generation == startedIn, !Task.isCancelled else { throw CancellationError() }
            do {
                try write(data, to: url)
            } catch let error as CocoaError where error.code == .fileWriteOutOfSpace {
                try Task.checkCancellation()
                // Reclaim space for this write even if the cache is below its ordinary eviction threshold.
                // Retry the same bytes once, including when eviction could only free part of the requested space.
                try? enforceLimit(reclaiming: max(data.count, 1))
                try Task.checkCancellation()
                try write(data, to: url)
            }
            // This fetch is still in `inFlight` here, so its own file is not a candidate.
            if enforceLimitAfterWrite { try? enforceLimit() }
            return url
        }
        inFlight[key] = task
        defer { if inFlight[key] == task { inFlight[key] = nil } }
        return try await wait(for: task, since: requestedIn)
    }

    private func write(_ data: Data, to url: URL) throws {
        #if DEBUG
        try beforeWriteAttempt?()
        #endif
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    /// The fetch's file. When `removeAllFiles()` ran since `generation` was read, whatever the fetch threw, such
    /// as the `URLError` a cancelled network call throws, becomes `CancellationError`.
    private func wait(for fetch: Task<URL, any Error>, since requestedIn: Int) async throws -> URL {
        do {
            return try await fetch.value
        } catch {
            if generation != requestedIn { throw CancellationError() }
            throw error
        }
    }

    func removeAllFiles() throws {
        generation += 1
        for task in inFlight.values { task.cancel() }
        inFlight = [:]
        if FileManager.default.fileExists(atPath: folder.path(percentEncoded: false)) {
            // Remove what the folder holds, not the folder: it carries the file protection and backup exclusion.
            for entry in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
                try FileManager.default.removeItem(at: entry)
            }
        }
    }

    func removeFilesOfDeletedMessages() throws {
        let folders = (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        var byMessage: [String: URL] = [:]
        for messageFolder in folders {
            guard let messageID = Self.id(fromFileName: messageFolder.lastPathComponent) else { continue }
            byMessage[messageID] = messageFolder
        }
        let kept = try store.storedMessageIDs(among: byMessage.keys)
            .union(inFlight.keys.map(\.messageID))
        for (messageID, messageFolder) in byMessage where !kept.contains(messageID) {
            try FileManager.default.removeItem(at: messageFolder)
        }
        try enforceLimit()
    }

    /// Brings the folder's size under `limit` (decision 0058) by removing part files, least recently opened first,
    /// each with its `<part>.named` folder. Never removes a part with a fetch under way (a file being written, or
    /// one a request is waiting on or still using), the part handed out last, or an inline image of an inbox message, which stays readable offline; those
    /// can leave the folder over the limit. Runs on the actor with no suspension, so no fetch starts between the
    /// listing and the removals.
    func enforceLimit() throws {
        try enforceLimit(reclaiming: 0)
    }

    private func enforceLimit(reclaiming bytes: Int) throws {
        let files = FileManager.default
        struct Entry { var url: URL; var messageID: String; var partID: String; var size: Int; var opened: Date }
        var entries: [Entry] = []
        var total = 0
        let messageFolders = (try? files.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        for messageFolder in messageFolders {
            guard let messageID = Self.id(fromFileName: messageFolder.lastPathComponent),
                  Self.fileName(messageID) == messageFolder.lastPathComponent else { continue }
            let partFiles = (try? files.contentsOfDirectory(
                at: messageFolder,
                includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey],
                options: [.skipsHiddenFiles])) ?? []
            for url in partFiles {
                // Only a file named as `fileName(_:)` names one: not a `.named` folder, nor a temporary file.
                guard let partID = Self.id(fromFileName: url.lastPathComponent),
                      Self.fileName(partID) == url.lastPathComponent,
                      let values = try? url.resourceValues(forKeys: [
                        .fileSizeKey, .contentModificationDateKey, .isRegularFileKey]),
                      values.isRegularFile == true else { continue }
                let size = values.fileSize ?? 0
                total += size
                entries.append(Entry(
                    url: url, messageID: messageID, partID: partID, size: size,
                    opened: values.contentModificationDate ?? .distantPast))
            }
        }
        #if DEBUG
        var scanned = 0
        defer { onLimitCheck?(scanned) }
        #endif
        let target = bytes > 0 ? max(0, total - bytes) : limit
        guard total > target else { return }

        var running = Set(inFlight.keys).union(pins.keys)
        if let lastHandedOut { running.insert(lastHandedOut) }
        let evictable = entries.filter { !running.contains(Key(messageID: $0.messageID, partID: $0.partID)) }
        guard !evictable.isEmpty else { return }

        let inboxMessages = try store.inboxMessageIDs(among: Set(evictable.map(\.messageID)))
        var keptInline = Set<Key>()
        for messageID in inboxMessages {
            #if DEBUG
            scanned += 1
            #endif
            for part in InlineImages.shownInline(in: try store.bodyParts(messageID: messageID)) {
                keptInline.insert(Key(messageID: messageID, partID: part.partID))
            }
        }
        let candidates = evictable
            .filter { entry in
                let key = Key(messageID: entry.messageID, partID: entry.partID)
                return !keptInline.contains(key)
            }
            .sorted { $0.opened < $1.opened }
        for entry in candidates where total > target {
            let named = entry.url.deletingLastPathComponent()
                .appending(path: entry.url.lastPathComponent + ".named", directoryHint: .isDirectory)
            try? files.removeItem(at: named)
            try files.removeItem(at: entry.url)
            total -= entry.size
            let messageFolder = entry.url.deletingLastPathComponent()
            if (try? files.contentsOfDirectory(atPath: messageFolder.path(percentEncoded: false)))?.isEmpty == true {
                try? files.removeItem(at: messageFolder)
            }
        }
    }

    private func fileURL(_ key: Key) -> URL {
        folder.appending(path: Self.fileName(key.messageID), directoryHint: .isDirectory)
            .appending(path: Self.fileName(key.partID), directoryHint: .notDirectory)
    }

    /// `id` as one path component: letters, digits, `-` and `_` as they are, every other byte percent-encoded, so
    /// no id can name `.`, `..` or another folder, and two ids never share a name. The empty id, which Gmail gives
    /// the only part of a single-part message, is `%`, which no encoded id can be, since an empty name would make
    /// the part's file the message's folder.
    static func fileName(_ id: String) -> String {
        id.isEmpty ? emptyIDFileName : id.addingPercentEncoding(withAllowedCharacters: fileNameCharacters) ?? id
    }

    /// The id `fileName(_:)` made `name` from, or nil for a name it doesn't make.
    static func id(fromFileName name: String) -> String? {
        name == emptyIDFileName ? "" : name.removingPercentEncoding
    }

    private static let emptyIDFileName = "%"

    private static let fileNameCharacters = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_")
}

#if DEBUG
/// Debug builds only: an `AttachmentCaching` that serves the bytes it is given, for tests and previews. It writes
/// each file to its own temporary folder and records every request.
public actor FakeAttachmentCache: AttachmentCaching {
    /// Bytes by message id, then part id.
    private var bytes: [String: [String: Data]]
    private let folder = FileManager.default.temporaryDirectory
        .appending(path: "FakeAttachmentCache-\(UUID().uuidString)", directoryHint: .isDirectory)
    /// Each request as message id and part id, in order.
    public private(set) var requests: [(messageID: String, partID: String)] = []

    public init(bytes: [String: [String: Data]] = [:]) {
        self.bytes = bytes
    }

    public func file(messageID: String, partID: String) async throws -> URL {
        requests.append((messageID, partID))
        guard let data = bytes[messageID]?[partID] else { throw AttachmentError.partNotFound }
        let url = folder.appending(path: AttachmentCache.fileName(messageID), directoryHint: .isDirectory)
            .appending(path: AttachmentCache.fileName(partID), directoryHint: .notDirectory)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        return url
    }

    /// How many times `removeFilesOfDeletedMessages()` was called.
    public private(set) var cleanups = 0

    /// Counts the call. The fake has no store, so it keeps its bytes.
    public func removeFilesOfDeletedMessages() async throws {
        cleanups += 1
    }

    /// How many times `removeAllFiles()` was called.
    public private(set) var signOutCleanups = 0

    /// Counts the call and forgets the bytes it was given.
    public func removeAllFiles() async throws {
        signOutCleanups += 1
        bytes = [:]
        try? FileManager.default.removeItem(at: folder)
    }
}
#endif
