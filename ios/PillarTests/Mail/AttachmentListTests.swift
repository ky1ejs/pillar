import Foundation
import MailFeature
import PillarStore
import PillarSync
import SwiftUI
import Testing
import UIKit
@testable import Pillar

/// FR-27 on the fake-data mode's Gmail (PILLAR-D46, B): syncing and opening the receipt fetch none of its
/// attachments; a tap fetches the one tapped, once. In `MailModelTests`, which runs alone, since it switches the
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
        let thread = openThread("t-receipt", in: store, attachments: cache)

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
}
