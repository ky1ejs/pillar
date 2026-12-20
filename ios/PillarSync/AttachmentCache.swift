import Foundation
import PillarStore

/// Serves the bytes of a stored message's parts, inline images and attachments, as files (FR-24, FR-27).
///
/// The live cache (`AttachmentCaches.live`) fetches a part's bytes once and keeps them on disk; tests and previews
/// use `FakeAttachmentCache`.
// periphery:ignore - the cache's API is used by PILLAR-124 (inline images), PILLAR-125 (the attachment list) and
// PILLAR-132 (attachments in compose and forward); this PR builds it for them and its tests exercise it.
public protocol AttachmentCaching: Sendable {
    /// A file holding the bytes of part `partID` of message `messageID`, fetched from Gmail the first time and read
    /// from disk after that. Throws `AttachmentError` when the store has no such part or no way to its bytes, and
    /// passes on the Gmail client's errors, such as `GmailError.notFound` for an attachment Gmail no longer has.
    func file(messageID: String, partID: String) async throws -> URL

    /// Removes the files of every message the store no longer holds.
    func removeFilesOfDeletedMessages() async throws

    /// For sign-out, after the store is erased: stops every fetch under way so it writes nothing, and removes every
    /// file. A request that was waiting on such a fetch throws `CancellationError`, whatever the transport threw.
    func removeAllFiles() async throws
}

// periphery:ignore - public for the app's callers in PILLAR-124 and PILLAR-125, which tell these errors apart.
public enum AttachmentError: Error, Sendable, Equatable {
    /// The store has no such part: the message is gone, its body isn't stored, or it has no part by that id.
    case partNotFound
    /// The part has neither an attachment id nor bytes of its own, such as a text body part.
    case noBytes
}

// periphery:ignore - the app creates the cache in PILLAR-124 and PILLAR-125; until then only the tests do.
public enum AttachmentCaches {
    /// The cache the app uses: files in `Application Support/Pillar/Attachments`, bytes from `client`.
    public static func live(store: MailStore, client: GmailClient) throws -> any AttachmentCaching {
        AttachmentCache(folder: try AttachmentCache.defaultFolder(), store: store, client: client)
    }
}

/// Keeps each part's bytes in a file at `<folder>/<message id>/<part id>`, both percent-encoded. A part is looked
/// up in the store: its bytes come from the store when Gmail sent them inside the message, and otherwise from
/// Gmail by its attachment id. Concurrent requests for one part share one fetch.
// periphery:ignore - created by `AttachmentCaches.live`, which PILLAR-124 and PILLAR-125 call.
actor AttachmentCache: AttachmentCaching {
    private struct Key: Hashable {
        var messageID: String
        var partID: String
    }

    private let folder: URL
    private let store: MailStore
    private let client: GmailClient
    /// Fetches under way, which a second request for the same part waits on rather than fetching again.
    private var inFlight: [Key: Task<URL, any Error>] = [:]
    /// For tests: told each time a request waits on a fetch already under way. Nothing in the app sets it.
    private var onJoinedRunningFetch: (@Sendable () -> Void)?
    /// Counts the times `removeAllFiles()` ran. A fetch writes its file only if no such call ran since it began.
    private var generation = 0
    #if DEBUG
    /// For tests: awaited by each fetch once it has its bytes and before it checks whether it may write them.
    private var beforeWrite: (@Sendable () async -> Void)?

    /// For tests, which build Debug: sets the hook `beforeWrite` describes.
    func setObserver(beforeWrite: (@Sendable () async -> Void)?) {
        self.beforeWrite = beforeWrite
    }
    #endif

    #if DEBUG
    /// For tests, which build Debug: sets what `onJoinedRunningFetch` describes.
    func setObserver(joinedRunningFetch: (@Sendable () -> Void)?) {
        onJoinedRunningFetch = joinedRunningFetch
    }
    #endif

    init(folder: URL, store: MailStore, client: GmailClient) {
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
        let url = fileURL(key)
        let requestedIn = generation
        if FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) { return url }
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
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            return url
        }
        inFlight[key] = task
        defer { if inFlight[key] == task { inFlight[key] = nil } }
        return try await wait(for: task, since: requestedIn)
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
