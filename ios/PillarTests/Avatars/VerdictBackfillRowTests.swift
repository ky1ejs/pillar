import Foundation
import GRDB
import PillarStore
import SwiftUI
import Testing
import UIKit
@testable import Pillar
@testable import PillarSync

/// Inbox mail stored before the app read DMARC verdicts gets them in the background after a sync (decision 0132), on
/// the fake-data mode's Gmail. In `MailModelTests`, which runs alone, since these switch the fake's one mode.
extension MailModelTests {
    /// A signed-in app whose store was filled before verdicts were read: every verdict is null.
    private struct OlderApp {
        let mail: MailModel
        let icons: DomainIcons
        let sites: RecordingSites
    }

    private func withOlderApp(_ body: (OlderApp) async throws -> Void) async throws {
        defer { FakeGmailServer.serve(.offline) }
        let folder = FileManager.default.temporaryDirectory.appending(path: "VerdictBackfill-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let client = GmailClient(
            tokens: FixedToken(), baseURL: FakeGmailServer.baseURL, session: FakeGmailServer.start(.fixture))
        let store = try MailStore.inMemory()
        let engine = SyncEngine(client: client, store: store)
        try await engine.sync()
        // As the "sender domains" migration left mail stored before it. The store reads through its own writer.
        let writer = try #require(store.reader as? any DatabaseWriter)
        try await writer.write { try $0.execute(sql: "UPDATE message SET dmarcVerdict = NULL") }

        let sites = RecordingSites { _ in .image(TestIcon.png(180, 180)) }
        let icons = DomainIcons(
            store: store, fetcher: DomainIconFetcher(transport: sites), folder: folder, isOnline: { true })
        let mail = MailModel(
            store: store, syncer: engine, attachments: FakeAttachmentCache(), sender: FakeMailSender(),
            drafts: .temporary(), threadFetcher: ThreadFetcher(client: client, store: store), domainIcons: icons)
        try await body(OlderApp(mail: mail, icons: icons, sites: sites))
        try await mail.eraseAll()
    }

    private func owed(_ store: MailStore) throws -> Int {
        try store.reader.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM message WHERE dmarcVerdict IS NULL") ?? 0
        }
    }

    /// Whether the thread's inbox row, drawn as the inbox draws it, has the test icon's colour in it.
    private func rowShowsTheIcon(_ id: String, _ app: OlderApp, named name: String) throws -> Bool {
        let thread = try #require(app.mail.threads.first { $0.id == id })
        let renderer = ImageRenderer(
            content: InboxRow(thread: thread).frame(width: 350).environment(\.domainIcons, app.icons))
        renderer.scale = 2
        let image = try #require(renderer.uiImage)
        Attachment.record(try #require(image.pngData()), named: name)
        let source = try #require(image.cgImage)
        var pixels = [UInt8](repeating: 0, count: source.width * source.height * 4)
        let context = try #require(CGContext(
            data: &pixels, width: source.width, height: source.height, bitsPerComponent: 8,
            bytesPerRow: source.width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(source, in: CGRect(x: 0, y: 0, width: source.width, height: source.height))
        // `TestIcon.color` is pure magenta, which nothing else in a row is near.
        let magenta = stride(from: 0, to: pixels.count, by: 4)
            .count { pixels[$0] > 240 && pixels[$0 + 1] < 15 && pixels[$0 + 2] > 240 }
        return magenta > 500
    }

    /// The company's icon is on the phone from another of its mails, opened before. The newsletter was stored before
    /// verdicts were read: its row shows initials until a sync, and then the icon, with its thread never opened.
    @Test func anOlderMailsRowShowsTheIconAfterASyncWithItsThreadNeverOpened() async throws {
        try await withOlderApp { app in
            let store = app.mail.store
            try store.apply(SyncBatch(messages: [Message(
                id: "opened", threadID: "t-opened", internalDate: .now, labelIDs: [], snippet: "",
                headers: MessageHeaders(subject: "", from: EmailAddress(address: "news@gazette.example.com")),
                dmarcVerdict: .pass)]))
            app.icons.opened(try store.recordOpenedDomains(messageIDs: ["opened"], at: .now) { _ in false })
            // Until a deadline, not for 500 tries of 10 ms, which a loaded 3-core runner can end before the walk does.
            var icon: UIImage?
            let deadline = ContinuousClock.now + .seconds(30)
            while icon == nil, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
                icon = await app.icons.icon(for: "gazette.example.com")
            }
            #expect(icon != nil, "The icon never came")
            let asked = app.sites.requests.count
            #expect(try !rowShowsTheIcon("t-news", app, named: "older-mail-before.png"))

            await app.mail.refresh()
            for _ in 0..<500 where app.mail.threads.first(where: { $0.id == "t-news" })?.avatarVerdict != .pass {
                try await Task.sleep(for: .milliseconds(10))
            }

            #expect(try rowShowsTheIcon("t-news", app, named: "older-mail-after.png"))
            #expect(app.sites.requests.count == asked, "A verdict read in the background asked a site for something")
        }
    }

    /// Goal check 4: reading the verdicts of the whole inbox, a pass among them, asks no sender's domain, records none
    /// as opened and starts no icon walk.
    @Test func readingOlderMailsVerdictsAsksNoSenderAndRecordsNoOpen() async throws {
        try await withOlderApp { app in
            let store = app.mail.store
            #expect(try owed(store) > 0)

            await app.mail.refresh()
            for _ in 0..<500 where try owed(store) > 0 { try await Task.sleep(for: .milliseconds(10)) }

            #expect(try owed(store) == 0)
            // Long enough for a walk that a stored pass had started to have asked.
            try await Task.sleep(for: .milliseconds(300))
            #expect(app.mail.threads.contains { $0.avatarVerdict == .pass })
            #expect(app.sites.requests.isEmpty)
            #expect(try await store.reader.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM openedDomain") } == 0)
        }
    }
}
