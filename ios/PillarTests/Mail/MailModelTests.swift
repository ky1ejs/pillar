import Foundation
import PillarAuth
import PillarAuthLive
import PillarStore
import PillarSync
import SwiftUI
import Synchronization
import Testing
@testable import Pillar

/// A syncer that records its calls and answers each one as the test says: at once, or when released.
final class ScriptedSyncer: MailSyncing {
    private let state = Mutex<(calls: Int, cancels: Int, held: [CheckedContinuation<Void, any Error>])>((0, 0, []))
    private let result: @Sendable () throws -> SyncEngine.Outcome
    private let holds: Bool

    init(holds: Bool = false, result: @escaping @Sendable () throws -> SyncEngine.Outcome = { .full }) {
        self.holds = holds
        self.result = result
    }

    var calls: Int { state.withLock { $0.calls } }
    var cancels: Int { state.withLock { $0.cancels } }

    func sync() async throws -> SyncEngine.Outcome {
        state.withLock { $0.calls += 1 }
        if holds {
            try await withCheckedThrowingContinuation { continuation in
                state.withLock { $0.held.append(continuation) }
            }
        }
        return try result()
    }

    func cancel() async {
        await cancelSync()
    }

    func cancelSync() async {
        let held = state.withLock { state in
            state.cancels += 1
            defer { state.held = [] }
            return state.held
        }
        for continuation in held { continuation.resume(throwing: CancellationError()) }
    }

    /// Lets every held sync go on to its result.
    func release() {
        let held = state.withLock { state in
            defer { state.held = [] }
            return state.held
        }
        for continuation in held { continuation.resume() }
    }

    var heldCount: Int { state.withLock { $0.held.count } }
}

/// A token for the fake Gmail, which ignores it.
struct FixedToken: AccessTokenProvider {
    func accessToken() async throws -> String { "fixture-token" }
}

private enum Cached {
    static let ada = EmailAddress(name: "Ada Fernsby", address: "ada@example.com")
    static let bruno = EmailAddress(name: "Bruno Quill", address: "bruno@example.com")
    static let me = EmailAddress(name: "Sam Tester", address: "sam@example.com")

    static func message(_ id: String, thread: String, minutes: Double, from: EmailAddress, subject: String,
                        labels: Set<String> = [Label.inboxID]) -> Message {
        Message(id: id, threadID: thread, internalDate: Date(timeIntervalSince1970: 1_797_000_000 + minutes * 60),
                labelIDs: labels, snippet: "Snippet of \(id)",
                headers: MessageHeaders(subject: subject, from: from, to: [me], cc: [ada]))
    }

