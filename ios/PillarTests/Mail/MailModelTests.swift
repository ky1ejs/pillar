import Foundation
import MailFeature
import PillarAuth
import PillarAuthLive
import PillarRoot
import PillarStore
import PillarSync
import SwiftUI
import Synchronization
import Testing
@testable import Pillar

// Serialized: the tests that start `FakeGmailServer` switch its one mode for the whole process.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct MailModelTests {
    @Test func swipeDepartureAcceptsAReconciledThreadWithTheSameMessages() async throws {
        let store = try Cached.store()
        let original = try #require(try store.threadRows(ids: ["t-lunch"]).first)
        let edit = try #require(try store.archive(threadID: original.id, accountID: "account"))
        try store.markArchivesDelivered(ids: [edit], accountID: "account")
        var membership = MailStore.inboxMembership(original.id).values(in: store.reader).makeAsyncIterator()
        let archived = try await membership.next()
        #expect(!InboxSwipe.canFinishDeparture(isInStore: nil, isVisible: true))
        #expect(archived == false)
        #expect(!InboxSwipe.canFinishDeparture(isInStore: archived, isVisible: true))

        #expect(try store.reconcileArchive(id: edit, accountID: "account", with: SyncBatch(messages: [
            Cached.message("m1", thread: original.id, minutes: 0, from: Cached.ada, subject: "Lunch on Friday"),
            Cached.message("m2", thread: original.id, minutes: 30, from: Cached.bruno, subject: "Re: Lunch on Friday"),
        ]), ifNothingWrittenSince: store.writeMark()))
        #expect(try store.threadRows(ids: [original.id]).first?.visibleMessageIDs == original.visibleMessageIDs)
        let restored = try await membership.next()
        #expect(restored == true)
        #expect(InboxSwipe.canFinishDeparture(isInStore: restored, isVisible: true))
    }

    /// FR-27 with the fake Gmail offline: the newsletter's inline logo isn't on disk and can't be fetched, so it
    /// stays empty while the rest of the mail renders. The next time the message opens with a connection, the
    /// cache fetches it and it shows.
    @Test func anInlineImageShowsTheNextTimeItsMessageOpensOnline() async throws {
        let client = GmailClient(
            tokens: FixedToken(), baseURL: FakeGmailServer.baseURL, session: FakeGmailServer.start(.fixture))
        defer { FakeGmailServer.serve(.offline) }
        let store = try MailStore.inMemory()
        try await SyncEngine(client: client, store: store).sync()
        let folder = FileManager.default.temporaryDirectory.appending(path: "InlineImage-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = try AttachmentCaches.live(store: store, client: client, folder: folder)
        let thread = openThread("t-news", in: store, attachments: cache)
        let item = try #require(thread.messages.first)
        guard case .html(let html) = MessageContent(item).body else {
            Issue.record("The newsletter has no HTML body")
            return
        }
        let host = try ImageHost()
        defer { host.close() }
        func open() async throws -> MailWebPage {
            let page = MailWebPage(
                open: { _ in }, images: MailImages(messageID: item.id, parts: item.bodyParts, cache: cache))
            host.show(page.webView)
            try await page.load(html)
            return page
        }

        FakeGmailServer.serve(.offline)
        let offline = try await open()
        #expect(try await offline.run("document.getElementById('scripted').textContent") == "Scripts in mail never run.")
        #expect(try await offline.logoSize() == "0x0")

        FakeGmailServer.serve(.fixture)
        let online = try await open()
        #expect(try await online.logoSize() == "160x48")
    }

    @Test func theInboxRendersFromTheStoreAtOnceWithNoSync() throws {
        let syncer = ScriptedSyncer()
        let mail = MailModel(store: try Cached.store(), syncer: syncer)

        // Read in init, before any sync and with no await: a cached inbox is there on the first frame (NFR-2).
        #expect(mail.threads.map(\.id) == ["t-lunch", "t-garden"])
        #expect(mail.content == .threads)
        let lunch = mail.threads[0]
        #expect(lunch.senderNames == ["Ada Fernsby", "Bruno Quill"])
        #expect(lunch.subject == "Lunch on Friday")
        #expect(lunch.snippet == "Snippet of m2")
        #expect(lunch.messageCount == 2)
        #expect(lunch.isUnread)
        #expect(!mail.threads[1].isUnread)
        try render(InboxView(mail: mail))
        #expect(syncer.calls == 0)
    }

    @Test func aFailedFirstSyncShowsTheError() async throws {
        let mail = MailModel(
            store: try MailStore.inMemory(), syncer: ScriptedSyncer { throw URLError(.notConnectedToInternet) })
        await mail.refresh()
        // No mail is on the phone, so the error doesn't say any can be read.
        let message = "Gmail can't be reached. Check your connection and try again."
        #expect(mail.content == .failed(message))
        #expect(mail.syncNote == nil)
        try render(InboxView(mail: mail))
    }

    @Test func anUnresolvedAccountShowsTheRetryableFirstSyncFailure() async throws {
        let store = try MailStore.inMemory()
        let client = GmailClient(
            tokens: FixedToken(), baseURL: FakeGmailServer.baseURL, session: FakeGmailServer.start(.fixture))
        let mail = MailModel(store: store, syncer: SyncEngine(client: client, store: store, accountID: { nil }))
        #expect(mail.content == .firstSync)

        await mail.refresh()

        let message = "Gmail can't be reached. Check your connection and try again."
        #expect(!mail.hasCachedMail)
        #expect(mail.content == .failed(message))
        #expect(!mail.needsGmailAccess)
        try render(InboxView(mail: mail))
    }

    @Test func aFailedSyncOverAnEmptyCachedInboxSaysWhy() async throws {
        let store = try MailStore.inMemory()
        try store.apply(SyncBatch(historyID: "100"))
        let mail = MailModel(store: store, syncer: ScriptedSyncer { throw GmailError.needsSignIn })
        #expect(mail.content == .empty)
        #expect(mail.syncNote == nil)

        await mail.refresh()
        #expect(mail.content == .empty)
        #expect(mail.syncNote == "Sign in again to get new mail.")
        try render(InboxView(mail: mail))
    }

    /// FR-34: with the network down, a real sync engine on a Gmail client that can't connect fails, and the cached
    /// inbox and its threads still open and read.
    @Test func cachedThreadsOpenAndReadWithTheNetworkDown() async throws {
        let store = try Cached.store()
        let client = GmailClient(
            tokens: FixedToken(), baseURL: FakeGmailServer.baseURL, session: FakeGmailServer.start(.offline))
        let mail = MailModel(store: store, syncer: SyncEngine(client: client, store: store))

        await mail.refresh()
        #expect(mail.syncNote == "Gmail can't be reached. Mail on this iPhone can still be read.")
        #expect(mail.content == .threads)
        #expect(mail.threads.map(\.id) == ["t-lunch", "t-garden"])
        try render(InboxView(mail: mail))

        let thread = openThread("t-lunch", in: store)
        #expect(thread.subject == "Lunch on Friday")
        #expect(thread.messages.map(\.id) == ["m1", "m2"])
        #expect(thread.messages.map { MessageContent($0).body } == [.plain("Are we still on for Friday?"), .html("<p>Count me <b>in</b>.</p>")])
        try render(ThreadView(model: thread))
        try render(MessageView(item: thread.messages[1], attachments: thread.attachments, opener: thread.opener))
    }

    @Test func networkReturnReplaysAnOfflineArchiveWhileServiceHandOffWaits() async throws {
        let service = TestMailService()
        let auth = AuthModel(
            setup: .configured(google: FakeGoogleSignInClient(), service: service),
            secrets: InMemorySecretStore(), onSignOut: {})
        await auth.start()
        await auth.signIn()
        #expect(auth.handOff == .owed)
        let accountID = try #require(auth.mailAccountID)
        let session = AppSession(auth: auth)

        let store = try MailStore.inMemory()
        let messageIDs = ["m-lunch-1", "m-lunch-2"]
        try store.apply(SyncBatch(messages: [
            Cached.message(messageIDs[0], thread: "t-lunch", minutes: 0, from: Cached.ada, subject: "Lunch on Friday"),
            Cached.message(messageIDs[1], thread: "t-lunch", minutes: 30, from: Cached.bruno, subject: "Re: Lunch on Friday")
        ], historyID: "2000"))
        let client = GmailClient(
            tokens: session, baseURL: FakeGmailServer.baseURL, session: FakeGmailServer.start(.offline))
        let clock = Mutex(Date(timeIntervalSince1970: 100))
        let engine = SyncEngine(client: client, store: store, accountID: { session.auth.mailAccountID },
                                archiveNow: { clock.withLock { $0 } })
        let cache = FakeAttachmentCache()
        let mail = MailModel(store: store, syncer: engine, attachments: cache)
        var update: NetworkMonitor.PathUpdate?
        let monitor = PillarApp.makeNetworkMonitor(session: session, mail: mail, watchPaths: {
            update = $0
            return {}
        })
        let emit = try #require(update)
        defer { withExtendedLifetime(monitor) {} }

        emit(false)
        try await engine.archive(threadID: "t-lunch", accountID: accountID)
        #expect(try store.pendingArchives(accountID: accountID).map(\.messageIDs) == [messageIDs])
        #expect(try store.inboxStates(threadIDs: ["t-lunch"]) == ["t-lunch": false])
        // Once the offline server receives the request, it owns the response even after we switch servers.
        let offlineDeadline = ContinuousClock.now + .seconds(5)
        while try store.pendingArchives(accountID: accountID).first?.retryAt == nil,
              ContinuousClock.now < offlineDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(FakeGmailServer.archiveAttemptCount == 1)
        let retryAt = try #require(store.pendingArchives(accountID: accountID).first?.retryAt)
        #expect(retryAt == clock.withLock { $0.addingTimeInterval(5) })
        clock.withLock { $0 = retryAt }

        FakeGmailServer.serve(.fixture)
        emit(true)

        // The assertions require completed replay and history while the hand-off remains suspended.
        // A deadline lets a regression fail and release the held service call.
        // `auth`'s own retry could make this post too: `SignInWiringTests` shows that the network's return makes one.
        // The mail tidies its attachment files last, so one tidying means its sync has ended.
        let reconnectDeadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < reconnectDeadline {
            if FakeGmailServer.archivesBeforeHistory != nil, await cache.cleanups == 1, await service.isHoldingAPost { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(await service.isHoldingAPost)
        #expect(auth.handOff == .sending)
        #expect(FakeGmailServer.archiveAttemptCount == 1)
        #expect(FakeGmailServer.archivesBeforeHistory == Set(messageIDs))
        let pending = Result { try store.pendingArchives(accountID: accountID) }
        await service.releasePost()
        #expect(try pending.get().isEmpty)
    }

    @Test func aThreadTheStoreLacksShowsNoMessages() throws {
        let thread = openThread("t-gone", in: try MailStore.inMemory())
        #expect(thread.messages.isEmpty)
        try render(ThreadView(model: thread))
    }

    @Test func viewsHaveStableAccessibilityIdentifiers() {
        // The UI tests find the views by these identifiers.
        #expect(InboxView.ID.row("t1") == "inbox-row-t1")
        #expect(InboxView.ID.empty == "inbox-empty")
        #expect(InboxView.ID.firstSync == "inbox-first-sync")
        #expect(InboxView.ID.failed == "inbox-failed")
        #expect(InboxView.ID.syncError == "inbox-sync-error")
        #expect(ThreadView.ID.view("t1") == "thread-t1")
        #expect(ThreadView.ID.body("m1") == "message-body-m1")
    }
}
