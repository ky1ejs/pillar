import Foundation
import GRDB
import MailFeature
import PillarAvatars
import PillarStore
import SwiftUI
import Synchronization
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

    private func withOlderApp(
        answer: @escaping @Sendable (URL) async throws -> RecordingSites.Reply = { _ in .image(TestIcon.png(180, 180)) },
        _ body: (OlderApp) async throws -> Void
    ) async throws {
        defer { FakeGmailServer.serve(.offline) }
        let folder = FileManager.default.temporaryDirectory.appending(path: "VerdictBackfill-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let client = GmailClient(
            tokens: FixedToken(), baseURL: FakeGmailServer.baseURL, session: FakeGmailServer.start(.fixture))
        let sites = RecordingSites(answer)
        // As `makeMail` calls it for the live app, but for the folders, the transport and the network's state.
        let mail = AppEnvironment.mail(
            storeURL: folder.appending(path: "Mail.sqlite"), client: client, accountID: { "sam" },
            attachmentsFolder: folder.appending(path: "Attachments"), draftURL: folder.appending(path: "Draft.json"),
            iconFetcher: DomainIconFetcher(transport: sites), isOnline: { true })
        // By an engine that tells the app nothing.
        let engine = SyncEngine(client: client, store: mail.store)
        try await engine.sync()
        await engine.sendAsRefreshEnded()
        // As the "sender domains" migration left mail stored before it. The store reads through its own writer.
        let writer = try #require(mail.store.reader as? any DatabaseWriter)
        try await writer.write { try $0.execute(sql: "UPDATE message SET dmarcVerdict = NULL") }

        try await body(OlderApp(mail: mail, icons: try #require(mail.domainIcons), sites: sites))
        try await mail.eraseAll()
    }

    private static let mainDomain = ["https://example.com/apple-touch-icon.png"]

    private func opens(_ store: MailStore) throws -> Int {
        try store.reader.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM openedDomain") ?? 0 }
    }

    /// Long enough for a request that shouldn't happen to have happened.
    private func settle() async throws { try await Task.sleep(for: .milliseconds(300)) }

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

    /// The newsletter was stored before verdicts were read: its row shows initials until a sync, and then its company's
    /// icon, with nothing ever opened (decision 0157).
    @Test func anOlderMailsRowShowsTheIconAfterASyncWithNothingOpened() async throws {
        try await withOlderApp { app in
            app.icons.isActive = true
            try await settle()
            #expect(app.sites.urls.isEmpty, "Asked before a sync")
            #expect(try !rowShowsTheIcon("t-news", app, named: "older-mail-before.png"))

            await app.mail.refresh()
            let avatar = try await avatarOnScreen(EmailAddress(address: "news@gazette.example.com"), icons: app.icons) {
                $0.count(TestIcon.color) > 500
            }
            #expect(avatar.count(TestIcon.color) > 500, "The icon never came")
            #expect(try rowShowsTheIcon("t-news", app, named: "older-mail-after.png"))
            #expect(app.sites.urls == Self.mainDomain)
            #expect(try opens(app.mail.store) == 0)
        }
    }

    /// Reading the verdicts of the whole inbox, a pass, a failure and a mail with no result among them, asks Gmail alone.
    /// The pass it stored then has its company's main domain asked, once, and nothing is recorded as opened. While the app
    /// isn't in use, the verdicts are read and no company is asked.
    @Test(arguments: [true, false])
    func readingOlderMailsVerdictsAsksOnlyTheVerifiedCompanysMainDomain(inUse: Bool) async throws {
        try await withOlderApp { app in
            let store = app.mail.store
            app.icons.isActive = inUse
            #expect(try owed(store) > 0)

            for _ in 0..<2 {
                await app.mail.refresh()
                let deadline = ContinuousClock.now + .seconds(30)
                while try owed(store) > 0, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
                #expect(try owed(store) == 0)
                if inUse { try await wait("the company to be asked") { !app.sites.urls.isEmpty } }
                try await settle()
                #expect(app.sites.urls == (inUse ? Self.mainDomain : []))
            }
            #expect(app.mail.threads.contains { $0.avatarVerdict == .pass })
            #expect(try opens(store) == 0)
        }
    }

    /// A sync that brings mail with its verdict, and no older mail to read.
    @Test func aSyncAsksTheMainDomainOfTheVerifiedCompanyItBrought() async throws {
        try await withOlderApp { app in
            try await app.mail.eraseAll()
            app.icons.isActive = true
            await app.mail.refresh()
            try await wait("the company to be asked") { !app.sites.urls.isEmpty }
            try await settle()
            #expect(app.sites.urls == Self.mainDomain)
            #expect(try opens(app.mail.store) == 0)
        }
    }

    /// Opening a thread reads the verdict its mail lacks. That verdict starts the lookup, with no sync and before the open
    /// is recorded. Reading one that isn't a pass starts none.
    @Test func theVerdictAnOpenReadsStartsItsCompanysLookup() async throws {
        try await withOlderApp { app in
            app.icons.isActive = true
            for id in ["t-receipt", "t-garden"] {
                await app.mail.thread(for: ThreadRoute(threadID: id)).fetchMissingVerdicts()
            }
            try await settle()
            #expect(app.sites.urls.isEmpty)

            await app.mail.thread(for: ThreadRoute(threadID: "t-news")).fetchMissingVerdicts()
            try await wait("the company to be asked") { !app.sites.urls.isEmpty }
            try await settle()
            #expect(app.sites.urls == Self.mainDomain)
            #expect(try opens(app.mail.store) == 0)
        }
    }

    /// The company's site never answers. The sync ends, and the backfill reads every verdict.
    @Test func aSiteThatNeverAnswersHoldsUpNeitherASyncNorTheBackfill() async throws {
        let held = Mutex(true)
        defer { held.withLock { $0 = false } }
        try await withOlderApp(answer: { _ in
            while held.withLock({ $0 }) { await RecordingSites.hold(for: .milliseconds(5)) }
            return .missing
        }) { app in
            app.icons.isActive = true
            await app.mail.refresh()
            try await wait("the company to be asked") { !app.sites.urls.isEmpty }
            try await wait("the verdicts") { (try? owed(app.mail.store)) == 0 }
            await app.mail.refresh()
            #expect(app.mail.lastFailureDiagnostic == nil)
            #expect(app.sites.urls == Self.mainDomain)
        }
    }
}
