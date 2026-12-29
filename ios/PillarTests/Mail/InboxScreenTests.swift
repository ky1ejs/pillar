import ComposeFeature
import Foundation
import MailFeature
import PillarAuth
import PillarStore
import PillarSync
import SwiftUI
import Testing
import UIKit
@testable import Pillar

/// The inbox's journeys that the UI tests drove from launch (PILLAR-363), on the app's own views in a hosted window
/// (`HostedScreen`), the fake sign-in a fake-data launch makes (`AppEnvironment.makeAuth`) and the mail it makes
/// (`AppEnvironment.mail`) on the fake Gmail. A control is driven by activating it, which runs its own action, as a
/// tap does. In `MailModelTests`, which runs alone, since these switch the fake Gmail's one mode for the whole
/// process.
extension MailModelTests {
    /// The goal's Done-when journey: sign in, sync, see a fixture thread, open it and read its plain and HTML bodies.
    @Test func signInSyncsAndOpensAFixtureThread() async throws {
        defer { FakeGmailServer.serve(.offline) }
        let folder = try LaunchFolder()
        defer { folder.remove() }
        let auth = Self.fakeAuth("signed-out")
        await auth.start()
        let mail = Self.fakeMail(.fixture, auth: auth, in: folder)
        let screen = try HostedScreen(Self.root(auth: auth, mail: mail))
        defer { screen.close() }

        try await screen.until("the sign-in screen shows") { screen.shows(SignInView.ID.button) }
        try screen.tap(SignInView.ID.button)

        let row = InboxView.ID.row("t-lunch")
        // Each state an action leads to is waited for, not read once: under load the view can be a frame behind.
        try await screen.until("the fixture thread reaches the inbox, from Lunch on Friday's senders") {
            let label = screen.label(of: row) ?? ""
            return label.contains("Lunch on Friday") && label.contains("Ada Fernsby, Bruno Quill")
        }
        try screen.tap(row)

        try await screen.until("the thread opens") { screen.shows(ThreadView.ID.view("t-lunch")) }
        let first = ThreadView.ID.body("m-lunch-1")
        try await screen.until("the first message's plain text body shows") {
            screen.label(of: first)?.contains("The new place on Elm Street opens at noon.") == true
        }
        // The reply is in the same thread (FR-20); its body is HTML, in a web view.
        let reply = ThreadView.ID.body("m-lunch-2")
        try await screen.until("the reply's HTML shows in a web view") {
            await screen.run("document.body.innerText", in: reply)?.contains("book a table for") == true
        }
    }

    /// PILLAR-97: a session whose account left the Gmail scope ungranted syncs nothing and says Pillar wasn't given
    /// access; its button asks Google again (`MainView.grantGmailAccess`), and once granted, the inbox fills.
    @Test func missingGmailAccessAsksGoogleAgainThenSyncs() async throws {
        defer { FakeGmailServer.serve(.offline) }
        let folder = try LaunchFolder()
        defer { folder.remove() }
        let auth = Self.fakeAuth("gmail-scope-missing")
        await auth.start()
        let mail = Self.fakeMail(.fixture, auth: auth, in: folder)
        let screen = try HostedScreen(Self.root(auth: auth, mail: mail))
        defer { screen.close() }

        try await screen.until("the missing-access state shows, titled \"Gmail Access Needed\"") {
            screen.shows(InboxView.ID.failed)
                && screen.allElements.contains { $0.accessibilityLabel == "Gmail Access Needed" }
        }
        #expect(!screen.shows(InboxView.ID.row("t-lunch")))
        try screen.tap(InboxView.ID.grantAccess)
        try await screen.until("the inbox fills") { screen.shows(InboxView.ID.row("t-lunch")) }
    }

