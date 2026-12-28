import Foundation
import PillarStore
import PillarSync
import SwiftUI
import Testing
import UIKit
@testable import Pillar

private let pdfBytes = Data("%PDF-1.4 made-up agenda".utf8)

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
