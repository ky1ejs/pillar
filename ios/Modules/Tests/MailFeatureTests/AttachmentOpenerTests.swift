import Foundation
import PillarStore
import PillarSync
import Testing
@testable import MailFeature

private let pdfBytes = Data("%PDF-1.4 made-up agenda".utf8)

/// FR-27 (PILLAR-125): a tap fetches an attachment through the cache only if it isn't on disk, shows progress
/// while it does, and opens it under its own name.
@MainActor
@Suite(.timeLimit(.minutes(10)))
struct AttachmentOpenerTests {
    private var agenda: AttachmentRow {
        AttachmentRow.rows(messageID: InlineFixture.messageID, parts: InlineFixture.parts)[0]
    }

    /// FR-27: the row shows progress while the bytes are fetched, then Quick Look gets a file named for the
    /// attachment. A second tap opens from disk with no fetch.
    @Test func aTapShowsProgressThenOpensAndASecondTapFetchesNothing() async throws {
        let cache = CountingCache(remote: ["3": pdfBytes], network: .held)
        let opener = AttachmentOpener(cache: cache)
        let row = agenda

        let first = Task { await opener.open(row) }
        try await waitForMail("the fetch to start") { await cache.heldFetches > 0 }
        #expect(opener.state(of: row) == .fetching)
        #expect(AttachmentOpener.detail(of: row, in: .fetching).contains("downloading"))
        #expect(opener.preview == nil)
        await cache.release()
        await first.value

        let preview = try #require(opener.preview)
        #expect(preview.url.lastPathComponent == "agenda.pdf")
        #expect(try Data(contentsOf: preview.url) == pdfBytes)
        #expect(opener.state(of: row) == .idle)
        #expect(await cache.fetches == 1)

        opener.preview = nil
        await opener.open(row)
        #expect(opener.preview?.url == preview.url)
        #expect(await cache.fetches == 1, "The second tap fetched again")
    }

    /// FR-27: with no connection and the bytes not on disk, the row says it needs a connection and nothing opens.
    @Test func offlineAndNotOnDiskTheRowSaysItNeedsAConnection() async {
        let opener = AttachmentOpener(cache: CountingCache(network: .offline))
        await opener.open(agenda)
        #expect(opener.state(of: agenda) == .needsConnection)
        #expect(AttachmentOpener.detail(of: agenda, in: .needsConnection) == "Needs a connection to download")
        #expect(opener.preview == nil)
    }

    /// FR-27: offline with the bytes on disk, it opens.
    @Test func offlineWithTheBytesOnDiskItOpens() async {
        let cache = CountingCache(onDisk: ["3": pdfBytes], network: .offline)
        let opener = AttachmentOpener(cache: cache)
        await opener.open(agenda)
        #expect(opener.preview?.url.lastPathComponent == "agenda.pdf")
        #expect(await cache.fetches == 0)
    }

    /// An attachment Gmail no longer has says it couldn't be downloaded.
    @Test func aFetchGmailRefusesSaysSo() async {
        let opener = AttachmentOpener(cache: CountingCache())
        await opener.open(agenda)
        #expect(opener.state(of: agenda) == .failed)
        #expect(opener.preview == nil)
    }

