import Foundation
@testable import PillarStore
import Synchronization
import Testing
@testable import PillarSync

/// Made-up bytes, 12, 43 and 39 bytes long.
private let imageBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x01, 0x02, 0x03])
private let pdfBytes = Data("%PDF-1.4 made-up agenda for the garden club".utf8)
private let noteBytes = Data("A made-up note sent inside the message.".utf8)

private func attachment(_ partID: String, _ mimeType: String, _ name: String, _ bytes: Data, cid: String? = nil)
    -> FakeGmail.Attachment {
    FakeGmail.Attachment(
        partID: partID, mimeType: mimeType, filename: name, contentID: cid,
        disposition: cid == nil ? "attachment" : "inline", bytes: bytes)
}

private func temporaryFolder() throws -> URL {
    let folder = FileManager.default.temporaryDirectory.appending(path: "AttachmentLimit-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder
}

private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) }

/// Says a file was last opened `secondsAgo` seconds ago.
private func openedAgo(_ url: URL, _ secondsAgo: Double) throws {
    try FileManager.default.setAttributes(
        [.modificationDate: Date(timeIntervalSinceNow: -secondsAgo)], ofItemAtPath: url.path(percentEncoded: false))
}

/// Mail with an inline image (part 2) and two attachments (parts 3 and 4), in an inbox thread `t1` as `m1`, and
/// in a thread `t2` as `m2`, which is archived once synced when `archiveSecond` is set.
private func mailbox(archiveSecond: Bool) async throws -> (FakeGmail, MailStore) {
    let gmail = FakeGmail()
    for (id, thread, minutes) in [("m1", "t1", 1), ("m2", "t2", 2)] {
        gmail.add(
            id, thread: thread, minutes: minutes, html: "<img src=\"cid:logo@mail.example.com\">",
            attachments: [
                attachment("2", "image/png", "logo.png", imageBytes, cid: "<logo@mail.example.com>"),
                attachment("3", "application/pdf", "agenda.pdf", pdfBytes),
                attachment("4", "application/octet-stream", "note.bin", noteBytes),
            ])
    }
    let store = try MailStore.inMemory()
    let engine = SyncEngine(client: gmail.client(), store: store)
    try await engine.sync()
    if archiveSecond {
        gmail.archive(thread: "t2")
        try await engine.sync()
    }
    return (gmail, store)
}

@Suite(.timeLimit(.minutes(10)))
struct AttachmentCacheLimitTests {
    /// FR-24, FR-27: after a sync's cleanup, a folder over the cap loses the files opened longest ago first, each
    /// with its `.named` link, until it fits; newer files stay.
    @Test func cleanupRemovesTheLeastRecentlyOpenedFilesFirst() async throws {
        let (gmail, store) = try await mailbox(archiveSecond: false)
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let roomy = AttachmentCache(folder: folder, store: store, client: gmail.client())
        let pdfNamed = try await roomy.file(
            messageID: "m1", partID: "3", filename: "agenda.pdf", mimeType: "application/pdf")
        let note = try await roomy.file(messageID: "m1", partID: "4")
        let pdf = folder.appending(path: "m1/3")
        try openedAgo(pdf, 300)
        try openedAgo(note, 200)
        #expect(exists(pdfNamed))

        // 82 bytes held; a cap of 50 takes the oldest, the PDF, and stops: 39 fit.
        try await AttachmentCache(folder: folder, store: store, client: gmail.client(), limit: 50)
            .removeFilesOfDeletedMessages()
        #expect(!exists(pdf) && !exists(pdfNamed) && !exists(pdf.appendingPathExtension("named")))
        #expect(exists(note))

        // A cap of 0 empties it, down to the message's folder.
        try await AttachmentCache(folder: folder, store: store, client: gmail.client(), limit: 0)
            .removeFilesOfDeletedMessages()
        #expect(!exists(note) && !exists(folder.appending(path: "m1")))
    }

    /// FR-24, FR-27: opening a file again makes it the most recently opened, so a file read lately outlives one
    /// written later but not read since.
    @Test func openingAFileAgainKeepsItLonger() async throws {
        let (gmail, store) = try await mailbox(archiveSecond: false)
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = AttachmentCache(folder: folder, store: store, client: gmail.client())
        let pdf = try await cache.file(messageID: "m1", partID: "3")
        let note = try await cache.file(messageID: "m1", partID: "4")
        try openedAgo(pdf, 300)
        try openedAgo(note, 200)
        _ = try await cache.file(messageID: "m1", partID: "3")

        try await AttachmentCache(folder: folder, store: store, client: gmail.client(), limit: 50)
            .removeFilesOfDeletedMessages()
        #expect(exists(pdf) && !exists(note))
    }

