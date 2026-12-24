import Foundation
import PillarStore
import PillarSync
import SwiftUI
import Testing
import UIKit
@testable import Pillar

private let pdfBytes = Data("%PDF-1.4 made-up agenda".utf8)

/// FR-27 (PILLAR-125): which parts a message lists as attachments, and what each row shows.
@Suite(.timeLimit(.minutes(1)))
struct AttachmentRowTests {
    private func part(
        _ id: String, _ type: String, filename: String? = nil, text: String? = nil, attachmentID: String? = nil,
        size: Int = 10, contentID: String? = nil, inlineData: Data? = nil
    ) -> MessagePart {
        MessagePart(partID: id, mimeType: type, filename: filename, text: text, attachmentID: attachmentID,
                    size: size, contentID: contentID, inlineData: inlineData)
    }

    /// FR-27: a message's inline image, shown in the body by `cid:`, isn't listed; its PDF attachment is, with its
    /// filename, size and an icon for its type.
    @Test func anInlineImageIsLeftOutAndAnAttachmentListed() {
        let rows = AttachmentRow.rows(messageID: InlineFixture.messageID, parts: InlineFixture.parts)
        #expect(rows.map(\.partID) == ["3"])
        let row = rows[0]
        #expect(row.filename == "agenda.pdf")
        #expect(row.sizeText == ByteCountFormatter.string(fromByteCount: 9, countStyle: .file))
        #expect(row.systemImage == "doc.richtext")
    }

    /// FR-27: a message with no attachments lists none: body text, plain or HTML, is never a row.
    @Test func aMessageWithNoAttachmentsListsNone() {
        let parts = [part("0", "text/plain", text: "Hello"), part("1", "text/html", text: "<p>Hello</p>")]
        #expect(AttachmentRow.rows(messageID: "m1", parts: parts).isEmpty)
        #expect(AttachmentRow.rows(messageID: "m1", parts: []).isEmpty)
    }

    /// FR-27: every part with bytes that the body doesn't show is listed, in the message's order: an image no
    /// `cid:` link names, even one marked inline; a text file; bytes sent inside the message; an unnamed part. A
    /// part with no bytes to open isn't.
    @Test func everyPartTheBodyDoesntShowIsListed() {
        let parts = [
            part("1", "text/html", text: "<p>See <a href='cid:map@example.com'>the map</a></p>"),
            part("2", "image/png", filename: "map.png", attachmentID: "a2", contentID: "map@example.com"),
            part("3", "text/plain", filename: "notes.txt", attachmentID: "a3"),
            part("4", "text/calendar", inlineData: Data("BEGIN:VCALENDAR".utf8)),
            part("5", "application/zip", filename: "", attachmentID: "a5"),
            part("6", "application/pdf", filename: "empty.pdf"),
        ]
        let rows = AttachmentRow.rows(messageID: "m1", parts: parts)
        #expect(rows.map(\.partID) == ["2", "3", "4", "5"])
        #expect(rows.map(\.filename) == ["map.png", "notes.txt", "Attachment.ics", "Attachment.zip"])
        #expect(rows.map(\.systemImage) == ["photo", "doc.text", "calendar", "doc.zipper"])
    }

    @Test func onlyIdenticalCalendarBytesSuppressTheUnnamedCopy() {
        let bytes = Data("BEGIN:VCALENDAR\r\nEND:VCALENDAR\r\n".utf8)
        let alternative = part("0.2", "text/calendar", inlineData: bytes)
        let identical = part("1", "application/ics", filename: "invite.ics", inlineData: bytes)
        let distinct = part("1", "application/ics", filename: "invite.ics", inlineData: Data(repeating: 0, count: bytes.count))
        let onDemand = part("1", "application/ics", filename: "invite.ics", attachmentID: "a1", size: bytes.count)
        #expect(AttachmentRow.rows(messageID: "m1", parts: [alternative, identical]).map(\.partID) == ["1"])
        #expect(AttachmentRow.rows(messageID: "m1", parts: [alternative, distinct]).map(\.partID) == ["0.2", "1"])
        #expect(AttachmentRow.rows(messageID: "m1", parts: [alternative, onDemand]).map(\.partID) == ["0.2", "1"])
        #expect(AttachmentRow.rows(messageID: "m1", parts: [alternative]).map(\.filename) == ["Attachment.ics"])
    }

