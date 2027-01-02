import Foundation
import GRDB
import PillarAvatars
import PillarStore
import PillarSync
import Testing
@testable import MailFeature

/// The mail's model with no view. `ios/PillarTests/Mail/MailModelTests.swift` has the tests that show it in one.
@MainActor
@Suite(.timeLimit(.minutes(10)))
struct MailModelTests {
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

    @Test func cachedThreadsStayShownWithNoSpinnerWhileASyncRuns() async throws {
        let syncer = ScriptedSyncer(holds: true)
        let mail = MailModel(store: try Cached.store(), syncer: syncer)
        let refresh = Task { await mail.refresh() }
        try await waitForMail("the sync to start") { syncer.heldCount > 0 }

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
        try await waitForMail("the sync to start") { syncer.heldCount > 0 }
        #expect(mail.content == .firstSync)

        syncer.release()
        await refresh.value
        #expect(mail.content == .empty)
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
        try await waitForMail("the synced thread") { !mail.threads.isEmpty }
        #expect(mail.threads.map(\.id) == ["t9"])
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
        try await waitForMail("the sync to start") { syncer.heldCount > 0 }

        try await mail.eraseAll()
        await refresh.value
        try await waitForMail("the inbox to empty") { mail.threads.isEmpty }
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
        try await waitForMail("the sync to start") { syncer.heldCount > 0 }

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
        let refusal = GmailRefusals.scopeMissing
        let syncer = ScriptedSyncer(result: { throw refusal })
        let mail = MailModel(store: try Cached.store(), syncer: syncer)
        await mail.refresh()
        await mail.grantGmailAccess(googleListedTheScope: true) { true }
        #expect(mail.gmailRefusesDespiteGrant)

        await mail.startOver(keepingStore: false)
        #expect(!mail.gmailRefusesDespiteGrant)
        #expect(mail.syncError == nil)
    }

    @Test func syncErrorsReadAsWhatToDo() {
        let offline = MailModel.message(for: URLError(.notConnectedToInternet))
        // These tests run on the Mac. The iPhone app's have the iPhone's words.
        #expect(offline == "Gmail can't be reached. Mail on this Mac can still be read.")
        #expect(MailModel.message(for: AccessTokenError.refreshUnavailable) == offline)
        #expect(MailModel.message(for: GmailError.needsSignIn).contains("Sign in"))
        #expect(MailModel.message(for: GmailError.http(status: 500)).contains("500"))
        #expect(Set([offline, MailModel.message(for: GmailError.invalidResponse)]).count == 2)
    }

    /// FR-25, decision 0162: none of the account's remote images stay on disk, and the pages kept of its mails are dropped.
    @Test func eraseAllErasesTheRemoteImagesAndDropsTheKeptPages() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "RemoteImages-\(UUID())")
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = RemoteImageCache(folder: folder)
        let url = try #require(URL(string: "https://www.example.com/logo.png"))
        try await cache.store(FakeGmailServer.logo, mimeType: "image/png", at: url, generation: cache.generation)
        let mail = MailModel(
            store: try MailStore.inMemory(), syncer: ScriptedSyncer(), attachments: FakeAttachmentCache(),
            sender: FakeMailSender(), drafts: .temporary(), remoteImageCache: cache)
        var drops = 0
        mail.setKeptPagesHook { drops += 1 }

        try await mail.eraseAll()

        #expect(!FileManager.default.fileExists(atPath: folder.path))
        #expect(drops == 1)
    }

    /// Unsent mail at sign-out, as `ComposeOpenerTests` checks it in the app with compose itself: both hooks run while
    /// the store and the draft are still whole, and before the sync is stopped.
    @Test func eraseAllCallsComposesHooksBeforeItErasesAnything() async throws {
        let syncer = ScriptedSyncer()
        let mail = MailModel(store: try Cached.store(), syncer: syncer)
        mail.drafts.save(Draft(id: UUID(), to: "bruno@example.com"))
        var calls: [String] = []
        func called(_ hook: String) {
            calls.append(hook)
            #expect(syncer.cancels == 0, "\(hook)")
            #expect(mail.drafts.load(in: mail.store) != nil, "\(hook)")
            #expect((try? mail.store.historyID()) != nil, "\(hook)")
        }
        mail.setComposeHooks(close: { called("close") }, forgetLink: { called("forgetLink") })

        try await mail.eraseAll()

        #expect(calls == ["close", "forgetLink"])
        #expect(mail.drafts.load(in: mail.store) == nil)
        #expect(try mail.store.historyID() == nil)
    }

    /// A second compose on one mail would leave the first one's sheet open through a sign-out, so it stops a Debug build.
    @Test func settingComposesHooksTwiceStopsTheApp() async {
        await #expect(processExitsWith: .failure) {
            try await MainActor.run {
                let mail = MailModel(store: try MailStore.inMemory(), syncer: ScriptedSyncer())
                mail.setComposeHooks(close: {}, forgetLink: {})
                mail.setComposeHooks(close: {}, forgetLink: {})
            }
        }
    }

    /// With no list to tell a shared mailbox from a company, no domain counts as a company's.
    @Test func withNoListOfSharedMailboxesNoOpenedDomainIsRecorded() async throws {
        let store = try MailStore.inMemory()
        try store.apply(SyncBatch(messages: [Message(
            id: "news", threadID: "t-news", internalDate: .now, labelIDs: [Label.inboxID], snippet: "",
            headers: MessageHeaders(subject: "News", from: EmailAddress(address: "news@gazette.example.com")),
            dmarcVerdict: .pass)]))
        func opened(_ shared: SharedMailboxDomains?) async throws -> [String] {
            let thread = ThreadModel(
                threadID: "t-news", store: store, attachments: FakeAttachmentCache(), sharedMailboxes: shared)
            #expect(thread.verifiedMessageIDs == ["news"])
            await thread.recordOpenedDomains(of: thread.verifiedMessageIDs)
            return try await store.reader.read { try String.fetchAll($0, sql: "SELECT domain FROM openedDomain") }
        }
        #expect(try await opened(nil).isEmpty)
        #expect(try await opened(.bundled) == ["gazette.example.com"])
    }
}