    /// Criterion 1 and NFR-2 at launch: on the store an earlier launch's sync left, a cached inbox shows while the
    /// launch restore never answers, with no sync and so no note that Gmail can't be reached, triage off, and its
    /// threads open and read.
    @Test func aCachedInboxShowsWhileTheRestoreNeverAnswers() async throws {
        defer { FakeGmailServer.serve(.offline) }
        let folder = try LaunchFolder()
        defer { folder.remove() }
        try await Self.syncOnce(.fixture, in: folder)

        // The launch's restore, on the fake whose restore never answers, stays out for the rest of the process.
        let auth = Self.fakeAuth("restore-hangs")
        Task { await auth.start() }
        let mail = try await Self.laterMail(.fixture, auth: auth, in: folder)
        let screen = try HostedScreen(Self.root(auth: auth, mail: mail))
        defer { screen.close() }

        let row = InboxView.ID.row("t-garden")
        try await screen.until("the cached inbox shows, with triage unavailable") {
            screen.shows(row) && screen.shows("inbox-triage-unavailable")
        }
        #expect(auth.state == .starting)
        // No sync starts before the restore answers, so nothing says Gmail can't be reached.
        #expect(!screen.shows(InboxView.ID.syncError))
        #expect(mail.syncNote == nil)
        for action in ["inbox-select", "inbox-bulk-archive", "inbox-bulk-trash", "inbox-bulk-labels"] {
            #expect(!screen.shows(action), "\(action) was available before the account was restored")
        }
        // A row's archive and trash, by swipe or VoiceOver's actions, need the account's triage, which isn't there.
        let actions = screen.elements(row).first?.accessibilityCustomActions?.map { $0.name } ?? []
        #expect(actions.isEmpty, "The row offers \(actions)")

        try screen.tap(row)
        let body = ThreadView.ID.body("m-garden-1")
        try await screen.until("the cached thread opens with its text") {
            screen.label(of: body)?.contains("the tulip bulbs arrive next week") == true
        }
        #expect(try mail.store.inboxThreadIDs().contains("t-garden"))
        #expect(auth.state == .starting)
        // Again, after the push and the body's render: a sync while the restore is out fails at once, as no token can
        // be had (`AuthModel.accessToken()`), and records its failure (`lastFailureDiagnostic`), so none has run.
        #expect(mail.lastFailureDiagnostic == nil, "A sync ran before the restore answered")
        #expect(!screen.shows(InboxView.ID.syncError))
        #expect(mail.syncNote == nil)
    }

    /// FR-25 and FR-26 in the thread: the newsletter renders in a web view, its script doesn't run, and the web view is
    /// as tall as the whole mail, down to its last line, each of three times it is opened from the inbox.
    @Test func anHTMLMailRendersWholeInAWebViewEachTimeItOpens() async throws {
        defer { FakeGmailServer.serve(.offline) }
        let folder = try LaunchFolder()
        defer { folder.remove() }
        let auth = Self.fakeAuth("signed-in")
        await auth.start()
        let mail = Self.fakeMail(.fixture, auth: auth, in: folder)
        let screen = try HostedScreen(Self.root(auth: auth, mail: mail))
        defer { screen.close() }

        let row = InboxView.ID.row("t-news")
        let body = ThreadView.ID.body("m-news-1")
        try await screen.until("the newsletter reaches the inbox") { screen.shows(row) }
        for open in 1...3 {
            try screen.tap(row)
            try await screen.until("open \(open): the newsletter's text shows in a web view") {
                await screen.run("document.body.innerText", in: body)?.contains("The street fair is on Saturday") == true
            }
            let text = await screen.run("document.body.innerText", in: body) ?? ""
            #expect(text.contains("Scripts in mail never run."), "Open \(open): the script changed the mail")
            #expect(!text.contains("A script ran."), "Open \(open): the script ran")
            #expect(text.contains("Read the full programme"), "Open \(open): the mail is cut short")
            // Sized to its content inside the thread's scroll view: the whole mail fits, down to its last line.
            try await screen.until("open \(open): the web view is as tall as the mail") {
                guard let page = await screen.run("String(document.documentElement.scrollHeight)", in: body),
                      let height = Double(page), let view = screen.webView(body) else { return false }
                return height > 100 && abs(view.frame.height - height) < 2
            }
            if open < 3 {
                try await screen.back(to: "Inbox")
                try await screen.until("open \(open): the inbox is back") {
                    screen.webView(body) == nil && screen.shows(row)
                }
            }
        }
    }

