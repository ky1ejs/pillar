import Foundation
import GRDB
@testable import PillarStore
import Testing
@testable import PillarSync

/// Made-up bytes for the parts below.
private let pngBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x01, 0x02, 0x03])
private let pdfBytes = Data("%PDF-1.4 made-up agenda for the garden club".utf8)
private let noteBytes = Data("A made-up note sent inside the message.".utf8)

/// An inline image the HTML names by `cid:`, sent behind an attachment id.
private let inlineImage = FakeGmail.Attachment(
    partID: "2", mimeType: "image/png", filename: "logo.png", contentID: "<logo.1@mail.example.com>",
    disposition: "inline", bytes: pngBytes)
/// An attachment sent behind an attachment id.
private let attachedPDF = FakeGmail.Attachment(
    partID: "3", mimeType: "application/pdf", filename: "agenda.pdf", disposition: "attachment", bytes: pdfBytes)
/// A small attachment whose bytes Gmail sends inside the message, with no attachment id.
private let smallNote = FakeGmail.Attachment(
    partID: "4", mimeType: "application/octet-stream", filename: "note.bin", disposition: "attachment",
    bytes: noteBytes, sentInline: true)

/// A fake mailbox with one inbox message carrying the three parts above, and a store synced from it.
private func syncedMailbox() async throws -> (FakeGmail, MailStore) {
    let gmail = FakeGmail()
    gmail.add(
        "m1", thread: "t1", minutes: 1, html: "<p>Agenda below</p><img src=\"cid:logo.1@mail.example.com\">",
        attachments: [inlineImage, attachedPDF, smallNote])
    let store = try MailStore.inMemory()
    try await SyncEngine(client: gmail.client(), store: store).sync()
    return (gmail, store)
}