    /// FR-24, FR-27: a fetch that writes a file over the cap evicts older files at once, and keeps its own and the
    /// file handed out just before it, which its caller may still be using.
    @Test func aFetchThatFillsTheFolderEvictsOlderFiles() async throws {
        let (gmail, store) = try await mailbox(archiveSecond: false)
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = AttachmentCache(folder: folder, store: store, client: gmail.client(), limit: 50)
        let pdf = try await cache.file(messageID: "m1", partID: "3")
        try openedAgo(pdf, 100)
        let note = try await cache.file(messageID: "m1", partID: "4")
        #expect(exists(pdf) && exists(note))
        _ = try await cache.file(messageID: "m1", partID: "2")
        #expect(!exists(pdf) && exists(note))
        // The evicted file is fetched again when it is opened again.
        gmail.clearCalls()
        #expect(try Data(contentsOf: try await cache.file(messageID: "m1", partID: "3")) == pdfBytes)
        #expect(gmail.calls.map(\.path).filter { $0.contains("/attachments/") } == ["messages/m1/attachments/att-3"])
    }

    @Test(arguments: [false, true])
    func prefetchReclaimsSpaceAndRetriesTheSameWriteOnce(storageStaysFull: Bool) async throws {
        let (gmail, store) = try await mailbox(archiveSecond: false)
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = AttachmentCache(folder: folder, store: store, client: gmail.client())
        let inboxImage = try await cache.file(messageID: "m1", partID: "2")
        let oldest = folder.appending(path: "m1/3")
        let named = try await cache.file(
            messageID: "m1", partID: "3", filename: "agenda.pdf", mimeType: "application/pdf")
        let newer = try await cache.file(messageID: "m2", partID: "3")
        let lastHandedOut = try await cache.file(messageID: "m1", partID: "4")
        try openedAgo(inboxImage, 400)
        try openedAgo(lastHandedOut, 300)
        try openedAgo(oldest, 200)
        try openedAgo(newer, 100)

        // The cache is below its usual limit. Simulate no room for the write until an eligible file goes.
        let attempts = Mutex(0)
        await cache.setObserver(beforeWriteAttempt: {
            attempts.withLock { $0 += 1 }
            if storageStaysFull || exists(oldest) { throw CocoaError(.fileWriteOutOfSpace) }
        })
        gmail.clearCalls()
        let destination = folder.appending(path: "m2/2")
        if storageStaysFull {
            await #expect(throws: CocoaError(.fileWriteOutOfSpace)) {
                try await cache.prefetch(messageID: "m2", partID: "2")
            }
            #expect(!exists(destination))
        } else {
            try await cache.prefetch(messageID: "m2", partID: "2")
            #expect(try Data(contentsOf: destination) == imageBytes)
        }
        #expect(attempts.withLock { $0 } == 2)
        #expect(gmail.calls.map(\.path) == ["messages/m2/attachments/att-2"])
        #expect(!exists(oldest) && !exists(named))
        #expect(exists(inboxImage) && exists(lastHandedOut) && exists(newer))
    }

    /// FR-24, FR-27: an inline image of inbox mail stays, even when that leaves the folder over the cap; an
    /// attachment of the same message and the inline image of mail that left the inbox go.
    @Test func keepsInlineImagesOfInboxMail() async throws {
        let (gmail, store) = try await mailbox(archiveSecond: true)
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let roomy = AttachmentCache(folder: folder, store: store, client: gmail.client())
        var files: [String: URL] = [:]
        for (message, part) in [("m1", "2"), ("m1", "3"), ("m2", "2"), ("m2", "3")] {
            files[message + part] = try await roomy.file(messageID: message, partID: part)
        }
        // The inbox image is the oldest of all.
        try openedAgo(files["m12"]!, 900)

        try await AttachmentCache(folder: folder, store: store, client: gmail.client(), limit: 0)
            .removeFilesOfDeletedMessages()
        #expect(exists(files["m12"]!))
        #expect(!exists(files["m13"]!) && !exists(files["m22"]!) && !exists(files["m23"]!))
    }

    /// FR-24, FR-27: a part with a fetch under way is never evicted, and the file the fetch writes stays though
    /// the folder is over the cap.
    @Test func neverEvictsAFileAFetchIsWriting() async throws {
        let (gmail, store) = try await mailbox(archiveSecond: false)
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = AttachmentCache(folder: folder, store: store, client: gmail.client(), limit: 10)
        let note = try await AttachmentCache(folder: folder, store: store, client: gmail.client())
            .file(messageID: "m1", partID: "4")
        let hold = gmail.hold("messages/m1/attachments/att-3")

        let fetch = Task { try await cache.file(messageID: "m1", partID: "3") }
        await hold.arrived()
        try await cache.removeFilesOfDeletedMessages()
        #expect(!exists(note))
        hold.open()

        let pdf = try await fetch.value
        #expect(try Data(contentsOf: pdf) == pdfBytes)
        // Over the cap and no longer in flight, it is a candidate like any other once another part is handed out.
        _ = try await cache.file(messageID: "m1", partID: "2")
        _ = try await cache.file(messageID: "m1", partID: "4")
        #expect(!exists(pdf))
    }

    /// FR-24, FR-27: a part a request still uses is never evicted. The `afterFetch` hook runs an eviction in the
    /// window between a request getting its file and using it, as another fetch's write could; the read and the
    /// link still find the file. (Fails with `pins` left out of `enforceLimit()`.)
    @Test func aPartInUseSurvivesAnEvictionBetweenItsFetchAndItsUse() async throws {
        let (gmail, store) = try await mailbox(archiveSecond: false)
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = AttachmentCache(folder: folder, store: store, client: gmail.client(), limit: 1)
        await cache.setObserver(afterFetch: { try? await cache.removeFilesOfDeletedMessages() })
        #expect(try await cache.contents(messageID: "m1", partID: "3") == pdfBytes)
        let named = try await cache.file(
            messageID: "m1", partID: "4", filename: "note.bin", mimeType: "application/octet-stream")
        #expect(exists(named))
    }

    /// FR-27: the file Quick Look shows survives two image loads over the cap. Image loads hand out bytes, so they
    /// don't take the slot of the file handed out last. (Fails when `contents` sets `lastHandedOut`.)
    @Test func theFileQuickLookShowsSurvivesTwoImageLoads() async throws {
        let (gmail, store) = try await mailbox(archiveSecond: true)
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        // 12 bytes of inbox inline image fill a cap of 11 alone; m2 left the inbox, so its files can go.
        let cache = AttachmentCache(folder: folder, store: store, client: gmail.client(), limit: 11)
        _ = try await cache.file(messageID: "m1", partID: "2")
        let named = try await cache.file(
            messageID: "m1", partID: "3", filename: "agenda.pdf", mimeType: "application/pdf")
        _ = try await cache.contents(messageID: "m2", partID: "2")
        _ = try await cache.contents(messageID: "m2", partID: "4")
        #expect(exists(named))
    }

    /// FR-24, FR-27: the file a caller was just handed survives the next fetch that writes, even when files that
    /// are never evicted fill the cap on their own, and is evicted once another file has been handed out after it.
    @Test func theFileHandedOutLastSurvivesTheNextFetch() async throws {
        let (gmail, store) = try await mailbox(archiveSecond: false)
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        // 12 bytes of inbox inline image fill a cap of 11 alone.
        let cache = AttachmentCache(folder: folder, store: store, client: gmail.client(), limit: 11)
        _ = try await cache.file(messageID: "m1", partID: "2")
        let named = try await cache.file(
            messageID: "m1", partID: "3", filename: "agenda.pdf", mimeType: "application/pdf")
        _ = try await cache.file(messageID: "m1", partID: "4")
        #expect(exists(named))
        _ = try await cache.file(messageID: "m2", partID: "3")
        #expect(!exists(named))
    }

    /// A folder at or under the cap, or with no folder yet, is left as it is, and so is a file no fetch of ours
    /// made, such as the temporary file an atomic write is filling.
    @Test func leavesAFolderUnderTheCapAndFilesItDoesNotKnow() async throws {
        let (gmail, store) = try await mailbox(archiveSecond: false)
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let roomy = AttachmentCache(folder: folder, store: store, client: gmail.client())
        let pdf = try await roomy.file(messageID: "m1", partID: "3")
        let note = try await roomy.file(messageID: "m1", partID: "4")
        let temporary = folder.appending(path: "m1/3.tmp0a1b2c")
        try Data(count: 100).write(to: temporary)

        try await AttachmentCache(folder: folder, store: store, client: gmail.client(), limit: pdfBytes.count + noteBytes.count)
            .removeFilesOfDeletedMessages()
        #expect(exists(pdf) && exists(note))
        try await AttachmentCache(folder: folder, store: store, client: gmail.client(), limit: 1)
            .removeFilesOfDeletedMessages()
        #expect(!exists(pdf) && !exists(note) && exists(temporary))
        try await AttachmentCache(folder: folder.appending(path: "missing"), store: store, client: gmail.client(), limit: 0)
            .removeFilesOfDeletedMessages()
    }
}