    /// FR-27 and FR-34 for inline images (PILLAR-140): the sync fetches the newsletter's inline logo ahead, with the
    /// thread never opened, and none of the receipt's attachments. On that kept store, with the fake Gmail offline,
    /// the newsletter shows its logo from the cache.
    @Test func aSyncedInlineImageShowsOffline() async throws {
        defer { FakeGmailServer.serve(.offline) }
        let folder = try LaunchFolder()
        defer { folder.remove() }
        try await Self.syncOnce(.fixture, in: folder)
        #expect(FakeGmailServer.attachmentRequests.contains("m-news-1"),
                "The sync didn't fetch the inline logo: \(FakeGmailServer.attachmentRequests)")
        #expect(!FakeGmailServer.attachmentRequests.contains("m-receipt-1"),
                "The sync fetched an attachment: \(FakeGmailServer.attachmentRequests)")

        let auth = Self.fakeAuth("offline")
        await auth.start()
        let mail = try await Self.laterMail(.offline, auth: auth, in: folder)
        let screen = try HostedScreen(Self.root(auth: auth, mail: mail))
        defer { screen.close() }
        let row = InboxView.ID.row("t-news")
        try await screen.until("the cached inbox shows") { screen.shows(row) }
        try screen.tap(row)
        let body = ThreadView.ID.body("m-news-1")
        try await screen.until("the cached newsletter's text shows") {
            await screen.run("document.body.innerText", in: body)?.contains("The street fair is on Saturday") == true
        }
        // WebKit's own reading of the image: its natural size, 0x0 until it loads.
        try await screen.until("the inline logo loads offline") {
            await screen.run("""
                (() => { const i = document.getElementById('logo'); return i ? i.naturalWidth + 'x' + i.naturalHeight : 'none'; })()
                """, in: body) == "160x48"
        }
    }

    /// A return from the background starts a sync (`ForegroundSync`, which the app's scene phase drives), which lands a
    /// new thread; the launch's own first `active` starts none.
    @Test func returningToTheForegroundSyncs() async throws {
        defer { FakeGmailServer.serve(.offline) }
        let folder = try LaunchFolder()
        defer { folder.remove() }
        let auth = Self.fakeAuth("signed-in")
        await auth.start()
        let session = AppSession(auth: auth)
        let mail = Self.fakeMail(.arriving, session: session, in: folder)
        // The inbox's first appearance syncs, as `MainView` does.
        await mail.refresh()
        #expect(mail.threads.contains { $0.id == "t-garden" })
        var phases = ForegroundSync()

        await phases.phaseChanged(to: .active, session: session, mail: mail)?.value
        #expect(!mail.threads.contains { $0.id == "t-new" }, "The launch's first active synced")

        for phase: ScenePhase in [.inactive, .background, .inactive] {
            let sync = phases.phaseChanged(to: phase, session: session, mail: mail)
            #expect(sync == nil, "\(phase) started a sync")
        }
        await phases.phaseChanged(to: .active, session: session, mail: mail)?.value
        #expect(mail.threads.contains { $0.id == "t-new" }, "The foreground didn't sync")
    }

    /// A long plain text mail gets its links too: mail 21 is long enough that `PlainMailText` looks for them off the
    /// main thread, after it first shows the text, and its web address, and nothing else, becomes a link.
    /// (`InboxTests.testALinkInAPlainTextMailOpensTheBrowser` keeps the short mail and the tap that opens Safari.)
    @Test func aLongPlainTextMailHasItsLinks() async throws {
        let thread = "t-odd-21", message = "m-odd-21", url = "https://tasks.example.com/hollow-lane/notes"
        let store = try MailStore.inMemory()
        do {
            defer { FakeGmailServer.serve(.offline) }
            let client = GmailClient(
                tokens: FixedToken(), baseURL: FakeGmailServer.baseURL, session: FakeGmailServer.start(.oddMail))
            try await SyncEngine(client: client, store: store).sync()
        }
        let model = openThread(thread, in: store)
        let item = try #require(model.messages.first)
        #expect(item.id == message)
        guard case .plain = MessageContent(item).body else {
            Issue.record("\(thread) has no plain text body")
            return
        }
        let screen = try HostedScreen(NavigationStack { ThreadView(model: model) })
        defer { screen.close() }

        let body = ThreadView.ID.body(message)
        try await screen.until("the body shows") { screen.shows(body) }
        // The text's link, as VoiceOver and XCUITest find it: a run of the element's label carrying the link.
        try await screen.until("\(url) is a link") { screen.links(in: body) == [url] }
    }

    // MARK: Helpers

    /// The sign-in a fake-data launch on `mode` makes (`--pillar-fake-auth=<mode>`).
    private static func fakeAuth(_ mode: String) -> AuthModel {
        AppEnvironment.makeAuth(
            arguments: [AppEnvironment.fakeAuthArgument + mode], info: [:], environment: [:], onSignOut: {})
    }

    /// The mail a fake-data launch makes, on the fake Gmail in `mode`, with its store, part bytes and draft in
    /// `folder`, so a later launch on the same folder finds them.
    private static func fakeMail(_ mode: FakeGmailServer.Mode, auth: AuthModel, in folder: LaunchFolder) -> MailModel {
        fakeMail(mode, session: AppSession(auth: auth), in: folder)
    }

    private static func fakeMail(
        _ mode: FakeGmailServer.Mode, session: AppSession, in folder: LaunchFolder
    ) -> MailModel {
        let client = GmailClient(tokens: session, baseURL: FakeGmailServer.baseURL, session: FakeGmailServer.start(mode))
        return AppEnvironment.mail(
            storeURL: folder.url.appending(path: "Mail.sqlite"), client: client,
            accountID: { session.auth.mailAccountID },
            attachmentsFolder: folder.url.appending(path: "Attachments", directoryHint: .isDirectory),
            draftURL: folder.url.appending(path: "Draft.json"), isOnline: { true })
    }

    /// An earlier launch on `folder`, signed in: its first sync, and the inline images it fetches ahead written to
    /// disk, as they are long before the next launch. It returns once that launch has let go of its store, as a
    /// process that ends does (`laterMail` has why).
    private static func syncOnce(_ mode: FakeGmailServer.Mode, in folder: LaunchFolder) async throws {
        weak var earlierStore: MailStore?
        do {
            let auth = fakeAuth("signed-in")
            await auth.start()
            let mail = fakeMail(mode, auth: auth, in: folder)
            earlierStore = mail.store
            await mail.refresh()
            try #require(mail.syncNote == nil && !mail.threads.isEmpty, "The earlier launch didn't sync")
            try await eventually("the earlier launch wrote an inline image") { folder.holdsAFile(in: "Attachments") }
        }
        // Its background work (the search and recipient index fills, the fetch ahead) holds the store until it ends.
        try await eventually("the earlier launch let go of its store") { earlierStore == nil }
    }

    /// Checks `condition` every tenth of a second for up to 30 s on the clock, and fails with `what` if it never holds.
    private static func eventually(_ what: String, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(100)) }
        try #require(condition(), "Never, in 30 s: \(what)")
    }

    /// A later launch's mail, on the store the earlier launch (`syncOnce`) left in `folder`, opened as the app opens it
    /// and checked to be that file, not the empty store in memory `AppEnvironment.mail` falls back to when the file
    /// won't open.
    ///
    /// In one test process the earlier launch's store closes when its last user lets go, at a time nothing here
    /// chooses, and its last connection's close checkpoints the database and holds it locked meanwhile. A store
    /// opened in that moment fails at once (GRDB's default busy mode, which `MailStore` keeps), and the inbox is
    /// empty: CI's failure of `aSyncedInlineImageShowsOffline` on 2026-12-29 ("Never: the cached inbox shows"). In the
    /// app the earlier launch is another process, long gone. So this first opens the file itself, again until it
    /// opens, and keeps it open while the launch opens its own store: with a connection open, no close in between
    /// is the last.
    private static func laterMail(
        _ mode: FakeGmailServer.Mode, auth: AuthModel, in folder: LaunchFolder
    ) async throws -> MailModel {
        let url = folder.url.appending(path: "Mail.sqlite")
        var held: MailStore?
        var refusal = "none"
        let deadline = ContinuousClock.now + .seconds(30)
        while held == nil, ContinuousClock.now < deadline {
            do { held = try MailStore(url: url) } catch {
                refusal = String(describing: error)
                try await Task.sleep(for: .milliseconds(100))
            }
        }
        try #require(held != nil, "The earlier launch's store never opened again: \(refusal)")
        let mail = withExtendedLifetime(held) { fakeMail(mode, auth: auth, in: folder) }
        try #require(!mail.store.isUnavailableFallback, "The launch couldn't open the earlier launch's store")
        return mail
    }

    /// The app's root on `auth` and `mail`, with animations off as under UI tests.
    private static func root(auth: AuthModel, mail: MailModel) -> some View {
        RootView(auth: auth, mail: mail, composeOpener: ComposeOpener(mail: mail)).environment(\.pillarAnimates, false)
    }
}