private func temporaryFolder() throws -> URL {
    let folder = FileManager.default.temporaryDirectory.appending(path: "AttachmentTests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder
}

extension MailStore {
    /// A message's stored body parts in order.
    fileprivate func parts(of messageID: String) throws -> [MessagePart] {
        try reader.read { db in try Self.fetchBodyParts(messageID, db) }
    }
}

/// Writes a store at `url` as the app left it at schema v2: inbox thread t1 with message m1, its parts as they were
/// decoded before content ids (a text part, then parts 2 and 3 behind attachment ids), and `historyID`.
private func writeV2Store(at url: URL, historyID: String) throws {
    let queue = try DatabaseQueue(path: url.path(percentEncoded: false))
    try Schema.migrator.migrate(queue, upTo: Schema.v2)
    try queue.write { db in
        try db.execute(sql: "INSERT INTO thread (id, isInInbox, messageCount) VALUES ('t1', 1, 1)")
        try db.execute(sql: """
            INSERT INTO message (id, threadId, internalDate, snippet, subject, fromName, fromAddress,
              toAddresses, ccAddresses, replyToAddresses)
            VALUES ('m1', 't1', 0, '', 'Lunch on Friday', 'Ada Fernsby', 'ada@example.com', '[]', '[]', '[]')
            """)
        try db.execute(sql: "INSERT INTO messageLabel (messageId, labelId) VALUES ('m1', 'INBOX')")
        for (position, part) in [("0", "text/plain"), ("2", "image/png"), ("3", "application/pdf")].enumerated() {
            try db.execute(sql: """
                INSERT INTO messagePart (messageId, partId, position, mimeType, attachmentId, size)
                VALUES ('m1', ?, ?, ?, ?, 10)
                """, arguments: [part.0, position, part.1, position == 0 ? nil : "att-\(part.0)"])
        }
        try db.execute(sql: "INSERT INTO syncState (id, historyId) VALUES (1, ?)", arguments: [historyID])
    }
    try queue.close()
}

private func attachmentCalls(_ gmail: FakeGmail) -> [String] {
    gmail.calls.map(\.path).filter { $0.contains("/attachments/") }
}

@Suite(.timeLimit(.minutes(10)))
struct MessagePartDecodingTests {
    /// FR-24, FR-27: a synced message's parts say which are inline and their content ids, and keep the bytes of a
    /// part Gmail sent inside the message.
    @Test func syncStoresEachPartsContentIDDispositionAndInlineBytes() async throws {
        let (_, store) = try await syncedMailbox()
        let parts = try store.parts(of: "m1")
        #expect(parts.map(\.partID) == ["0", "1", "2", "3", "4"])

        // Text body parts: no content id, not inline, kept as text only.
        #expect(parts[0].text == "Text of m1" && parts[0].inlineData == nil && parts[0].contentID == nil)
        #expect(parts[1].mimeType == "text/html" && parts[1].inlineData == nil && !parts[1].isInline)

        let image = parts[2]
        #expect(image.contentID == "logo.1@mail.example.com")
        #expect(image.isInline)
        #expect(image.attachmentID == "att-2" && image.inlineData == nil && image.size == pngBytes.count)

        let pdf = parts[3]
        #expect(pdf.contentID == nil && !pdf.isInline)
        #expect(pdf.filename == "agenda.pdf" && pdf.attachmentID == "att-3" && pdf.inlineData == nil)

        let note = parts[4]
        #expect(note.attachmentID == nil && note.inlineData == noteBytes && !note.isInline)
    }

    /// A Content-ID with no angle brackets, or with spaces round it, is kept as its bare id, and a disposition is
    /// read whatever its case and parameters.
    @Test func readsContentIDsAndDispositionsAsWritten() async throws {
        let gmail = FakeGmail()
        gmail.add("m1", thread: "t1", minutes: 1, attachments: [
            FakeGmail.Attachment(partID: "1", mimeType: "image/gif", contentID: " bare@example.com ",
                                 disposition: "INLINE", bytes: pngBytes, sentInline: true),
            FakeGmail.Attachment(partID: "2", mimeType: "image/gif", contentID: "<>", bytes: pngBytes),
        ])
        let store = try MailStore.inMemory()
        try await SyncEngine(client: gmail.client(), store: store).sync()

        let parts = try store.parts(of: "m1")
        #expect(parts[1].contentID == "bare@example.com" && parts[1].isInline && parts[1].inlineData == pngBytes)
        #expect(parts[2].contentID == nil && !parts[2].isInline)
    }

    /// FR-24, FR-27: mail stored before the parts had content ids gets them at the next sync, with no sign-out.
    /// The migration drops the history id, so that sync is a full one, which stores every inbox thread afresh.
    @Test func aStoreFromBeforeTheMigrationGetsThePartFieldsAtTheNextSync() async throws {
        let gmail = FakeGmail()
        gmail.add("m1", thread: "t1", minutes: 1, html: "<img src=\"cid:logo.1@mail.example.com\">",
                  attachments: [inlineImage, attachedPDF])
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "Mail.sqlite")

        // The store as the app left it before the migration: m1 synced, with its parts as they were decoded then,
        // and a history id as current as Gmail's, so an incremental sync would fetch nothing.
        try writeV2Store(at: url, historyID: String(gmail.historyID))

        let store = try MailStore(url: url)
        #expect(try store.bodyPart(messageID: "m1", partID: "2")?.contentID == nil)
        #expect(try await SyncEngine(client: gmail.client(), store: store).sync() == .full)

        let image = try #require(try store.bodyPart(messageID: "m1", partID: "2"))
        #expect(image.contentID == "logo.1@mail.example.com" && image.isInline)
        let pdf = try #require(try store.bodyPart(messageID: "m1", partID: "3"))
        #expect(pdf.contentID == nil && !pdf.isInline && pdf.filename == "agenda.pdf")
        #expect(try store.historyID() == String(gmail.historyID))
        #expect(gmail.calls.contains { $0.path == "threads/t1" && $0.query["format"] == "full" })
    }
}

@Suite(.timeLimit(.minutes(10)))
struct AttachmentCacheTests {
    private func makeCache(_ gmail: FakeGmail, _ store: MailStore, _ folder: URL) -> AttachmentCache {
        AttachmentCache(folder: folder, store: store, client: gmail.client())
    }

