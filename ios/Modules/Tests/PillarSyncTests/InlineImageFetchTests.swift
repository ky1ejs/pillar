import Foundation
import Synchronization
@testable import PillarStore
import Testing
@testable import PillarSync

/// Made-up bytes for the parts below.
private let logoBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x01, 0x02, 0x03])
private let pdfBytes = Data("%PDF-1.4 made-up agenda for the garden club".utf8)

/// An image the HTML shows by `cid:<name>@mail.example.com`, sent behind an attachment id unless `sentInline`.
private func image(_ partID: String, _ name: String, bytes: Data = logoBytes, sentInline: Bool = false)
    -> FakeGmail.Attachment {
    FakeGmail.Attachment(
        partID: partID, mimeType: "image/png", filename: "\(name).png", contentID: "<\(name)@mail.example.com>",
        disposition: "inline", bytes: bytes, sentInline: sentInline)
}

/// HTML that shows each of `names` by `cid:`.
private func html(showing names: [String]) -> String {
    "<p>Hello</p>" + names.map { "<img src=\"cid:\($0)@mail.example.com\">" }.joined()
}

private func temporaryFolder() throws -> URL {
    let folder = FileManager.default.temporaryDirectory.appending(path: "InlineImageFetch-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder
}

private func onDisk(_ folder: URL, _ messageID: String, _ partID: String) -> Data? {
    try? Data(contentsOf: folder.appending(path: messageID).appending(path: partID))
}

private func attachmentCalls(_ gmail: FakeGmail) -> [String] {
    gmail.calls.map(\.path).filter { $0.contains("/attachments/") }
}

/// Runs `body` at `.userInitiated`, the priority of GRDB's queues and of the fetch ahead (decision 0065).
private func atUserInitiatedPriority(_ body: @escaping @Sendable () async throws -> Void) async throws {
    try await Task.detached(priority: .userInitiated, operation: body).value
}

/// A sync engine that fetches inline images ahead into a live cache in `folder`, on `gmail` and `store`.
private func engine(_ gmail: FakeGmail, _ store: MailStore, _ folder: URL) -> (SyncEngine, AttachmentCache) {
    let client = gmail.client()
    let cache = AttachmentCache(folder: folder, store: store, client: client)
    return (SyncEngine(client: client, store: store, attachments: cache), cache)
}

/// What each run of the fetch ahead did, as the engine reports it.
private final class Runs: @unchecked Sendable {
    private let lock = NSLock()
    private var results: [InlineImageFetch.Result] = []
    var all: [InlineImageFetch.Result] { lock.withLock { results } }
    func add(_ result: InlineImageFetch.Result) { lock.withLock { results.append(result) } }
}

/// PILLAR-140, decision 0071: sync fetches inbox mail's inline images into the attachment cache ahead of time, so
/// a synced mail reads whole offline (FR-27, FR-34).
@Suite(.timeLimit(.minutes(10)))
struct InlineImageFetchTests {
    /// FR-27, FR-34: after a sync, with no message opened, each inline image of inbox mail is in the cache, whether
    /// Gmail sent it behind an attachment id or inside the message. A second sync fetches nothing again.
    @Test func FR27_syncPutsInboxInlineImagesInTheCacheWithNoMessageOpened() async throws {
        try await atUserInitiatedPriority {
            let folder = try temporaryFolder()
            defer { try? FileManager.default.removeItem(at: folder) }
            let gmail = FakeGmail()
            let small = Data("made-up small image".utf8)
            gmail.add("m1", thread: "t1", minutes: 1, html: html(showing: ["logo", "dot"]),
                      attachments: [image("2", "logo"), image("3", "dot", bytes: small, sentInline: true)])
            let store = try MailStore.inMemory()
            let (engine, _) = engine(gmail, store, folder)

            #expect(try await engine.sync() == .full)
            await engine.waitForInlineImages()
            #expect(onDisk(folder, "m1", "2") == logoBytes)
            #expect(onDisk(folder, "m1", "3") == small)
            #expect(attachmentCalls(gmail) == ["messages/m1/attachments/att-2"])

            gmail.clearCalls()
            #expect(try await engine.sync() == .incremental)
            await engine.waitForInlineImages()
            #expect(attachmentCalls(gmail).isEmpty, "A part already on disk was fetched again")
        }
    }

    @Test func syncFetchesDirectGenericImagesAndLeavesResponsiveCandidatesOnDemand() async throws {
        try await atUserInitiatedPriority {
            let folder = try temporaryFolder()
            defer { try? FileManager.default.removeItem(at: folder) }
            let gmail = FakeGmail()
            gmail.add("m1", thread: "t1", minutes: 1, html: """
                <img src="cid:logo@mail.example.com">
                <template><img srcset="cid:template@mail.example.com 1x"></template>
                <picture><source srcset="cid:first@mail.example.com 1x"><source srcset="cid:shadowed@mail.example.com 1x"><img></picture>
                <img srcset="cid:first@mail.example.com 1x, cid:duplicate@mail.example.com 1x">
                <img data-src="cid:hidden@mail.example.com">
                <img src="cid:agenda@mail.example.com">
                <img srcset="cid:bad-descriptor@mail.example.com garbage">
                <video><source srcset="cid:video-source@mail.example.com 1x"></video><img>
                <picture><source media="not all" srcset="cid:media@mail.example.com 1x"><img></picture>
                <picture><source type="text/plain" srcset="cid:type@mail.example.com 1x"><img></picture>
                <textarea><img srcset="cid:text@mail.example.com 1x"></textarea>
                """, attachments: [
                FakeGmail.Attachment(partID: "2", mimeType: "application/octet-stream", filename: "logo.png",
                                     contentID: "<logo@mail.example.com>", disposition: "inline", bytes: logoBytes),
                image("3", "hidden"),
                FakeGmail.Attachment(partID: "4", mimeType: "application/pdf", filename: "agenda.png",
                                     contentID: "<agenda@mail.example.com>", disposition: "attachment", bytes: pdfBytes),
                image("5", "bad-descriptor"),
                image("6", "video-source"),
                image("7", "media"), image("8", "type"), image("9", "text"),
                image("10", "template"), image("11", "first"), image("12", "shadowed"), image("13", "duplicate"),
            ])
            let store = try MailStore.inMemory()
            let (engine, _) = engine(gmail, store, folder)
            try await engine.sync()
            await engine.waitForInlineImages()
            #expect(attachmentCalls(gmail) == ["messages/m1/attachments/att-2"])
            #expect(onDisk(folder, "m1", "2") == logoBytes)
        }
    }

    /// An inline image above 5 MB, an attachment, and an image with a Content-ID the HTML doesn't show are not
    /// fetched at sync; an inline image of exactly 5 MB is.
    @Test func largeImagesAndAttachmentsAreNotFetchedAtSync() async throws {
        try await atUserInitiatedPriority {
            let folder = try temporaryFolder()
            defer { try? FileManager.default.removeItem(at: folder) }
            let limit = 5 * 1024 * 1024
            #expect(InlineImageFetch.maxSize == limit)
            let gmail = FakeGmail()
            gmail.add("m1", thread: "t1", minutes: 1, html: html(showing: ["logo", "big", "edge"]), attachments: [
                image("2", "logo"),
                image("3", "big", bytes: Data(count: limit + 1)),
                image("4", "edge", bytes: Data(count: limit)),
                FakeGmail.Attachment(partID: "5", mimeType: "application/pdf", filename: "agenda.pdf",
                                     disposition: "attachment", bytes: pdfBytes),
                image("6", "unshown"),
            ])
            let store = try MailStore.inMemory()
            let (engine, _) = engine(gmail, store, folder)

            try await engine.sync()
            await engine.waitForInlineImages()
            #expect(attachmentCalls(gmail).sorted() == [
                "messages/m1/attachments/att-2", "messages/m1/attachments/att-4",
            ])
            #expect(onDisk(folder, "m1", "3") == nil && onDisk(folder, "m1", "5") == nil && onDisk(folder, "m1", "6") == nil)
        }
    }

    /// Only inbox threads: a thread the store holds whole but that has left the inbox gets no fetch at sync.
    @Test func aStoredThreadOutsideTheInboxGetsNoFetch() async throws {
        try await atUserInitiatedPriority {
            let folder = try temporaryFolder()
            defer { try? FileManager.default.removeItem(at: folder) }
            let gmail = FakeGmail()
            gmail.add("m1", thread: "t1", minutes: 1, html: html(showing: ["logo"]), attachments: [image("2", "logo")])
            gmail.add("m2", thread: "t2", minutes: 2, html: html(showing: ["logo"]), attachments: [image("2", "logo")])
            let store = try MailStore.inMemory()
            // Stored whole while in the inbox, by a sync that fetches no images, then archived.
            try await SyncEngine(client: gmail.client(), store: store).sync()
            gmail.archive(thread: "t2")
            let (engine, _) = engine(gmail, store, folder)

            try await engine.sync()
            await engine.waitForInlineImages()
            #expect(try store.inboxThreadIDs() == ["t1"])
            #expect(try store.bodyPart(messageID: "m2", partID: "2") != nil, "The archived thread's parts weren't kept")
            #expect(attachmentCalls(gmail) == ["messages/m1/attachments/att-2"])
        }
    }

    /// Mail stored before the fetch ahead existed, with an empty cache, gets its inline images at the next sync,
    /// with no sign-out.
    @Test func mailStoredBeforeGetsItsImagesAtTheNextSync() async throws {
        try await atUserInitiatedPriority {
            let folder = try temporaryFolder()
            defer { try? FileManager.default.removeItem(at: folder) }
            let gmail = FakeGmail()
            gmail.add("m1", thread: "t1", minutes: 1, html: html(showing: ["logo"]), attachments: [image("2", "logo")])
            let store = try MailStore.inMemory()
            try await SyncEngine(client: gmail.client(), store: store).sync()
            #expect(attachmentCalls(gmail).isEmpty)
            #expect(onDisk(folder, "m1", "2") == nil)

            let (engine, _) = engine(gmail, store, folder)
            #expect(try await engine.sync() == .incremental)
            await engine.waitForInlineImages()
            #expect(onDisk(folder, "m1", "2") == logoBytes)
        }
    }

    /// A failed image fetch doesn't fail the sync or stop the other images, and is tried again at the next sync,
    /// which fetches nothing already on disk: one call for the image that worked, over two syncs.
    @Test func aFailedImageIsTriedAgainAtTheNextSyncAndDoesNotFailIt() async throws {
        try await atUserInitiatedPriority {
            let folder = try temporaryFolder()
            defer { try? FileManager.default.removeItem(at: folder) }
            let gmail = FakeGmail()
            gmail.add("m1", thread: "t1", minutes: 1, html: html(showing: ["logo"]), attachments: [image("2", "logo")])
            gmail.add("m2", thread: "t2", minutes: 2, html: html(showing: ["logo"]), attachments: [image("2", "logo")])
            let store = try MailStore.inMemory()
            let (engine, _) = engine(gmail, store, folder)
            let runs = Runs()
            await engine.setObserver(inlineImagesRun: { runs.add($0) })
            gmail.goOffline(paths: ["messages/m1/attachments/att-2"])

            #expect(try await engine.sync() == .full)
            await engine.waitForInlineImages()
            #expect(try store.inboxThreadIDs() == ["t1", "t2"])
            #expect(onDisk(folder, "m1", "2") == nil)
            #expect(onDisk(folder, "m2", "2") == logoBytes)
            #expect(runs.all == [InlineImageFetch.Result(fetched: 1, failed: 1)])

            gmail.goOnline()
            #expect(try await engine.sync() == .incremental)
            await engine.waitForInlineImages()
            #expect(onDisk(folder, "m1", "2") == logoBytes)
            #expect(runs.all.last == InlineImageFetch.Result(fetched: 1, failed: 0))
            let calls = attachmentCalls(gmail)
            #expect(calls.filter { $0 == "messages/m2/attachments/att-2" }.count == 1)
            // The offline try never reached the fake, so it records only the second, which worked.
            #expect(calls.filter { $0 == "messages/m1/attachments/att-2" }.count == 1)
        }
    }

    /// The sync answers once the mail is stored, before its images are in: a held image fetch doesn't hold it up,
    /// and the threads are in the inbox while it waits. A request from an open message for the same part joins
    /// that fetch, so Gmail is asked once.
    @Test func threadsShowBeforeTheirImagesAndAnOpenJoinsTheFetch() async throws {
        try await atUserInitiatedPriority {
            let folder = try temporaryFolder()
            defer { try? FileManager.default.removeItem(at: folder) }
            let gmail = FakeGmail()
            gmail.add("m1", thread: "t1", minutes: 1, html: html(showing: ["logo"]), attachments: [image("2", "logo")])
            let store = try MailStore.inMemory()
            let (engine, cache) = engine(gmail, store, folder)
            let joined = AsyncStream<Void>.makeStream()
            await cache.setObserver(joinedRunningFetch: { joined.continuation.yield() })
            let hold = gmail.hold("messages/m1/attachments/att-2")

            #expect(try await engine.sync() == .full)
            #expect(try store.inboxThreadIDs() == ["t1"])
            await hold.arrived()
            #expect(onDisk(folder, "m1", "2") == nil)

            async let opened = cache.contents(messageID: "m1", partID: "2")
            for await _ in joined.stream { break }
            hold.open()
            #expect(try await opened == logoBytes)
            await engine.waitForInlineImages()
            #expect(attachmentCalls(gmail) == ["messages/m1/attachments/att-2"])
            #expect(onDisk(folder, "m1", "2") == logoBytes)
        }
    }

    @Test func atMostThreeImagesAreFetchedAtOnce() async throws {
        try await atUserInitiatedPriority {
            let folder = try temporaryFolder()
            defer { try? FileManager.default.removeItem(at: folder) }
            let gmail = FakeGmail()
            let paths = addInboxImages(to: gmail, count: 7)
            let holds = paths.map(gmail.hold)
            defer { holds.forEach { $0.open() } }
            let store = try MailStore.inMemory()
            let (engine, _) = engine(gmail, store, folder)

            try await engine.sync()
            // Newest first. Hold the window full, then release one to let each queued image start.
            for hold in holds.prefix(3) { await hold.arrived() }
            for index in 3..<holds.count {
                holds[index - 3].open()
                await holds[index].arrived()
            }
            holds.suffix(3).forEach { $0.open() }
            await engine.waitForInlineImages()

            #expect(InlineImageFetch.width == 3)
            #expect(gmail.mostAttachmentsInFlight == 3)
            #expect(attachmentCalls(gmail).sorted() == paths.sorted())
        }
    }

    @Test func cancelStopsPrefetchFromStartingMoreGmailRequests() async throws {
        try await atUserInitiatedPriority {
            let folder = try temporaryFolder()
            defer { try? FileManager.default.removeItem(at: folder) }
            let gmail = FakeGmail()
            let paths = addInboxImages(to: gmail, count: 7)
            let holds = paths.prefix(3).map(gmail.hold)
            defer { holds.forEach { $0.open() } }
            let store = try MailStore.inMemory()
            let (engine, _) = engine(gmail, store, folder)

            try await engine.sync()
            for hold in holds { await hold.arrived() }
            await engine.cancel()
            holds.forEach { $0.open() }
            await engine.waitForInlineImages()

            // Keep the store through the assertion so the queued images would still fetch if cancel missed them.
            #expect(attachmentCalls(gmail).sorted() == paths.prefix(3).sorted())
        }
    }

    @Test func signOutClearsTheCacheEvenWithGmailRequestsInFlight() async throws {
        try await atUserInitiatedPriority {
            let folder = try temporaryFolder()
            defer { try? FileManager.default.removeItem(at: folder) }
            let gmail = FakeGmail()
            let paths = addInboxImages(to: gmail, count: 4)
            let holds = paths.prefix(3).map(gmail.hold)
            defer { holds.forEach { $0.open() } }
            let store = try MailStore.inMemory()
            let (engine, cache) = engine(gmail, store, folder)

            try await engine.sync()
            for hold in holds { await hold.arrived() }
            await engine.cancel()
            try store.eraseAll()
            try await cache.removeAllFiles()
            holds.forEach { $0.open() }
            await engine.waitForInlineImages()

            #expect(attachmentCalls(gmail).sorted() == paths.prefix(3).sorted())
            #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
        }
    }

    @Test(arguments: [36, 144])
    func prefetchChecksTheLimitOnceAndKeepsInboxImages(limit: Int) async throws {
        try await atUserInitiatedPriority {
            let folder = try temporaryFolder()
            defer { try? FileManager.default.removeItem(at: folder) }
            let gmail = FakeGmail()
            let paths = addInboxImages(to: gmail, count: 12)
            let store = try MailStore.inMemory()
            let client = gmail.client()
            // Keep the measured scope to prefetch, without the app's independent end-of-sync cache cleanup.
            try await SyncEngine(client: client, store: store).sync()
            let cache = AttachmentCache(folder: folder, store: store, client: client, limit: limit)
            let scans = Mutex<[Int]>([])
            await cache.setObserver(limitCheck: { messages in scans.withLock { $0.append(messages) } })

            let result = try await InlineImageFetch(store: store, cache: cache).run()

            #expect(result == InlineImageFetch.Result(fetched: 12, failed: 0))
            #expect(attachmentCalls(gmail).sorted() == paths.sorted())
            let bytes = (1...12).compactMap { onDisk(folder, "m\($0)", "2") }
            #expect(bytes.count == 12)
            #expect(bytes.reduce(0) { $0 + $1.count } == 144)
            #expect(scans.withLock { $0 } == [limit == 36 ? 12 : 0])
        }
    }
}

/// Adds one inline image per inbox message. Returns the attachment paths newest first, in fetch-ahead order.
private func addInboxImages(to gmail: FakeGmail, count: Int) -> [String] {
    (1...count).reversed().map { index in
        gmail.add("m\(index)", thread: "t\(index)", minutes: index, html: html(showing: ["logo"]),
                  attachments: [image("2", "logo")])
        return "messages/m\(index)/attachments/att-2"
    }
}
