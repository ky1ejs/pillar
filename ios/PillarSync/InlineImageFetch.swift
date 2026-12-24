import Foundation
import PillarStore

/// FR-27, FR-34: fetches ahead, into the attachment cache, the inline images of inbox mail, so a synced mail reads
/// whole with no connection (PILLAR-D46, B; decisions 0053 and 0071). `SyncEngine` runs it in the background after
/// each sync that succeeds.
///
/// The parts it fetches are those `InlineImages.shownInline(in:)` names, of messages the store shows in inbox
/// threads, of at most `maxSize` bytes by the size the store holds. Attachments, larger images and mail outside the
/// inbox are left for when they are opened (decision 0053). It reads the store, not the sync's batches, so mail
/// stored before it existed gets its images at the next sync too.
struct InlineImageFetch: Sendable {
    /// What one run did, for tests and the log, which counts only: no id, address, subject or filename.
    struct Result: Sendable, Equatable {
        /// Parts put on disk, or that a fetch already under way put there.
        var fetched = 0
        /// Parts whose fetch failed; the next run tries them again.
        var failed = 0
    }

    /// The largest inline image fetched ahead: 5 MB (5 × 1024 × 1024 bytes), PILLAR-D46's limit.
    static let maxSize = 5 * 1024 * 1024
    /// How many parts are fetched at once.
    static let width = 3

    let store: MailStore
    let cache: any AttachmentCaching
    var width = InlineImageFetch.width

    /// Fetches every part that is owed and not on disk, `width` at a time, through the cache, so a request for the
    /// same part from an open message joins the fetch rather than starting a second. A failed part is counted and
    /// skipped, and the others go on. Cancellation stops it from starting more; the fetches under way finish in the
    /// cache, which keeps their files. Throws only when the store can't be read or the run is cancelled.
    func run() async throws -> Result {
        let candidates = try await store.inboxInlineImageCandidates(maxSize: Self.maxSize)
        let missing = await cache.partsNotOnDisk(candidates)
        guard !missing.isEmpty else { return Result() }
        let messageIDs = Set(missing.map(\.messageID))
        // A candidate is an image with a Content-ID; only the ones the HTML body names by `cid:` are shown.
        let parts = try await store.bodyParts(messageIDs: Array(messageIDs))
        let shown = Set(messageIDs.flatMap { messageID in
            InlineImages.shownInline(in: parts[messageID] ?? []).map { PartKey(messageID: messageID, partID: $0.partID) }
        })
        let owed = missing.filter(shown.contains)
        try Task.checkCancellation()
        let result = await fetch(owed)
        if result.fetched > 0 { await cache.finishPrefetch() }
        try Task.checkCancellation()
        return result
    }

    private func fetch(_ keys: [PartKey]) async -> Result {
        let cache = cache
        return await withTaskGroup(of: Bool.self) { group in
            var result = Result()
            var next = 0
            func startNext() {
                guard next < keys.count, !Task.isCancelled else { return }
                let key = keys[next]
                next += 1
                group.addTask {
                    do {
                        try await cache.prefetch(messageID: key.messageID, partID: key.partID)
                        return true
                    } catch {
                        return false
                    }
                }
            }
            for _ in 0..<max(1, width) { startNext() }
            while let fetched = await group.next() {
                if fetched { result.fetched += 1 } else { result.failed += 1 }
                startNext()
            }
            return result
        }
    }
}