    /// FR-24, FR-27: a part's bytes are fetched once, written to a file under its message and part ids, and a
    /// second request is answered from disk with no network call, by this cache or a new one on the same folder.
    @Test func fetchesAPartOnceAndAnswersAgainFromDisk() async throws {
        let (gmail, store) = try await syncedMailbox()
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        gmail.clearCalls()
        let cache = makeCache(gmail, store, folder)

        let file = try await cache.file(messageID: "m1", partID: "3")
        #expect(try Data(contentsOf: file) == pdfBytes)
        #expect(file == folder.appending(path: "m1").appending(path: "3"))
        #expect(attachmentCalls(gmail) == ["messages/m1/attachments/att-3"])

        #expect(try await cache.file(messageID: "m1", partID: "3") == file)
        let restarted = makeCache(gmail, store, folder)
        #expect(try await restarted.file(messageID: "m1", partID: "3") == file)
        #expect(attachmentCalls(gmail).count == 1)
    }

    /// Two requests for one part at the same time make one fetch, and both get its file.
    @Test func concurrentRequestsForOnePartMakeOneFetch() async throws {
        let (gmail, store) = try await syncedMailbox()
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        gmail.clearCalls()
        let cache = makeCache(gmail, store, folder)
        let joined = AsyncStream<Void>.makeStream()
        await cache.setObserver(joinedRunningFetch: { joined.continuation.yield() })
        let hold = gmail.hold("messages/m1/attachments/att-2")

        async let first = cache.file(messageID: "m1", partID: "2")
        await hold.arrived()
        async let second = cache.file(messageID: "m1", partID: "2")
        for await _ in joined.stream { break }
        hold.open()

        let (firstFile, secondFile) = try await (first, second)
        #expect(firstFile == secondFile)
        #expect(try Data(contentsOf: firstFile) == pngBytes)
        #expect(attachmentCalls(gmail) == ["messages/m1/attachments/att-2"])
    }

    /// A part whose bytes came inside the message is served from the store, with no call to Gmail.
    @Test func servesBytesSentInsideTheMessageWithNoCall() async throws {
        let (gmail, store) = try await syncedMailbox()
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        gmail.clearCalls()

        let file = try await makeCache(gmail, store, folder).file(messageID: "m1", partID: "4")
        #expect(try Data(contentsOf: file) == noteBytes)
        #expect(gmail.calls.isEmpty)
    }

    @Test func refusesAPartTheStoreLacksOrThatHasNoBytes() async throws {
        let (gmail, store) = try await syncedMailbox()
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        gmail.clearCalls()
        let cache = makeCache(gmail, store, folder)

        await #expect(throws: AttachmentError.partNotFound) { try await cache.file(messageID: "m1", partID: "9") }
        await #expect(throws: AttachmentError.partNotFound) { try await cache.file(messageID: "gone", partID: "2") }
        // The HTML body part is text the store keeps, not bytes to serve.
        await #expect(throws: AttachmentError.noBytes) { try await cache.file(messageID: "m1", partID: "1") }
        #expect(gmail.calls.isEmpty)
    }

    /// Gmail's errors pass through, after the client's retries, and leave no file behind; a later request tries
    /// again.
    @Test func aFailedFetchLeavesNoFileAndIsTriedAgain() async throws {
        let (gmail, store) = try await syncedMailbox()
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        gmail.clearCalls()
        let cache = makeCache(gmail, store, folder)
        gmail.fail("messages/m1/attachments/att-3", with: [404])

        await #expect(throws: GmailError.notFound) { try await cache.file(messageID: "m1", partID: "3") }
        #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "m1/3").path(percentEncoded: false)))
        #expect(try Data(contentsOf: try await cache.file(messageID: "m1", partID: "3")) == pdfBytes)
        #expect(attachmentCalls(gmail).count == 2)
    }