    /// A file saved has the attachment's bytes, where the user said, in place of what was there. The panel is offered the safe
    /// name only, and only once the bytes are here.
    @Test func anAttachmentIsSavedWhereTheUserSays() async throws {
        let cache = CountingCache(remote: ["3": pdfBytes], network: .held)
        let opener = AttachmentOpener(cache: cache)
        let row = AttachmentRow.rows(messageID: InlineFixture.messageID, parts: [
            MessagePart(partID: "3", mimeType: "application/pdf", filename: "../../Library/.agenda.html", attachmentID: "a", size: 9),
        ])[0]
        let folder = FileManager.default.temporaryDirectory.appending(path: "Saved-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let place = folder.appending(path: "Chosen.pdf")
        try Data("An older file, longer than the new one is".utf8).write(to: place)
        var offered: [String] = []

        let save = Task { await opener.save(row) { offered.append($0); return place } }
        try await waitForMail("the fetch to start") { await cache.heldFetches > 0 }
        #expect(opener.state(of: row) == .fetching && offered.isEmpty)
        await cache.release()
        await save.value

        #expect(offered == [row.filename] && !row.filename.contains("/") && !row.filename.hasPrefix("."), "\(offered)")
        #expect(try Data(contentsOf: place) == pdfBytes)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["Chosen.pdf"])
        #expect(opener.state(of: row) == .idle && opener.preview == nil)
        #expect(try mark(of: place) == kLSQuarantineTypeEmailAttachment as String)
    }

    /// Cancelled, or with no connection, nothing is written, and without the bytes nobody is asked where. A place that can't
    /// be written says so, and the next try can work.
    @Test func anAttachmentThatIsntSavedSaysWhy() async throws {
        let row = agenda
        let folder = FileManager.default.temporaryDirectory.appending(path: "Unsaved-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }

        let offline = AttachmentOpener(cache: CountingCache(network: .offline))
        await offline.save(row) { _ in Issue.record("Asked where to save nothing"); return nil }
        #expect(offline.state(of: row) == .needsConnection)

        let opener = AttachmentOpener(cache: CountingCache(onDisk: ["3": pdfBytes]))
        await opener.save(row) { _ in nil }
        #expect(opener.state(of: row) == .idle)
        await opener.save(row) { folder.appending(path: $0) }
        #expect(opener.state(of: row) == .notSaved)
        #expect(AttachmentOpener.detail(of: row, in: .notSaved) == "Couldn't be saved there")

        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        await opener.save(row) { folder.appending(path: $0) }
        #expect(opener.state(of: row) == .idle)
        #expect(try Data(contentsOf: folder.appending(path: "agenda.pdf")) == pdfBytes)
    }

    /// What Quick Look shows, and can hand on to another app, has Gatekeeper's mark too.
    @Test func anOpenedAttachmentIsMarkedAsFromMail() async throws {
        let opener = AttachmentOpener(cache: CountingCache(onDisk: ["3": pdfBytes]))
        await opener.open(agenda)
        #expect(try mark(of: #require(opener.preview?.url)) == kLSQuarantineTypeEmailAttachment as String)
    }

    /// The type on macOS's quarantine mark. These tests have no sandbox, whose own mark has none.
    private func mark(of file: URL) throws -> String? {
        try file.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties?[kLSQuarantineTypeKey as String] as? String
    }

    private func syncedReceipt() async throws -> (MailStore, GmailClient, URL) {
        let client = GmailClient(
            tokens: FixedToken(), baseURL: FakeGmailServer.baseURL, session: FakeGmailServer.start(.fixture))
        let store = try MailStore.inMemory()
        try await SyncEngine(client: client, store: store).sync()
        let folder = FileManager.default.temporaryDirectory.appending(path: "AttachmentList-\(UUID().uuidString)")
        return (store, client, folder)
    }

    /// FR-27 with the fake Gmail offline: an attachment not on disk says it needs a connection and nothing
    /// crashes; once fetched with a connection, it opens offline.
    @Test func anAttachmentNeedsAConnectionUntilItIsOnDisk() async throws {
        defer { FakeGmailServer.serve(.offline) }
        let (store, client, folder) = try await syncedReceipt()
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = try AttachmentCaches.live(store: store, client: client, folder: folder)
        let opener = AttachmentOpener(cache: cache)
        let item = try #require(ThreadModel(threadID: "t-receipt", store: store, attachments: cache).messages.first)
        let receipt = try #require(AttachmentRow.rows(messageID: item.id, parts: item.bodyParts).first)

        FakeGmailServer.serve(.offline)
        await opener.open(receipt)
        #expect(opener.state(of: receipt) == .needsConnection)
        #expect(opener.preview == nil)

        FakeGmailServer.serve(.fixture)
        await opener.open(receipt)
        #expect(opener.preview?.url.lastPathComponent == "receipt.txt")

        FakeGmailServer.serve(.offline)
        opener.preview = nil
        await opener.open(receipt)
        #expect(opener.state(of: receipt) == .idle)
        #expect(opener.preview?.url.lastPathComponent == "receipt.txt")
        #expect(FakeGmailServer.attachmentRequests.isEmpty, "The offline open reached for Gmail")
    }
}