    @Test(arguments: ["text/calendar", "application/ics", "application/octet-stream"])
    func onlyDeclaredCalendarsDeduplicateWithAnExtensionlessFilename(mimeType: String) {
        let bytes = Data("BEGIN:VCALENDAR\r\nEND:VCALENDAR\r\n".utf8)
        let alternative = part("0.2", "text/calendar", inlineData: bytes)
        let named = part("1", mimeType, filename: "invite", inlineData: bytes)
        let rows = AttachmentRow.rows(messageID: "m1", parts: [alternative, named])
        #expect(rows.map(\.partID) == (mimeType == "application/octet-stream" ? ["0.2", "1"] : ["1"]))
        let namedICS = part("1", mimeType, filename: "invite.ics", inlineData: bytes)
        #expect(AttachmentRow.rows(messageID: "m1", parts: [alternative, namedICS]).map(\.filename) == ["invite.ics"])
    }

    @Test func anInvalidSourceSetKeepsTheImageAttachmentRow() {
        let parts = [
            part("1", "text/html", text: "<img srcset='cid:logo@example.com garbage'>"),
            part("2", "image/png", filename: "logo.png", attachmentID: "a2", contentID: "logo@example.com"),
        ]
        #expect(AttachmentRow.rows(messageID: "m1", parts: parts).map(\.filename) == ["logo.png"])
    }

    /// FR-27: a row names the file safely and reads its size as the Files app does.
    @Test func aRowShowsASafeNameAndAReadableSize() throws {
        let parts = [part("2", "application/octet-stream", filename: "../../report.pdf", attachmentID: "a2",
                          size: 2_500_000)]
        let row = try #require(AttachmentRow.rows(messageID: "m1", parts: parts).first)
        #expect(row.filename == "report.pdf")
        #expect(row.originalFilename == "../../report.pdf")
        #expect(row.sizeText == ByteCountFormatter.string(fromByteCount: 2_500_000, countStyle: .file))
        #expect(row.sizeText.contains("MB"))
        #expect(row.systemImage == "doc.richtext", "A generic type takes its icon from the name")
    }
}

/// FR-27 (PILLAR-125): a tap fetches an attachment through the cache only if it isn't on disk, shows progress
/// while it does, and opens it under its own name.
@MainActor
@Suite(.timeLimit(.minutes(1)))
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
        while await cache.heldFetches == 0 { await Task.yield() }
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
}

/// FR-27 on the fake-data mode's Gmail (PILLAR-D46, B): syncing and opening the receipt fetch none of its
/// attachments; a tap fetches the one tapped, once. In `MailModelTests`, which runs alone, since these switch the
/// fake's one mode for the whole process.
extension MailModelTests {
    private func syncedReceipt() async throws -> (MailStore, GmailClient, URL) {
        let client = GmailClient(
            tokens: FixedToken(), baseURL: FakeGmailServer.baseURL, session: FakeGmailServer.start(.fixture))
        let store = try MailStore.inMemory()
        try await SyncEngine(client: client, store: store).sync()
        let folder = FileManager.default.temporaryDirectory.appending(path: "AttachmentList-\(UUID().uuidString)")
        return (store, client, folder)
    }

    /// FR-27: the receipt lists both its attachments. Syncing it and showing its thread make no
    /// `messages.attachments.get` call for it; a tap on its image makes one and opens it, and a second tap opens
    /// it from disk with none.
    @Test func attachmentsAreFetchedOnlyOnATap() async throws {
        defer { FakeGmailServer.serve(.offline) }
        let (store, client, folder) = try await syncedReceipt()
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = try AttachmentCaches.live(store: store, client: client, folder: folder)
        let thread = ThreadModel(threadID: "t-receipt", store: store, attachments: cache)

        let host = try ImageHost()
        defer { host.close() }
        let controller = UIHostingController(rootView: NavigationStack { ThreadView(model: thread) })
        host.window.rootViewController = controller
        controller.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(500))
        #expect(!FakeGmailServer.attachmentRequests.contains("m-receipt-1"), "Opening the thread fetched an attachment")

        let item = try #require(thread.messages.first)
        let rows = AttachmentRow.rows(messageID: item.id, parts: item.bodyParts)
        #expect(rows.map(\.filename) == ["receipt.txt", "voucher.png"])
        let voucher = rows[1]

        await thread.opener.open(voucher)
        let preview = try #require(thread.opener.preview)
        #expect(preview.url.lastPathComponent == "voucher.png")
        #expect(try Data(contentsOf: preview.url) == FakeGmailServer.logo)
        #expect(FakeGmailServer.attachmentRequests == ["m-receipt-1"])

        thread.opener.preview = nil
        await thread.opener.open(voucher)
        #expect(thread.opener.preview == preview)
        #expect(FakeGmailServer.attachmentRequests == ["m-receipt-1"], "The second tap fetched again")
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