    /// Bytes for a message the store no longer holds are removed; the others stay.
    @Test func removesTheFilesOfMessagesTheStoreNoLongerHolds() async throws {
        let gmail = FakeGmail()
        gmail.add("m1", thread: "t1", minutes: 1, attachments: [attachedPDF])
        gmail.add("m2", thread: "t2", minutes: 2, attachments: [attachedPDF])
        let store = try MailStore.inMemory()
        let engine = SyncEngine(client: gmail.client(), store: store)
        try await engine.sync()
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = makeCache(gmail, store, folder)
        let first = try await cache.file(messageID: "m1", partID: "3")
        let second = try await cache.file(messageID: "m2", partID: "3")

        gmail.delete("m1")
        try await engine.sync()
        #expect(try store.bodyPart(messageID: "m1", partID: "3") == nil)
        try await cache.removeFilesOfDeletedMessages()

        #expect(!FileManager.default.fileExists(atPath: first.deletingLastPathComponent().path(percentEncoded: false)))
        #expect(FileManager.default.fileExists(atPath: second.path(percentEncoded: false)))
        // A cleanup with nothing to remove, or with no folder yet, changes nothing.
        try await cache.removeFilesOfDeletedMessages()
        try await makeCache(gmail, store, folder.appending(path: "missing")).removeFilesOfDeletedMessages()
        #expect(FileManager.default.fileExists(atPath: second.path(percentEncoded: false)))
    }

    /// Every id is one path component: no id names `.`, `..` or a subfolder, and two ids never share a name.
    @Test func idsBecomeSafeDistinctFileNames() {
        let ids = ["1.2", "1_2", "..", ".", "a/b", "a%2Fb", "18c0ffee", ""]
        let names = ids.map(AttachmentCache.fileName)
        #expect(Set(names).count == ids.count)
        #expect(names.allSatisfy { !$0.contains("/") && $0 != "." && $0 != ".." })
        #expect(names.allSatisfy { !$0.isEmpty })
        #expect(names.map(AttachmentCache.id(fromFileName:)) == ids)
        #expect(AttachmentCache.fileName("18c0ffee") == "18c0ffee")
    }

    /// FR-24, FR-27: Gmail gives the only part of a single-part message, here a PDF that is the whole body, the
    /// part id `""`. Its bytes go to a file of their own, and a second request, by this cache or a new one with no
    /// network, is answered from that file with no call.
    @Test func aSinglePartMessagesPartIsAnsweredFromDiskOffline() async throws {
        let gmail = FakeGmail()
        var wholeBody = attachedPDF
        wholeBody.partID = ""
        gmail.add("m1", thread: "t1", minutes: 1, attachments: [wholeBody])
        let store = try MailStore.inMemory()
        try await SyncEngine(client: gmail.client(), store: store).sync()
        #expect(try store.parts(of: "m1").map(\.partID) == [""])
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        gmail.clearCalls()
        let cache = makeCache(gmail, store, folder)

        let file = try await cache.file(messageID: "m1", partID: "")
        #expect(try Data(contentsOf: file) == pdfBytes)
        #expect(file.deletingLastPathComponent() == folder.appending(path: "m1", directoryHint: .isDirectory))
        #expect(!file.hasDirectoryPath)
        #expect(try await cache.file(messageID: "m1", partID: "") == file)
        #expect(attachmentCalls(gmail) == ["messages/m1/attachments/att-"])

        // A host no fake answers fails every call, as a phone with no network does.
        let offline = GmailClient(
            tokens: FixedToken(), baseURL: URL(string: "https://offline.gmail.test/gmail/v1/users/me/")!,
            session: gmail.session)
        let restarted = AttachmentCache(folder: folder, store: store, client: offline)
        #expect(try await restarted.file(messageID: "m1", partID: "") == file)
        #expect(attachmentCalls(gmail).count == 1)

        // The cleanup reads the file's folder back to its message id, and keeps it while the store holds m1.
        try await restarted.removeFilesOfDeletedMessages()
        #expect(FileManager.default.fileExists(atPath: file.path(percentEncoded: false)))
    }