    /// A store holding a synced inbox: a thread with a reply, and a single-message thread, all with bodies.
    static func store() throws -> MailStore {
        let store = try MailStore.inMemory()
        let plain = { (text: String) in [MessagePart(partID: "0", mimeType: "text/plain", text: text, size: text.utf8.count)] }
        let html = [MessagePart(partID: "1", mimeType: "text/html", text: "<p>Count me <b>in</b>.</p>", size: 26)]
        try store.apply(SyncBatch(
            messages: [
                message("m1", thread: "t-lunch", minutes: 0, from: ada, subject: "Lunch on Friday"),
                message("m2", thread: "t-lunch", minutes: 30, from: bruno, subject: "Re: Lunch on Friday",
                        labels: [Label.inboxID, Label.unreadID]),
                message("m3", thread: "t-garden", minutes: 10, from: ada, subject: "Garden club minutes"),
            ],
            bodyParts: ["m1": plain("Are we still on for Friday?"), "m2": html, "m3": plain("Bulbs arrive soon.")],
            historyID: "100"))
        return store
    }
}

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

    /// FR-24, FR-27: the fake-data mode's receipt has an attachment, stored by a sync as a part behind an attachment
    /// id, whose bytes `messages.attachments.get` serves.
    @Test func theFakeServerServesAFixtureAttachment() async throws {
        let client = GmailClient(
            tokens: FixedToken(), baseURL: FakeGmailServer.baseURL, session: FakeGmailServer.start(.fixture))
        let store = try MailStore.inMemory()
        try await SyncEngine(client: client, store: store).sync()

        let part = try #require(try store.bodyPart(messageID: "m-receipt-1", partID: "1"))
        #expect(part.attachmentID == "att-receipt-1" && part.filename == "receipt.txt" && part.text == nil)
        let bytes = try await client.attachment(messageID: "m-receipt-1", attachmentID: "att-receipt-1")
        #expect(String(decoding: bytes, as: UTF8.self) == "Made-up receipt\nOne lunch voucher: $18.00\n")
        await #expect(throws: GmailError.notFound) {
            try await client.attachment(messageID: "m-receipt-1", attachmentID: "att-other")
        }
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
        let thread = ThreadModel(threadID: "t-news", store: store, attachments: cache)
        let item = try #require(thread.messages.first)
        guard case .html(let html) = MessageText.body(item.bodyParts) else {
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

    /// A store file as migration v2 left it, after a sync of an empty inbox finished.
    private func emptySyncedV2StoreFile(in folder: URL) throws -> URL {
        let url = folder.appending(path: "Mail.sqlite")
        try MailStore.makeEmptySyncedV2Fixture(at: url)
        return url
    }

    /// A user whose inbox was empty and synced gets migration v3, which drops the history id. The first launch
    /// after the update still shows the empty inbox, not the first sync, before the sync v3 owes.
    @Test func aMigratedEmptySyncedStoreStillReadsAsEmpty() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let store = try MailStore(url: try emptySyncedV2StoreFile(in: folder))
        #expect(try store.historyID() == nil)
        let mail = MailModel(store: store, syncer: ScriptedSyncer())
        #expect(mail.threads.isEmpty)
        #expect(mail.hasCachedMail)
        #expect(mail.content == .empty)
    }

    /// FR-24: the fake-data mode's Gmail takes a reply through `messages.send`, keeps its raw bytes and serves it in
    /// its thread, so the next sync stores it there.
    @Test func theFakeServerTakesASentReplyIntoItsThread() async throws {
        let client = GmailClient(
            tokens: FixedToken(), baseURL: FakeGmailServer.baseURL, session: FakeGmailServer.start(.fixture))
        let store = try MailStore.inMemory()
        let engine = SyncEngine(client: client, store: store)
        try await engine.sync()
        try store.replaceSendAs([SendAsAddress(address: "sam@example.com", isPrimary: true, isDefault: true)])
        let reply = OutgoingMail(
            draftID: UUID(), from: EmailAddress(name: "Sam Tester", address: "sam@example.com"),
            to: [EmailAddress(name: "Ada Fernsby", address: "ada@example.com")], subject: "Re: Lunch on Friday",
            body: "See you at 12:15.", inReplyTo: "<m-lunch-2@mail.example.com>")

        let sent = try await MailSenders.gmail(client: client, store: store).send(reply, threadID: "t-lunch")
        try await engine.sync()

        #expect(sent == .sent(SentMail(messageID: "m-sent-1", threadID: "t-lunch", fromCheck: .matches)))
        #expect(FakeGmailServer.received.count == 1)
        #expect(try store.messageIDs(inThreads: ["t-lunch"]) == ["t-lunch": ["m-lunch-1", "m-lunch-2", "m-sent-1"]])
        #expect(try store.bodyPart(messageID: "m-sent-1", partID: "0")?.text == "See you at 12:15.")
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

    @Test func cachedThreadsStayShownWithNoSpinnerWhileASyncRuns() async throws {
        let syncer = ScriptedSyncer(holds: true)
        let mail = MailModel(store: try Cached.store(), syncer: syncer)
        let refresh = Task { await mail.refresh() }
        while syncer.heldCount == 0 { await Task.yield() }

        #expect(mail.isSyncing)
        #expect(mail.content == .threads)
        syncer.release()
        await refresh.value
        #expect(!mail.isSyncing)
    }

    @Test func anEmptyStoreShowsTheFirstSyncThenTheEmptyInbox() async throws {
        let syncer = ScriptedSyncer(holds: true)
        let mail = MailModel(store: try MailStore.inMemory(), syncer: syncer)
        #expect(mail.content == .firstSync)
        let refresh = Task { await mail.refresh() }
        while syncer.heldCount == 0 { await Task.yield() }
        #expect(mail.content == .firstSync)

        syncer.release()
        await refresh.value
        #expect(mail.content == .empty)
    }

    @Test func aFailedFirstSyncShowsTheError() async throws {
        let mail = MailModel(
            store: try MailStore.inMemory(), syncer: ScriptedSyncer { throw URLError(.notConnectedToInternet) })
        await mail.refresh()
        // No mail is on the phone, so the error doesn't say any can be read.
        let message = MailModel.message(for: URLError(.notConnectedToInternet), hasMailToRead: false)
        #expect(mail.content == .failed(message))
        #expect(!message.contains("can still be read"))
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

        let message = MailModel.message(for: AccessTokenError.refreshUnavailable, hasMailToRead: false)
        #expect(!mail.hasCachedMail)
        #expect(!mail.isSyncing)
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
        #expect(mail.syncNote == MailModel.message(for: GmailError.needsSignIn))
        try render(InboxView(mail: mail))
    }

    @Test func syncedThreadsAppearThroughTheObservation() async throws {
        let store = try MailStore.inMemory()
        let syncer = ScriptedSyncer {
            try store.apply(SyncBatch(
                messages: [Cached.message("m9", thread: "t9", minutes: 0, from: Cached.ada, subject: "Hello")],
                historyID: "5"))
            return .full
        }
        let mail = MailModel(store: store, syncer: syncer)
        await mail.refresh()
        // Immediate scheduling delivers on the main actor; let it run.
        while mail.threads.isEmpty { await Task.yield() }
        #expect(mail.threads.map(\.id) == ["t9"])
    }

    /// FR-34: with the network down, a real sync engine on a Gmail client that can't connect fails, and the cached
    /// inbox and its threads still open and read.
    @Test func cachedThreadsOpenAndReadWithTheNetworkDown() async throws {
        let store = try Cached.store()
        let client = GmailClient(
            tokens: FixedToken(), baseURL: FakeGmailServer.baseURL, session: FakeGmailServer.start(.offline))
        let mail = MailModel(store: store, syncer: SyncEngine(client: client, store: store))

        await mail.refresh()
        #expect(mail.syncError == MailModel.message(for: URLError(.notConnectedToInternet)))
        #expect(mail.content == .threads)
        #expect(mail.threads.map(\.id) == ["t-lunch", "t-garden"])
        try render(InboxView(mail: mail))

        let thread = ThreadModel(threadID: "t-lunch", store: store, attachments: FakeAttachmentCache())
        #expect(thread.subject == "Lunch on Friday")
        #expect(thread.messages.map(\.id) == ["m1", "m2"])
        #expect(thread.messages.map { MessageText.body($0.bodyParts) } == [.plain("Are we still on for Friday?"), .html("<p>Count me <b>in</b>.</p>")])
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
        let mail = MailModel(store: store, syncer: engine)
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
        let reconnectDeadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < reconnectDeadline {
            if FakeGmailServer.archivesBeforeHistory != nil, !mail.isSyncing, await service.isHoldingAPost { break }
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

    /// FR-20: a reply is one more message in its thread's view, not a row of its own.
    @Test func aReplyAppearsInsideItsThread() throws {
        let store = try Cached.store()
        let mail = MailModel(store: store, syncer: ScriptedSyncer())
        #expect(mail.threads.count == 2)
        let thread = ThreadModel(threadID: "t-lunch", store: store, attachments: FakeAttachmentCache())
        #expect(thread.messages.map(\.message.headers.from) == [Cached.ada, Cached.bruno])
        #expect(thread.messages[0].message.headers.to == [Cached.me])
        #expect(thread.messages[0].message.headers.cc == [Cached.ada])
    }

    @Test func eraseAllCancelsTheSyncAndEmptiesTheInbox() async throws {
        let syncer = ScriptedSyncer(holds: true)
        let mail = MailModel(store: try Cached.store(), syncer: syncer)
        let refresh = Task { await mail.refresh() }
        while syncer.heldCount == 0 { await Task.yield() }

        try await mail.eraseAll()
        await refresh.value
        while !mail.threads.isEmpty { await Task.yield() }
        #expect(syncer.cancels == 1)
        #expect(!mail.hasSynced)
        #expect(mail.syncError == nil)
        #expect(mail.content == .firstSync)
        #expect(try mail.store.historyID() == nil)
    }

    /// Decision 0053: each sync that succeeds drops the files of messages the store no longer holds, and sign-out
    /// removes every file right after the store is erased. A failed sync leaves the files alone.
    @Test func syncsAndSignOutTidyTheAttachmentFiles() async throws {
        let cache = FakeAttachmentCache()
        let mail = MailModel(store: try Cached.store(), syncer: ScriptedSyncer(), attachments: cache)
        await mail.refresh()
        #expect(await cache.cleanups == 1)
        #expect(await cache.signOutCleanups == 0)

        let failing = MailModel(
            store: try Cached.store(), syncer: ScriptedSyncer { throw URLError(.notConnectedToInternet) },
            attachments: cache)
        await failing.refresh()
        #expect(await cache.cleanups == 1)

        try await mail.eraseAll()
        #expect(await cache.signOutCleanups == 1)
        #expect(try mail.store.historyID() == nil)
    }

    /// A UI test's scenario switch starts the mail over as a launch would: the store emptied, no sync running.
    @Test func startingOverCancelsTheSyncAndEmptiesTheInboxAtOnce() async throws {
        let syncer = ScriptedSyncer(holds: true)
        let mail = MailModel(store: try Cached.store(), syncer: syncer)
        let refresh = Task { await mail.refresh() }
        while syncer.heldCount == 0 { await Task.yield() }

        await mail.startOver(keepingStore: false)
        // Before the store's observation passes the erase on.
        #expect(mail.threads.isEmpty)
        await refresh.value
        #expect(syncer.cancels == 1)
        #expect(!mail.hasSynced)
        #expect(mail.syncError == nil)
        #expect(mail.content == .firstSync)
        #expect(try mail.store.historyID() == nil)
    }

    /// As a relaunch with `--pillar-keep-store`: the cached inbox stays, and a failure before is forgotten.
    @Test func startingOverOnTheKeptStoreKeepsTheCachedInbox() async throws {
        let syncer = ScriptedSyncer(result: { throw URLError(.notConnectedToInternet) })
        let mail = MailModel(store: try Cached.store(), syncer: syncer)
        await mail.refresh()
        #expect(mail.syncError != nil)

        await mail.startOver(keepingStore: true)
        #expect(syncer.cancels == 1)
        #expect(mail.threads.count == 2)
        #expect(mail.hasSynced == ((try mail.store.historyID()) != nil))
        #expect(mail.syncError == nil)
        #expect(mail.content == .threads)
    }

    /// As a launch: a refusal Gmail kept up after Google said the scope was granted is forgotten, so the next
    /// scenario's inbox offers the access button again.
    @Test func startingOverForgetsARefusalGoogleSaidWasGranted() async throws {
        let refusal = SyncFailureTests.scopeMissing
        let syncer = ScriptedSyncer(result: { throw refusal })
        let mail = MailModel(store: try Cached.store(), syncer: syncer)
        await mail.refresh()
        await mail.grantGmailAccess(googleListedTheScope: true) { true }
        #expect(mail.gmailRefusesDespiteGrant)

        await mail.startOver(keepingStore: false)
        #expect(!mail.gmailRefusesDespiteGrant)
        #expect(mail.syncError == nil)
    }

    @Test func aThreadTheStoreLacksShowsNoMessages() throws {
        let thread = ThreadModel(threadID: "t-gone", store: try MailStore.inMemory(), attachments: FakeAttachmentCache())
        #expect(thread.messages.isEmpty)
        try render(ThreadView(model: thread))
    }

    @Test func syncErrorsReadAsWhatToDo() {
        let offline = MailModel.message(for: URLError(.notConnectedToInternet))
        #expect(MailModel.message(for: AccessTokenError.refreshUnavailable) == offline)
        #expect(MailModel.message(for: GmailError.needsSignIn).contains("Sign in"))
        #expect(MailModel.message(for: GmailError.http(status: 500)).contains("500"))
        #expect(Set([offline, MailModel.message(for: GmailError.invalidResponse)]).count == 2)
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