/// A launch's folder for its store, part bytes and draft, removed at the end of the test.
private struct LaunchFolder {
    let url = FileManager.default.temporaryDirectory.appending(path: "InboxScreen-\(UUID().uuidString)")

    init() throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    func remove() { try? FileManager.default.removeItem(at: url) }

    /// Whether `subfolder` holds a file with bytes in it, at any depth.
    func holdsAFile(in subfolder: String) -> Bool {
        let folder = url.appending(path: subfolder, directoryHint: .isDirectory)
        guard let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.fileSizeKey])
        else { return false }
        return files.contains { item in
            ((item as? URL).flatMap { try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize } ?? 0) > 0
        }
    }
}

extension HostedScreen {
    /// The text of each link in element `id`, as VoiceOver and XCUITest are given them: the runs of its attributed
    /// label marked as a link. (The mark says only that the run is a link, not where it goes.)
    func links(in id: String) -> [String] {
        elements(id).flatMap { element -> [String] in
            guard let label = element.accessibilityAttributedLabel else { return [] }
            var links: [String] = []
            let key = NSAttributedString.Key("UIAccessibilityTokenLink")
            label.enumerateAttribute(key, in: NSRange(location: 0, length: label.length)) { value, range, _ in
                if (value as? Bool) == true { links.append(label.attributedSubstring(from: range).string) }
            }
            return links
        }
    }
}