    /// The folder's message folders, which sign-out must leave none of.
    private func messageFolders(in folder: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))
    }

    /// FR-24, FR-27: a fetch whose bytes arrive after sign-out's cleanup (store erased, then `removeAllFiles()`)
    /// writes nothing, so the previous account's bytes don't stay on the phone.
    @Test func aFetchFinishingAfterSignOutLeavesNoFile() async throws {
        let (gmail, store) = try await syncedMailbox()
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        gmail.clearCalls()
        let cache = makeCache(gmail, store, folder)
        let hold = gmail.hold("messages/m1/attachments/att-3")

        let fetch = Task { try await cache.file(messageID: "m1", partID: "3") }
        await hold.arrived()
        try store.eraseAll()
        try await cache.removeFilesOfDeletedMessages()
        try await cache.removeAllFiles()
        hold.open()

        // The cancelled network fetch throws a URLError, which the cache reports as `CancellationError`.
        await #expect(throws: CancellationError.self) { try await fetch.value }
        #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "m1/3").path(percentEncoded: false)))
        #expect(try messageFolders(in: folder).isEmpty)
    }

    /// FR-24, FR-27: a request joined to a network fetch that sign-out cancelled also throws `CancellationError`.
    @Test func aRequestJoinedToACancelledNetworkFetchThrowsCancellationError() async throws {
        let (gmail, store) = try await syncedMailbox()
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = makeCache(gmail, store, folder)
        let joined = AsyncStream<Void>.makeStream()
        await cache.setObserver(joinedRunningFetch: { joined.continuation.yield() })
        let hold = gmail.hold("messages/m1/attachments/att-3")

        let first = Task { try await cache.file(messageID: "m1", partID: "3") }
        await hold.arrived()
        let second = Task { try await cache.file(messageID: "m1", partID: "3") }
        for await _ in joined.stream { break }
        try await cache.removeAllFiles()
        hold.open()

        await #expect(throws: CancellationError.self) { try await first.value }
        await #expect(throws: CancellationError.self) { try await second.value }
    }

    /// The same for a part served from the store's bytes, which needs no network: the cleanup runs after the fetch
    /// has its bytes and before it writes.
    @Test func anInlineFetchFinishingAfterSignOutLeavesNoFile() async throws {
        let (gmail, store) = try await syncedMailbox()
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = makeCache(gmail, store, folder)
        let arrived = AsyncStream<Void>.makeStream()
        let proceed = AsyncStream<Void>.makeStream()
        await cache.setObserver(beforeWrite: {
            arrived.continuation.yield()
            for await _ in proceed.stream { break }
        })

        let fetch = Task { try await cache.file(messageID: "m1", partID: "4") }
        for await _ in arrived.stream { break }
        try store.eraseAll()
        try await cache.removeAllFiles()
        proceed.continuation.yield()

        await #expect(throws: CancellationError.self) { try await fetch.value }
        #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "m1/4").path(percentEncoded: false)))
        #expect(try messageFolders(in: folder).isEmpty)
    }

    /// A fetch that finishes after an ordinary cleanup, for a message the store still holds, writes its file and is
    /// answered from disk next time. After sign-out the cache fetches again.
    @Test func aFetchFinishingAfterAnOrdinaryCleanupStillWritesItsFile() async throws {
        let (gmail, store) = try await syncedMailbox()
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        gmail.clearCalls()
        let cache = makeCache(gmail, store, folder)
        let hold = gmail.hold("messages/m1/attachments/att-3")

        let fetch = Task { try await cache.file(messageID: "m1", partID: "3") }
        await hold.arrived()
        try await cache.removeFilesOfDeletedMessages()
        hold.open()

        let file = try await fetch.value
        #expect(try Data(contentsOf: file) == pdfBytes)
        #expect(try await cache.file(messageID: "m1", partID: "3") == file)
        #expect(attachmentCalls(gmail).count == 1)

        try await cache.removeAllFiles()
        #expect(try messageFolders(in: folder).isEmpty)
        #expect(try Data(contentsOf: try await cache.file(messageID: "m1", partID: "3")) == pdfBytes)
        #expect(attachmentCalls(gmail).count == 2)
    }

    @Test func theFakeServesTheBytesItIsGivenAndRecordsRequests() async throws {
        let fake = FakeAttachmentCache(bytes: ["m1": ["2": pngBytes]])
        #expect(try Data(contentsOf: try await fake.file(messageID: "m1", partID: "2")) == pngBytes)
        await #expect(throws: AttachmentError.partNotFound) { try await fake.file(messageID: "m1", partID: "3") }
        try await fake.removeFilesOfDeletedMessages()
        #expect(await fake.requests.map(\.partID) == ["2", "3"])
        #expect(await fake.cleanups == 1)
        try await fake.removeAllFiles()
        #expect(await fake.signOutCleanups == 1)
        await #expect(throws: AttachmentError.partNotFound) { try await fake.file(messageID: "m1", partID: "2") }
    }
}
