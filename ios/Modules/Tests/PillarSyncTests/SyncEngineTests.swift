import Foundation
import GRDB
import Synchronization
@testable import PillarStore
import Testing
@testable import PillarSync

@Suite(.timeLimit(.minutes(10)))
struct SyncEngineTests {
    /// A fake mailbox of five inbox threads (t1 has two messages, one with an HTML part) and one sent-only thread,
    /// and an engine on an empty store with pages of two, or `pageSize`.
    private func setUp(pageSize: Int = 2) -> (FakeGmail, MailStore, SyncEngine) {
        let gmail = FakeGmail()
        gmail.add("m1", thread: "t1", minutes: 1, subject: "Lunch on Friday", html: "<p>Text of m1</p>")
        gmail.add("m1b", thread: "t1", minutes: 2, from: FakeGmail.me, labels: ["SENT"])
        for index in 2...5 {
            gmail.add("m\(index)", thread: "t\(index)", minutes: index * 10, from: FakeGmail.bruno, subject: "Plan \(index)")
        }
        gmail.add("s1", thread: "sent", minutes: 3, from: FakeGmail.me, labels: ["SENT"])
        let store = try! MailStore.inMemory()
        return (gmail, store, SyncEngine(client: gmail.client(), store: store, pageSize: pageSize))
    }

    @Test func archivesLocallyAndDeliversBothWhileHistoryIsHeld() async throws {
        let (gmail, store, engine) = setUp()
        _ = try await engine.sync()
        let path = "messages/batchModify"
        let first = gmail.hold(path)
        gmail.addLabels([Label.inboxID], to: "m1")
        let history = gmail.hold("history")
        let sync = Task { try await engine.sync() }
        defer {
            history.open()
            first.open()
        }
        await history.arrived()

        try await engine.archive(threadID: "t1", accountID: "fixture")
        await first.arrived()
        try await engine.archive(threadID: "t1", accountID: "fixture")
        try await engine.archive(threadID: "t2", accountID: "fixture")

        #expect(try store.inboxStates(threadIDs: ["t1", "t2"]) == ["t1": false, "t2": false])
        #expect(try store.pendingArchives(accountID: "fixture").map(\.messageIDs) == [["m1"], ["m2"]])
        #expect(calls(gmail, path) == 1)

        first.open()
        try await wait(for: "both deliveries while history is held", toEnd: engine.waitForArchiveDelivery)

        #expect(calls(gmail, path) == 2)
        #expect(try store.pendingArchives(accountID: "fixture").isEmpty)
        #expect(try store.archivesAwaitingReconciliation().map(\.threadID) == ["t1", "t2"])
        history.open()
        _ = try await sync.value
        await engine.waitForArchiveDelivery()
        #expect(try store.archivesAwaitingReconciliation().isEmpty)
        #expect(try store.inboxStates(threadIDs: ["t1", "t2"]) == ["t1": false, "t2": false])
    }

    @Test func bulkActionsBatchOneThousandMessagesAndArchiveReachesSecondClient() async throws {
        let gmail = FakeGmail()
        let threadIDs = Set((0..<250).map { "bulk-\($0)" })
        let messageIDs = Set((0..<250).flatMap { thread in
            (0..<4).map { message in "bulk-\(thread)-\(message)" }
        })
        for thread in 0..<250 {
            for message in 0..<4 {
                gmail.add("bulk-\(thread)-\(message)", thread: "bulk-\(thread)", minutes: thread * 4 + message)
            }
        }
        let store = try MailStore.inMemory()
        let secondStore = try MailStore.inMemory()
        let first = SyncEngine(client: gmail.client(), store: store, fetchConcurrency: 12)
        let second = SyncEngine(client: gmail.client(), store: secondStore, fetchConcurrency: 12)
        try await first.sync()
        try await second.sync()
        #expect(try store.inboxThreadIDs() == threadIDs)
        #expect(try secondStore.inboxThreadIDs() == threadIDs)
        let path = "messages/batchModify"

        for add in [true, false] {
            gmail.clearCalls()
            try await first.bulkEdit(threadIDs: threadIDs, accountID: "fixture", edit: .label(id: "Label_1", add: add))
            await first.waitForArchiveDelivery()
            try expectBatch(gmail, ids: messageIDs, adding: add ? ["Label_1"] : [], removing: add ? [] : ["Label_1"])
        }

        gmail.clearCalls()
        let hold = gmail.hold(path)
        defer { hold.open() }
        try await first.bulkEdit(threadIDs: threadIDs, accountID: "fixture", edit: .archive)
        await hold.arrived()
        #expect(try store.inboxThreadIDs().isEmpty)
        #expect(try secondStore.inboxThreadIDs() == threadIDs)
        #expect(try store.pendingArchives(accountID: "fixture").count == 250)
        hold.open()
        await first.waitForArchiveDelivery()
        #expect(try secondStore.inboxThreadIDs() == threadIDs)
        let delivered = gmail.calls.count
        #expect(try await second.sync() == .incremental)
        #expect(try secondStore.inboxThreadIDs().isEmpty)
        // It catches up from the history alone, reading no thread: 3,000 changes, 100 a page.
        #expect(gmail.calls.dropFirst(delivered).map(\.path) == Array(repeating: "history", count: 30))
        try expectBatch(gmail, ids: messageIDs, adding: [], removing: [Label.inboxID])

        gmail.clearCalls()
        try await first.bulkEdit(threadIDs: threadIDs, accountID: "fixture", edit: .trash)
        await first.waitForArchiveDelivery()
        try expectBatch(gmail, ids: messageIDs, adding: [Label.trashID], removing: [Label.inboxID])
        #expect(!gmail.calls.contains { $0.path.hasSuffix("/trash") })
        #expect(try store.pendingArchives(accountID: "fixture").isEmpty)
    }

    /// Several conversations marked read, then unread, are one request each, and a sync keeps what it changed.
    @Test func bulkReadStateSendsOneBatchEachWay() async throws {
        let (gmail, store, engine) = setUp()
        try await engine.sync()
        // The account's own reply in t1 was never unread.
        for (edit, ids, unread) in [
            (BulkMailboxEdit.markRead(messageIDs: ["m1", "m1b", "m2"]), ["m1", "m2"], false), (.markUnread, ["m1", "m1b", "m2"], true),
        ] as [(BulkMailboxEdit, Set<String>, Bool)] {
            gmail.clearCalls()
            try await engine.bulkEdit(threadIDs: ["t1", "t2"], accountID: "fixture", edit: edit)
            await engine.waitForArchiveDelivery()
            try expectBatch(
                gmail, ids: ids, adding: unread ? [Label.unreadID] : [], removing: unread ? [] : [Label.unreadID])
            try await engine.sync()
            #expect(try store.threadRows(ids: ["t1", "t2"]).map(\.isUnread) == [unread, unread])
            #expect(try store.pendingArchives(accountID: "fixture").isEmpty)
        }
    }

    @Test func bulkArchiveDeliversReadyThreadsWithoutWaitingForAParkedPredecessor() async throws {
        let (gmail, store, engine) = setUp()
        try await engine.sync()
        let path = "messages/batchModify"
        gmail.fail(path, with: [400])
        try await engine.setLabel(threadID: "t1", accountID: "fixture", labelID: "Label_1", add: true)
        await engine.waitForArchiveDelivery()
        #expect(try store.pendingArchives(accountID: "fixture").map(\.isParked) == [true])

        gmail.clearCalls()
        try await engine.bulkEdit(threadIDs: ["t1", "t2"], accountID: "fixture", edit: .archive)
        await engine.waitForArchiveDelivery()

        try expectBatch(gmail, ids: ["m2"], adding: [], removing: [Label.inboxID])
        #expect(gmail.labels(inThread: "t1")["m1"]?.contains(Label.inboxID) == true)
        #expect(gmail.labels(inThread: "t2")["m2"]?.contains(Label.inboxID) == false)
        #expect(try store.pendingArchives(accountID: "fixture").map(\.threadID) == ["t1", "t1"])
    }

    @Test(arguments: [false, true])
    func bulkTrashRetriesSurvivorsWhenATargetVanishes(newerReply: Bool) async throws {
        let (gmail, store, engine) = setUp()
        try await engine.sync()
        if newerReply { gmail.add("new-reply", thread: "t1", minutes: 60) }
        let path = "messages/batchModify"
        gmail.fail(path, with: [404])
        gmail.onCall(path) { gmail.delete("m1") }

        try await engine.bulkEdit(threadIDs: ["t1"], accountID: "fixture", edit: .trash)
        await engine.waitForArchiveDelivery()

        #expect(calls(gmail, path) == 2)
        #expect(try store.pendingArchives(accountID: "fixture").isEmpty)
        let labels = gmail.labels(inThread: "t1")
        #expect(labels["m1"] == nil)
        #expect(labels["m1b"]?.contains(Label.trashID) == !newerReply)
        if newerReply { #expect(labels["new-reply"] == [Label.inboxID, Label.unreadID]) }
    }

    @Test func bulkTrashSendsOneBatchPerCompatibleLabelChangeWhenAReplyArrives() async throws {
        let (gmail, store, engine) = setUp()
        try await engine.sync()
        gmail.add("new-reply", thread: "t1", minutes: 60)
        gmail.clearCalls()

        try await engine.bulkEdit(threadIDs: ["t1", "t2"], accountID: "fixture", edit: .trash)
        await engine.waitForArchiveDelivery()

        let batches = gmail.calls.filter { $0.path == "messages/batchModify" }
        try #require(batches.count == 2)
        try expectBatch(batches[0], ids: ["m2"], adding: [Label.trashID], removing: [Label.inboxID])
        try expectBatch(batches[1], ids: ["m1", "m1b"], adding: [], removing: [Label.inboxID])
        #expect(!gmail.calls.contains { $0.path.hasSuffix("/trash") })
        #expect(gmail.labels(inThread: "t1")["new-reply"] == [Label.inboxID, Label.unreadID])
        #expect(try store.pendingArchives(accountID: "fixture").isEmpty)
    }

    @Test func bulkTrashReplayPreservesNewerRepliesAndSettlesOnlySuccessfulReceipts() async throws {
        let (gmail, store, _) = setUp()
        let clock = Mutex(Date(timeIntervalSince1970: 100))
        let engine = SyncEngine(client: gmail.client(), store: store, accountID: { "fixture" },
                                archiveNow: { clock.withLock { $0 } })
        try await engine.sync()
        gmail.goOffline()
        try await engine.bulkEdit(threadIDs: ["t1", "t2"], accountID: "fixture", edit: .trash)
        await engine.waitForArchiveDelivery()
        #expect(try store.inboxStates(threadIDs: ["t1", "t2"]) == ["t1": false, "t2": false])
        #expect(try store.pendingArchives(accountID: "fixture").count == 2)

        gmail.add("new-reply", thread: "t1", minutes: 60)
        gmail.goOnline()
        gmail.clearCalls()
        let firstBatch = gmail.hold("messages/batchModify")
        defer { firstBatch.open() }
        // Last: from here on the engine's own 5 s timer can start the replay, before the sync does.
        clock.withLock { $0.addTimeInterval(5) }
        let replay = Task { try await engine.sync() }
        await firstBatch.arrived()
        gmail.fail("messages/batchModify", with: Array(repeating: 503, count: 5))
        firstBatch.open()
        _ = try await replay.value
        let pending = try store.pendingArchives(accountID: "fixture")
        #expect(pending.map(\.threadID) == ["t1"])
        #expect(pending.first?.attempts == 2)
        #expect(pending.first?.retryAt == clock.withLock { $0.addingTimeInterval(10) })
        #expect(gmail.labels(inThread: "t2")["m2"]?.contains(Label.trashID) == true)

        gmail.clearCalls()
        clock.withLock { $0.addTimeInterval(10) }
        try await engine.sync()
        try expectBatch(gmail, ids: ["m1", "m1b"], adding: [], removing: [Label.inboxID])
        #expect(gmail.labels(inThread: "t1")["new-reply"] == [Label.inboxID, Label.unreadID])
        #expect(gmail.labels(inThread: "t1")["m1"]?.contains(Label.trashID) == false)
        #expect(try store.pendingArchives(accountID: "fixture").isEmpty)
    }

    @Test func replayKeepsSeparateBulkActionsInQueueOrder() async throws {
        let (gmail, store, _) = setUp()
        let clock = Mutex(Date(timeIntervalSince1970: 100))
        let engine = SyncEngine(client: gmail.client(), store: store, accountID: { "fixture" },
                                archiveNow: { clock.withLock { $0 } })
        try await engine.sync()
        gmail.goOffline()
        try await engine.bulkEdit(threadIDs: ["t1", "t2"], accountID: "fixture", edit: .archive)
        try await engine.bulkEdit(threadIDs: ["t3", "t4"], accountID: "fixture", edit: .archive)
        await engine.waitForArchiveDelivery()
        gmail.goOnline()
        gmail.clearCalls()
        // Last: from here on the engine's own 5 s timer can start the replay, before the sync does.
        clock.withLock { $0.addTimeInterval(5) }

        try await engine.sync()
        let batches = try gmail.calls.filter { $0.path == "messages/batchModify" }.map { call -> Set<String> in
            let data = try #require(call.body)
            let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            return Set(try #require(body["ids"] as? [String]))
        }
        #expect(batches == [["m1", "m2"], ["m3", "m4"]])
    }

    private func expectBatch(_ gmail: FakeGmail, ids: Set<String>, adding: [String], removing: [String]) throws {
        let calls = gmail.calls.filter { $0.path == "messages/batchModify" }
        try #require(calls.count == 1)
        try expectBatch(calls[0], ids: ids, adding: adding, removing: removing)
    }

    private func expectBatch(_ call: FakeGmail.Call, ids: Set<String>, adding: [String], removing: [String]) throws {
        #expect(call.method == "POST")
        let data = try #require(call.body)
        let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let sent = try #require(body["ids"] as? [String])
        #expect(sent.count == ids.count)
        #expect(Set(sent) == ids)
        #expect(body["addLabelIds"] as? [String] == adding)
        #expect(body["removeLabelIds"] as? [String] == removing)
    }

    @Test func moveBackToInboxDuringFullSyncSurvivesArchiveAcknowledgement() async throws {
        let (gmail, store, engine) = setUp()
        _ = try await engine.sync()
        gmail.addLabels([Label.unreadID], to: "m2")
        gmail.expireHistory()
        let profile = gmail.hold("profile")
        let sync = Task { try await engine.sync() }
        defer { profile.open() }
        await profile.arrived()

        try await engine.archive(threadID: "t1", accountID: "fixture")
        await engine.waitForArchiveDelivery()
        #expect(gmail.labels(inThread: "t1")["m1"]?.contains(Label.inboxID) == false)
        gmail.addLabels([Label.inboxID], to: "m1")
        profile.open()

        #expect(try await sync.value == .full)
        await engine.waitForArchiveDelivery()
        #expect(try store.historyID() == String(gmail.historyID))
        #expect(try store.pendingArchives(accountID: "fixture").isEmpty)
        #expect(try store.archivesAwaitingReconciliation().isEmpty)
        #expect(try store.inboxStates(threadIDs: ["t1"]) == ["t1": true])
    }

    @Test func aFailedImmediateArchiveLeavesAnotherThreadsAttemptRunning() async throws {
        let (gmail, store, engine) = setUp()
        try await engine.sync()
        let path = "messages/batchModify"
        let first = gmail.hold(path)
        defer { first.open() }

        try await engine.archive(threadID: "t1", accountID: "fixture")
        await first.arrived()
        try await engine.archive(threadID: "t2", accountID: "fixture")
        try await engine.archive(threadID: "t3", accountID: "fixture")
        gmail.fail(path, with: [400])
        first.open()
        await engine.waitForArchiveDelivery()

        #expect(calls(gmail, path) == 3)
        #expect(try store.pendingArchives(accountID: "fixture").map(\.threadID) == ["t2"])
        #expect(gmail.labels(inThread: "t3")["m3"]?.contains(Label.inboxID) == false)
    }

    @Test func slowFailedArchiveVerificationDoesNotBlockSyncOrOtherAcknowledgements() async throws {
        let (gmail, store, engine) = setUp()
        try await engine.sync()
        let history = gmail.hold("history")
        let verification = gmail.hold("threads/t1")
        gmail.fail("threads/t1", with: [400])
        let sync = Task { try await engine.sync() }
        defer {
            history.open()
            verification.open()
        }
        await history.arrived()
        try await engine.archive(threadID: "t1", accountID: "fixture")
        try await engine.archive(threadID: "t2", accountID: "fixture")
        await engine.waitForArchiveDelivery()
        gmail.addLabels([Label.inboxID], to: "m2")
        history.open()
        await verification.arrived()

        try await wait(for: "the sync to end while an archive's verification is held") { _ = await sync.result }
        #expect(try store.pendingArchives(accountID: "fixture").isEmpty)
        verification.open()
        _ = try await sync.value
        await engine.waitForArchiveDelivery()
        #expect(try store.inboxStates(threadIDs: ["t1", "t2"]) == ["t1": false, "t2": true])
        #expect(try store.archivesAwaitingReconciliation().map(\.threadID) == ["t1"])

        // A new engine can verify the accepted archive without ever sending the mutation again.
        let restarted = SyncEngine(client: gmail.client(), store: store)
        try await restarted.sync()
        await restarted.waitForArchiveDelivery()
        #expect(try store.archivesAwaitingReconciliation().isEmpty)
        #expect(try store.historyID() == String(gmail.historyID))
        #expect(calls(gmail, "messages/batchModify") == 2)
    }

    @Test func cancellingSyncLeavesBothArchiveDeliveriesRunning() async throws {
        let (gmail, store, engine) = setUp()
        try await engine.sync()
        let first = gmail.hold("messages/batchModify")
        let history = gmail.hold("history")
        defer {
            first.open()
            history.open()
        }

        let sync = Task { try await engine.sync() }
        await history.arrived()
        try await engine.archive(threadID: "t1", accountID: "fixture")
        await first.arrived()
        try await engine.archive(threadID: "t2", accountID: "fixture")

        await engine.cancelSync()
        history.open()
        await #expect(throws: CancellationError.self) { try await sync.value }
        first.open()
        await engine.waitForArchiveDelivery()

        #expect(calls(gmail, "messages/batchModify") == 2)
        #expect(try store.pendingArchives(accountID: "fixture").isEmpty)
    }

    @Test func accountCancellationDoesNotStartArchiveVerification() async throws {
        let (gmail, store, engine) = setUp()
        try await engine.sync()
        let history = gmail.hold("history")
        let sync = Task { try await engine.sync() }
        defer { history.open() }
        await history.arrived()
        try await engine.archive(threadID: "t1", accountID: "fixture")
        await engine.waitForArchiveDelivery()
        #expect(try store.archivesAwaitingReconciliation().map(\.threadID) == ["t1"])
        let reads = calls(gmail, "threads/t1")
        await engine.cancel()
        await #expect(throws: CancellationError.self) { try await sync.value }
        await engine.waitForArchiveDelivery()
        #expect(calls(gmail, "threads/t1") == reads)
    }

    @Test func anOfflineArchiveStaysQueuedAndADownstreamWriteKeepsItOutOfTheInbox() async throws {
        let (gmail, store, engine) = setUp()
        _ = try await engine.sync()
        let path = "messages/batchModify"
        gmail.dropAnswer(path)

        try await engine.archive(threadID: "t1", accountID: "fixture")
        await engine.waitForArchiveDelivery()
        #expect(calls(gmail, path) == 1)
        #expect(try store.pendingArchives(accountID: "fixture").map(\.messageIDs) == [["m1"]])

        // A refresh can still return INBOX while delivery is pending. Its new message stays in the inbox.
        gmail.addLabels([Label.inboxID], to: "m1")
        gmail.add("m-new", thread: "t1", minutes: 12)
        try await ThreadFetcher(client: gmail.client(), store: store).fetch(threadID: "t1")
        let shown = try await store.reader.read { db in try MailStore.fetchThreadMessages("t1", db) }
        #expect(shown.filter { $0.labelIDs.contains(Label.inboxID) }.map(\.id) == ["m-new"])
    }

    @Test func reopenedQueueReplaysOnlyTheActiveAccountBeforeOverlappingHistoryPasses() async throws {
        try await atUserInitiatedPriority {
            let gmail = FakeGmail()
            for index in 1...3 {
                gmail.add("m\(index)", thread: "t\(index)", minutes: index)
            }
            let folder = try temporaryFolder()
            defer { try? FileManager.default.removeItem(at: folder) }
            let database = folder.appending(path: "mail.sqlite")
            let path = "messages/batchModify"
            let clock = Mutex(Date(timeIntervalSince1970: 100))
            let now: @Sendable () -> Date = { clock.withLock { $0 } }
            do {
                let store = try MailStore(url: database)
                let engine = SyncEngine(client: gmail.client(), store: store, accountID: { "fixture" }, archiveNow: now)
                try await engine.sync()
                gmail.goOffline()
                try await engine.archive(threadID: "t1", accountID: "fixture")
                try await engine.archive(threadID: "t2", accountID: "fixture")
                try store.archive(threadID: "t3", accountID: "other")
                await engine.waitForArchiveDelivery()
                await #expect(throws: URLError.self) { try await engine.sync() }
                #expect(try store.pendingArchives(accountID: "fixture").map(\.messageIDs) == [["m1"], ["m2"]])
                await engine.cancel()
                await engine.waitForRedecode()
                // Close the original connections even if a cancelled engine task still retains the store.
                let pool = try #require(store.reader as? DatabasePool)
                try pool.close()
            }

            gmail.goOnline()
            clock.withLock { $0.addTimeInterval(5) }
            let store = try MailStore(url: database)
            let resumed = try store.pendingArchives(accountID: "fixture")
            try #require(resumed.count == 2)
            try #require(resumed.allSatisfy { $0.retryAt.map { $0 <= now() } == true })
            let engine = SyncEngine(client: gmail.client(), store: store, accountID: { "fixture" }, archiveNow: now)
            let held = gmail.hold(path)
            defer { held.open() }
            let historyBefore = calls(gmail, "history")
            let first = Task { try await engine.sync() }
            await held.arrived()
            let waiting = AsyncStream<Int>.makeStream()
            await engine.setObservers(callerWaiting: { waiting.continuation.yield($0) })
            let second = Task { try await engine.sync() }
            var waiterCounts = waiting.stream.makeAsyncIterator()
            #expect(await waiterCounts.next() == 2)
            #expect(calls(gmail, path) == 1)
            #expect(calls(gmail, "history") == historyBefore)
            #expect(try store.pendingArchives(accountID: "fixture").count == 2)
            held.open()

            #expect(try await first.value == .incremental)
            #expect(try await second.value == .incremental)
            await engine.waitForArchiveDelivery()
            #expect(calls(gmail, path) == 1)
            #expect(calls(gmail, "history") == historyBefore + 2)
            #expect(try store.pendingArchives(accountID: "fixture").isEmpty)
            #expect(try store.archivesAwaitingReconciliation().isEmpty)
            #expect(try store.pendingArchives(accountID: "other").map(\.messageIDs) == [["m3"]])
            #expect(gmail.labels(inThread: "t3")["m3"]?.contains(Label.inboxID) == true)
            #expect(try store.inboxStates(threadIDs: ["t1", "t2"]) == ["t1": false, "t2": false])
        }
    }

    @Test @MainActor func aSyncWithAnUnresolvedAccountWaitsForAReplayPass() async throws {
        let (gmail, store, initialEngine) = setUp()
        try await initialEngine.sync()
        try store.archive(threadID: "t1", accountID: "fixture")
        let historyBefore = calls(gmail, "history")
        var account: String?
        let engine = SyncEngine(client: gmail.client(), store: store, accountID: {
            // Simulate recovery after the replay lookup captured nil but before Gmail asks for a token.
            defer { account = "fixture" }
            return account
        })

        await #expect(throws: AccessTokenError.refreshUnavailable) { try await engine.sync() }
        #expect(calls(gmail, "history") == historyBefore)
        #expect(try store.pendingArchives(accountID: "fixture").count == 1)

        #expect(try await engine.sync() == .incremental)
        let requests = gmail.calls.filter { $0.path == "messages/batchModify" || $0.path == "history" }
        #expect(requests.suffix(2).map(\.path) == ["messages/batchModify", "history"])
        #expect(try store.pendingArchives(accountID: "fixture").isEmpty)
    }

    @Test func reconnectRetriesAnUnconfirmedArchiveBeforeLaterIntentOnTheSameThread() async throws {
        let (gmail, store, _) = setUp()
        let clock = Mutex(Date(timeIntervalSince1970: 100))
        let engine = SyncEngine(client: gmail.client(), store: store, accountID: { "fixture" },
                                archiveNow: { clock.withLock { $0 } })
        try await engine.sync()
        let path = "messages/batchModify"
        gmail.dropAnswer(path)
        try await engine.archive(threadID: "t1", accountID: "fixture")
        await engine.waitForArchiveDelivery()
        #expect(try store.pendingArchives(accountID: "fixture").count == 1)
        #expect(try store.archivesAwaitingReconciliation().isEmpty)

        gmail.add("m-new", thread: "t1", minutes: 12)
        try await ThreadFetcher(client: gmail.client(), store: store).fetch(threadID: "t1")
        try await engine.archive(threadID: "t1", accountID: "fixture")
        await engine.waitForArchiveDelivery()
        #expect(calls(gmail, path) == 1)
        #expect(try store.pendingArchives(accountID: "fixture").map(\.messageIDs) == [["m1"], ["m-new"]])

        let history = gmail.hold("history")
        defer { history.open() }
        clock.withLock { $0.addTimeInterval(5) }
        let reconnect = Task { try await engine.sync() }
        await history.arrived()
        #expect(calls(gmail, path) == 2)
        let mutation = try #require(gmail.calls.last { $0.path == path })
        let payload = try #require(mutation.body)
        let request = try #require(try JSONSerialization.jsonObject(with: payload) as? [String: [String]])
        #expect(request["ids"] == ["m1", "m-new"])
        #expect(try store.pendingArchives(accountID: "fixture").isEmpty)
        history.open()
        #expect(try await reconnect.value == .incremental)
        await engine.waitForArchiveDelivery()
        #expect(try store.archivesAwaitingReconciliation().isEmpty)
    }

    /// Decision 0164: a thread read offline is read on the phone at once and in Gmail after the next replay, and a
    /// reply that came meanwhile stays unread.
    @Test func aThreadReadOfflineIsMarkedReadInGmailOnceBackOnline() async throws {
        let (gmail, store, _) = setUp()
        let clock = Mutex(Date(timeIntervalSince1970: 100))
        let engine = SyncEngine(client: gmail.client(), store: store, accountID: { "fixture" },
                                archiveNow: { clock.withLock { $0 } })
        try await engine.sync()
        gmail.clearCalls()
        gmail.goOffline()
        try await engine.markRead(threadID: "t1", accountID: "fixture", messageIDs: ["m1", "m1b"])
        await engine.waitForArchiveDelivery()
        #expect(try store.threadRows(ids: ["t1"]).first?.isUnread == false)
        #expect(try store.pendingArchives(accountID: "fixture").map(\.messageIDs) == [["m1"]])

        gmail.add("m-new", thread: "t1", minutes: 30)
        gmail.goOnline()
        gmail.clearCalls()
        clock.withLock { $0.addTimeInterval(5) }
        try await engine.sync()
        await engine.waitForArchiveDelivery()

        try expectBatch(gmail, ids: ["m1"], adding: [], removing: [Label.unreadID])
        #expect(gmail.labels(inThread: "t1")["m1"] == [Label.inboxID])
        #expect(gmail.labels(inThread: "t1")["m-new"]?.contains(Label.unreadID) == true)
        #expect(try store.threadRows(ids: ["t1"]).first?.isUnread == true)
        #expect(try store.pendingArchives(accountID: "fixture").isEmpty)
    }

    /// A message deleted before the mark reaches Gmail (404) doesn't stop the others in its thread from being marked,
    /// and nothing stays queued to hold up the thread's next edit.
    @Test func aDeletedMessageDoesNotStopTheReadMark() async throws {
        let (gmail, store, _) = setUp()
        let engine = SyncEngine(client: gmail.client(), store: store, accountID: { "fixture" })
        gmail.add("m1c", thread: "t1", minutes: 3, labels: [Label.inboxID, Label.unreadID])
        try await engine.sync()
        gmail.fail("messages/batchModify", with: [404])
        gmail.onCall("messages/batchModify") { gmail.delete("m1") }

        try await engine.markRead(threadID: "t1", accountID: "fixture", messageIDs: ["m1", "m1c"])
        await engine.waitForArchiveDelivery()

        #expect(gmail.labels(inThread: "t1")["m1c"] == [Label.inboxID])
        #expect(try store.pendingArchives(accountID: "fixture").isEmpty)
    }

    @Test func unclaimedInverseLabelEditsCancelBeforeSync() async throws {
        let (gmail, store, _) = setUp()
        let engine = SyncEngine(client: gmail.client(), store: store, accountID: { "fixture" })
        gmail.createLabel("Label_1", name: "Follow Up")
        try await engine.sync()
        let firstID = try store.setLabel(threadID: "t1", accountID: "fixture", labelID: "Label_1", add: true)
        #expect(firstID != nil)
        #expect(try store.setLabel(threadID: "t1", accountID: "fixture", labelID: "Label_1", add: false) == nil)
        #expect(try store.pendingArchives(accountID: "fixture").isEmpty)

        try await engine.sync()
        #expect(calls(gmail, "messages/batchModify") == 0)
    }

    @Test(arguments: [400, 404])
    func deletedLabelReplaySettlesTheEditAndContinuesSync(status: Int) async throws {
        let (gmail, store, _) = setUp()
        let engine = SyncEngine(client: gmail.client(), store: store, accountID: { "fixture" })
        gmail.createLabel("Label_1", name: "Deleted")
        gmail.createLabel("Label_2", name: "Kept")
        try await engine.sync()
        _ = try store.setLabel(threadID: "t1", accountID: "fixture", labelID: "Label_1", add: true)
        _ = try store.setLabel(threadID: "t2", accountID: "fixture", labelID: "Label_2", add: true)
        gmail.fail("messages/batchModify", with: [400])
        #expect(try await engine.sync() == .incremental)
        let pending = try store.pendingArchives(accountID: "fixture")
        #expect(pending.map(\.threadID) == ["t1"])
        #expect(pending.first?.isParked == true)

        gmail.deleteLabel("Label_1")
        gmail.fail("messages/batchModify", with: [status])
        gmail.add("m-new", thread: "t3", minutes: 30)
        try store.retryParkedArchives(accountID: "fixture")

        #expect(try await engine.sync() == .incremental)
        await engine.waitForArchiveDelivery()
        #expect(calls(gmail, "messages/batchModify") == 3)
        #expect(try store.pendingArchives(accountID: "fixture").isEmpty)
        #expect(try store.archivesAwaitingReconciliation().isEmpty)
        let labels = try await MailStore.userLabelCatalog.values(in: store.reader).first { _ in true }
        #expect(labels?.map(\.id) == ["Label_2"])
        let remote = try await gmail.client().thread(id: "t2")
        #expect(remote.messages?.first?.labelIds?.contains("Label_2") == true)
        let messages = try await store.reader.read { db in try MailStore.fetchThreadMessages("t3", db) }
        #expect(messages.contains { $0.id == "m-new" })
    }

    @Test func latestLabelIntentSurvivesAnEarlierRequestWithLostResponse() async throws {
        let (gmail, store, _) = setUp()
        let clock = Mutex(Date(timeIntervalSince1970: 100))
        let engine = SyncEngine(client: gmail.client(), store: store, accountID: { "fixture" },
                                archiveNow: { clock.withLock { $0 } })
        gmail.createLabel("Label_1", name: "Follow Up")
        try await engine.sync()
        gmail.dropAnswer("messages/batchModify")
        try await engine.setLabel(threadID: "t1", accountID: "fixture", labelID: "Label_1", add: true)
        await engine.waitForArchiveDelivery()
        try await engine.setLabel(threadID: "t1", accountID: "fixture", labelID: "Label_1", add: false)
        try await ThreadFetcher(client: gmail.client(), store: store).fetch(threadID: "t1")
        let shown = try await store.reader.read { db in try MailStore.fetchThreadMessages("t1", db) }
        #expect(shown.allSatisfy { !$0.labelIDs.contains("Label_1") })
        #expect(try store.pendingArchives(accountID: "fixture").map(\.addsLabel) == [true, false])

        clock.withLock { $0.addTimeInterval(5) }
        try await engine.sync()
        await engine.waitForArchiveDelivery()
        let remote = try await gmail.client().thread(id: "t1")
        #expect(remote.messages?.allSatisfy { $0.labelIds?.contains("Label_1") != true } == true)
        #expect(try store.pendingArchives(accountID: "fixture").isEmpty)
    }

    @Test func replayArchivesOldTrashTargetsWhenANewerReplyExists() async throws {
        let (gmail, store, _) = setUp()
        let clock = Mutex(Date(timeIntervalSince1970: 100))
        let engine = SyncEngine(client: gmail.client(), store: store, accountID: { "fixture" },
                                archiveNow: { clock.withLock { $0 } })
        try await engine.sync()
        gmail.goOffline()
        try await engine.trash(threadID: "t1", accountID: "fixture")
        await engine.waitForArchiveDelivery()
        #expect(try store.inboxStates(threadIDs: ["t1"]) == ["t1": false])
        #expect(try store.pendingArchives(accountID: "fixture").first?.messageIDs == ["m1", "m1b"])

        gmail.add("m-new", thread: "t1", minutes: 30)
        gmail.goOnline()
        clock.withLock { $0.addTimeInterval(5) }
        try await engine.sync()
        await engine.waitForArchiveDelivery()
        let shown = try await store.reader.read { db in try MailStore.fetchThreadMessages("t1", db) }
        #expect(shown.map(\.id) == ["m1", "m1b", "m-new"])
        #expect(shown.filter { $0.labelIDs.contains(Label.inboxID) }.map(\.id) == ["m-new"])
        #expect(gmail.calls.filter { $0.method == "POST" }.map(\.path) == ["messages/batchModify"])
        #expect(try store.pendingArchives(accountID: "fixture").isEmpty)
    }

    @Test func trashFromAnInboxSnapshotKeepsAReplyAlreadyInTheStore() async throws {
        let (gmail, store, _) = setUp()
        let engine = SyncEngine(client: gmail.client(), store: store, accountID: { "fixture" })
        try await engine.sync()
        let displayed = try #require(try store.threadRows(ids: ["t1"]).first)
        #expect(displayed.visibleMessageIDs == ["m1", "m1b"])

        gmail.add("m-new", thread: "t1", minutes: 30)
        try await engine.sync()
        #expect(try store.threadRows(ids: ["t1"]).first?.visibleMessageIDs == ["m1", "m1b", "m-new"])
        let delivery = gmail.hold("threads/t1")
        defer { delivery.open() }

        try await engine.trash(threadID: displayed.id, accountID: "fixture", visibleMessageIDs: displayed.visibleMessageIDs)
        await delivery.arrived()
        #expect(try store.pendingArchives(accountID: "fixture").first?.messageIDs == ["m1", "m1b"])
        #expect(try store.threadRows(ids: ["t1"]).first?.visibleMessageIDs == ["m-new"])
        #expect(try store.inboxStates(threadIDs: ["t1"]) == ["t1": true])

        delivery.open()
        await engine.waitForArchiveDelivery()
        let remote = try await gmail.client().thread(id: "t1")
        let reply = try #require(remote.messages?.first { $0.id == "m-new" })
        #expect(reply.labelIds?.contains(Label.inboxID) == true)
        #expect(reply.labelIds?.contains(Label.trashID) != true)
        #expect(gmail.calls.filter { $0.method == "POST" }.map(\.path) == ["messages/batchModify"])
        #expect(try store.pendingArchives(accountID: "fixture").isEmpty)
    }

    @Test func replayTrashesOriginalTargetsWhenAnOlderMessageWasRestored() async throws {
        let (gmail, store, _) = setUp()
        let clock = Mutex(Date(timeIntervalSince1970: 100))
        let engine = SyncEngine(client: gmail.client(), store: store, accountID: { "fixture" },
                                archiveNow: { clock.withLock { $0 } })
        gmail.add("m-old", thread: "t1", minutes: 0, labels: [Label.trashID])
        try await engine.sync()
        #expect(try store.messageIDs(inThreads: ["t1"])["t1"] == ["m-old", "m1", "m1b"])
        gmail.goOffline()
        try await engine.trash(threadID: "t1", accountID: "fixture")
        await engine.waitForArchiveDelivery()
        let queued = try #require(try store.pendingArchives(accountID: "fixture").first)
        #expect(queued.messageIDs == ["m1", "m1b"])
        #expect(queued.trashSnapshotDate != nil)

        gmail.removeLabels([Label.trashID], from: "m-old")
        gmail.goOnline()
        clock.withLock { $0.addTimeInterval(5) }
        try await engine.sync()
        await engine.waitForArchiveDelivery()

        #expect(gmail.calls.filter { $0.method == "POST" }.map(\.path) == [
            "messages/m1/trash", "messages/m1b/trash",
        ])
        let shown = try await store.reader.read { db in try MailStore.fetchThreadMessages("t1", db) }
        #expect(shown.map(\.id) == ["m-old"])
        #expect(try store.pendingArchives(accountID: "fixture").isEmpty)
    }

    @Test func trashTargetsOnlyTheOriginalMessages() async throws {
        let (gmail, store, _) = setUp()
        let engine = SyncEngine(client: gmail.client(), store: store, accountID: { "fixture" })
        try await engine.sync()
        try await engine.trash(threadID: "t1", accountID: "fixture")
        await engine.waitForArchiveDelivery()
        #expect(gmail.calls.filter { $0.method == "POST" }.map(\.path) == [
            "messages/m1/trash", "messages/m1b/trash",
        ])
        #expect(try store.archivesAwaitingReconciliation().isEmpty)
        #expect(try store.threadRows(ids: ["t1"]).isEmpty)
    }

    @Test func cancellingAccountDuringReplayCannotResurrectErasedMail() async throws {
        let (gmail, store, _) = setUp()
        let engine = SyncEngine(client: gmail.client(), store: store, accountID: { "fixture" })
        try await engine.sync()
        try store.archive(threadID: "t1", accountID: "fixture")
        let held = gmail.hold("messages/batchModify")
        defer { held.open() }
        let sync = Task { try await engine.sync() }
        await held.arrived()
        let historyBefore = calls(gmail, "history")
        await engine.cancel()
        try store.eraseAll()
        held.open()
        await #expect(throws: CancellationError.self) { try await sync.value }
        await engine.waitForArchiveDelivery()
        #expect(calls(gmail, "history") == historyBefore)
        #expect(try store.threadRows(ids: ["t1"]).isEmpty)
        #expect(try store.pendingArchives(accountID: "fixture").isEmpty)
        #expect(try store.archivesAwaitingReconciliation().isEmpty)
    }

    @Test(arguments: [429, 503])
    func transientArchiveFailuresBackOffAcrossRelaunchAndBothSyncKinds(status: Int) async throws {
        let gmail = FakeGmail()
        gmail.add("m1", thread: "t1", minutes: 1)
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "mail.sqlite")
        let start = Date(timeIntervalSince1970: 100)
        let clock = Mutex(start)
        let now: @Sendable () -> Date = { clock.withLock { $0 } }
        let path = "messages/batchModify"
        do {
            let store = try MailStore(url: url)
            let engine = SyncEngine(client: gmail.client(), store: store, accountID: { "fixture" }, archiveNow: now)
            try await engine.sync()
            gmail.fail(path, with: Array(repeating: status, count: 10))
            try await engine.archive(threadID: "t1", accountID: "fixture")
            await engine.waitForArchiveDelivery()
            #expect(try store.pendingArchives(accountID: "fixture").first?.retryAt == start.addingTimeInterval(5))
            await engine.cancel()
            await engine.waitForRedecode()
        }

        let store = try MailStore(url: url)
        let engine = SyncEngine(client: gmail.client(), store: store, accountID: { "fixture" }, archiveNow: now)
        // A history record that puts the old message back must be overlaid while new mail still syncs.
        gmail.removeLabels([Label.inboxID], from: "m1")
        gmail.addLabels([Label.inboxID], to: "m1")
        gmail.add("m2", thread: "t2", minutes: 2)
        #expect(try await engine.sync() == .incremental)
        #expect(calls(gmail, path) == 5)
        #expect(try store.inboxStates(threadIDs: ["t1", "t2"]) == ["t1": false, "t2": true])

        clock.withLock { $0.addTimeInterval(5) }
        gmail.add("m3", thread: "t3", minutes: 3)
        gmail.expireHistory()
        #expect(try await engine.sync() == .full)
        #expect(calls(gmail, path) == 10)
        #expect(try store.pendingArchives(accountID: "fixture").first?.retryAt == start.addingTimeInterval(15))
        #expect(try store.inboxStates(threadIDs: ["t1", "t2"]) == ["t1": false, "t2": true])

        clock.withLock { $0.addTimeInterval(10) }
        try await engine.sync()
        await engine.waitForArchiveDelivery()
        #expect(calls(gmail, path) == 11)
        #expect(try store.pendingArchives(accountID: "fixture").isEmpty)
        #expect(gmail.labels(inThread: "t1")["m1"]?.contains(Label.inboxID) == false)
        await engine.cancel()
    }

    @Test(arguments: [false, true])
    func cancellingSyncRestoresArchiveWake(manualRetry: Bool) async throws {
        let (gmail, store, _) = setUp()
        let start = Date(timeIntervalSince1970: 100)
        let clock = Mutex(start)
        let engine = SyncEngine(client: gmail.client(), store: store, accountID: { "fixture" },
                                archiveNow: { clock.withLock { $0 } })
        try await engine.sync()
        let delayed = try #require(try store.archive(threadID: "t1", accountID: "fixture"))
        let path = "messages/batchModify"
        try store.recordArchiveFailure(ids: [delayed], accountID: "fixture",
                                       retryAt: manualRetry ? nil : start.addingTimeInterval(60))
        if manualRetry {
            try store.retryParkedArchives(accountID: "fixture")
            gmail.fail(path, with: [400])
        } else {
            try await engine.sync() // Install the wake while the archive is still in backoff.
            try store.archive(threadID: "t2", accountID: "fixture")
        }
        let held = gmail.hold(path)
        defer { held.open() }
        let sync = Task { try await engine.sync() }
        await held.arrived()
        #expect(calls(gmail, path) == 1)
        #expect(gmail.labels(inThread: "t1")["m1"]?.contains(Label.inboxID) == true)
        clock.withLock { $0.addTimeInterval(60) }
        await engine.cancelSync()
        held.open()
        await #expect(throws: CancellationError.self) { try await sync.value }

        // No caller starts another sync. The replacement wake must deliver the delayed row on its own.
        try await wait(for: "the delayed archive to be delivered") {
            try !store.pendingArchives(accountID: "fixture").contains { $0.id == delayed }
        }
        #expect(try store.pendingArchives(accountID: "fixture").isEmpty)
        #expect(gmail.labels(inThread: "t1")["m1"]?.contains(Label.inboxID) == false)
        #expect(calls(gmail, path) == 2)
        await engine.cancel()
    }

    @Test(arguments: [401, 403])
    func authorizationFailurePausesLaterIntentsUntilSyncCanResume(status: Int) async throws {
        let (gmail, store, _) = setUp()
        let engine = SyncEngine(client: gmail.client(), store: store, accountID: { "fixture" })
        try await engine.sync()
        let path = "messages/batchModify"
        let expected: GmailError
        if status == 403 {
            let reason = GmailErrorReason(status: "PERMISSION_DENIED", details: ["ACCESS_TOKEN_SCOPE_INSUFFICIENT"])
            gmail.refuse(path, times: 2, errorStatus: reason.status, details: reason.details)
            expected = .http(status: status, reason: reason)
        } else {
            gmail.fail(path, with: [401, 401])
            expected = .needsSignIn
        }
        try await engine.archive(threadID: "t1", accountID: "fixture")
        await engine.waitForArchiveDelivery()
        try await engine.archive(threadID: "t2", accountID: "fixture")
        await engine.waitForArchiveDelivery()
        #expect(calls(gmail, path) == 1)

        let historyID = try #require(try store.historyID())
        _ = try await gmail.client().history(startHistoryID: historyID, pageToken: nil, maxResults: 100)
        await #expect(throws: expected) { try await engine.sync() }
        #expect(calls(gmail, path) == 2)
        let pending = try store.pendingArchives(accountID: "fixture")
        #expect(pending.count == 2)
        #expect(pending.allSatisfy { $0.attempts == 0 && !$0.isParked && $0.retryAt == nil })

        try await engine.sync()
        await engine.waitForArchiveDelivery()
        #expect(calls(gmail, path) == 3)
        #expect(try store.pendingArchives(accountID: "fixture").isEmpty)
    }

    @Test func batchRefusalIsolatesGoneAndParkedRowsWithoutHoldingBackOtherMail() async throws {
        let (gmail, store, _) = setUp()
        let engine = SyncEngine(client: gmail.client(), store: store, accountID: { "fixture" })
        try await engine.sync()
        for index in 2...4 {
            try store.archive(threadID: "t\(index)", accountID: "fixture")
        }
        gmail.delete("m2")
        gmail.add("m-new", thread: "t-new", minutes: 100)
        let path = "messages/batchModify"
        // The mixed batch returns 404, followed by a 404 for t2 and a permanent refusal for t3 alone.
        gmail.fail(path, with: [404, 404, 400])
        try await engine.sync()
        await engine.waitForArchiveDelivery()

        #expect(try store.threadRows(ids: ["t2"]).isEmpty)
        #expect(try store.pendingArchives(accountID: "fixture").map(\.threadID) == ["t3"])
        #expect(try store.pendingArchives(accountID: "fixture").first?.isParked == true)
        #expect(try store.inboxStates(threadIDs: ["t-new", "t3", "t4"]) == ["t-new": true, "t3": false, "t4": false])
        #expect(gmail.labels(inThread: "t4")["m4"]?.contains(Label.inboxID) == false)

        try await engine.sync()
        #expect(calls(gmail, path) == 4)
        try store.retryParkedArchives(accountID: "fixture")
        try await engine.sync()
        await engine.waitForArchiveDelivery()
        #expect(calls(gmail, path) == 5)
        #expect(try store.pendingArchives(accountID: "fixture").isEmpty)
    }

    @Test(arguments: [false, true])
    func repeatedArchive404RequiresAnotherDisappearance(lastTargetDisappears: Bool) async throws {
        let (gmail, store, _) = setUp()
        let engine = SyncEngine(client: gmail.client(), store: store, accountID: { "fixture" })
        gmail.add("m1b", thread: "t1", minutes: 10)
        try await engine.sync()
        try store.archive(threadID: "t1", accountID: "fixture")
        gmail.delete("m1")
        gmail.add("m-new", thread: "t1", minutes: 100)
        let path = "messages/batchModify"
        gmail.fail(path, with: [404, 404])
        if lastTargetDisappears { gmail.onCall(path, skipping: 1) { gmail.delete("m1b") } }
        try await engine.sync()
        await engine.waitForArchiveDelivery()
        #expect(calls(gmail, path) == 2)
        let pending = try store.pendingArchives(accountID: "fixture")
        #expect(pending.map(\.isParked) == (lastTargetDisappears ? [] : [true]))
        #expect(gmail.labels(inThread: "t1")["m-new"]?.contains(Label.inboxID) == true)
        #expect(try store.inboxStates(threadIDs: ["t1"]) == ["t1": true])
    }

    @Test func archiveRejectsTransientFallbackWithoutChangingTheInbox() async throws {
        let store = try MailStore.inMemory(isUnavailableFallback: true)
        let (gmail, _, _) = setUp()
        let engine = SyncEngine(client: gmail.client(), store: store)
        try await engine.sync()
        await #expect(throws: CocoaError.self) { try await engine.archive(threadID: "t1", accountID: "fixture") }
        #expect(try store.inboxStates(threadIDs: ["t1"]) == ["t1": true])
        #expect(try store.pendingArchives(accountID: "fixture").isEmpty)
    }

    // MARK: Mail stored before the charset fixes (FR-27, PILLAR-151, decision 0064)

    private static let garbled = "R\u{C3}\u{A9}sum\u{C3}\u{A9} attached"
    private static let fixed = "R\u{E9}sum\u{E9} attached"

    /// A store at v7, synced to history id 1, holding `garbled` as the text of each message, one per thread, as the
    /// decoder before decision 0060 read UTF-8 labelled ISO-8859-1. Opening it runs v8.
    private func legacyStore(_ messages: [(thread: String, message: String, inInbox: Bool)], in folder: URL) async throws -> MailStore {
        let url = folder.appending(path: "Mail.sqlite")
        let queue = try DatabaseQueue(path: url.path(percentEncoded: false))
        try Schema.migrator.migrate(queue, upTo: Schema.v7)
        try await queue.write { db in
            for (thread, message, inInbox) in messages {
                try db.execute(sql: "INSERT INTO thread (id, subject, isInInbox, messageCount) VALUES (?, 'Lunch', ?, 1)",
                               arguments: [thread, inInbox])
                try db.execute(sql: """
                    INSERT INTO message (id, threadId, internalDate, snippet, subject, fromName, fromAddress,
                      toAddresses, ccAddresses, replyToAddresses)
                    VALUES (?, ?, 0, '', 'Lunch', 'Ada Fernsby', 'ada@example.com', '[]', '[]', '[]')
                    """, arguments: [message, thread])
                if inInbox { try db.execute(sql: "INSERT INTO messageLabel (messageId, labelId) VALUES (?, 'INBOX')", arguments: [message]) }
                try db.execute(sql: """
                    INSERT INTO messagePart (messageId, partId, position, mimeType, filename, text, attachmentId, size)
                    VALUES (?, '0', 0, 'text/plain', NULL, ?, NULL, 20)
                    """, arguments: [message, Self.garbled])
            }
            try db.execute(sql: "INSERT INTO syncState (id, historyId) VALUES (1, '1')")
        }
        try queue.close()
        return try MailStore(url: url)
    }

    /// Gmail's copy of a message: the UTF-8 bytes of `fixed` under an ISO-8859-1 label, which only the decoder after
    /// decision 0060 reads as `fixed`.
    private func addLegacy(_ gmail: FakeGmail, _ id: String, thread: String, minutes: Int, inInbox: Bool) {
        gmail.add(id, thread: thread, minutes: minutes, labels: inInbox ? [Label.inboxID] : [],
                  text: Self.fixed, textCharset: "ISO-8859-1", textBytes: Data(Self.fixed.utf8))
    }

    /// Runs `body` at `.userInitiated`, the priority of GRDB's own queues, as the app calls the store. At the default
    /// priority, a synchronous read after an async write can wait on a connection handed back at that lower one,
    /// which the Thread Performance Checker reports and `scripts/test-ios` fails on (decision 0065).
    private func atUserInitiatedPriority(_ body: @escaping @Sendable () async throws -> Void) async throws {
        try await Task.detached(priority: .userInitiated, operation: body).value
    }

    private func temporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private func text(_ store: MailStore, _ messageID: String) throws -> String? {
        try store.bodyParts(messageID: messageID).first?.text
    }

    private func calls(_ gmail: FakeGmail, _ path: String) -> Int {
        gmail.calls.filter { $0.path == path }.count
    }

    /// FR-27: a store holding bodies decoded before the charset fixes shows the right text afterwards, with no
    /// sign-out, in the app's order: the full sync v8 owes, then the pass it starts. The sync stores the inbox's
    /// mail afresh (m1); the pass fetches the rest once each, whatever its labels: mail out of the inbox (m2), and
    /// mail the store still showed in the inbox that was archived elsewhere before the update (m4), which the
    /// sync's reconcile takes out of the inbox with no new body. It keeps a message Gmail no longer has (m3) as it
    /// was, text and search row are both fixed, and nothing is fetched twice.
    @Test func mailDecodedBeforeTheCharsetFixesIsDecodedAgain() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = try await legacyStore([
            ("t1", "m1", true), ("t2", "m2", false), ("t3", "m3", false), ("t4", "m4", true),
        ], in: folder)
        let gmail = FakeGmail()
        addLegacy(gmail, "m1", thread: "t1", minutes: 1, inInbox: true)
        addLegacy(gmail, "m2", thread: "t2", minutes: 2, inInbox: false)
        addLegacy(gmail, "m4", thread: "t4", minutes: 4, inInbox: false)  // archived elsewhere since the last sync
        // m3 is gone from Gmail (404).
        let engine = SyncEngine(client: gmail.client(), store: store)

        #expect(try await engine.sync() == .full)
        await engine.waitForRedecode()
        #expect(try text(store, "m1") == Self.fixed)
        #expect(try text(store, "m2") == Self.fixed)
        #expect(try text(store, "m4") == Self.fixed)
        #expect(try text(store, "m3") == Self.garbled)
        #expect(try store.inboxThreadIDs() == ["t1"])
        #expect(try Set(store.search("r\u{E9}sum\u{E9}", scope: .everythingStored).map(\.id)) == ["t1", "t2", "t4"])
        // Each message is decoded again once: m1 by the sync's thread fetch, the rest by the pass.
        #expect(calls(gmail, "messages/m1") == 0)
        #expect(calls(gmail, "messages/m2") == 1 && calls(gmail, "messages/m4") == 1 && calls(gmail, "messages/m3") == 1)

        // Done once: nothing is owed now, so the next sync's pass fetches nothing.
        gmail.clearCalls()
        #expect(try await engine.sync() == .incremental)
        await engine.waitForRedecode()
        #expect(!gmail.calls.contains { $0.path.hasPrefix("messages/") })
    }

    /// FR-27: the pass run before the full sync v8 owes has finished (the order the reviewer's probe used) fetches
    /// nothing and leaves every message owed, so mail the sync's reconcile takes out of the inbox with no new body
    /// (m4) is still fetched once, by the pass that sync starts.
    @Test func aPassBeforeTheFullSyncWaitsForIt() async throws {
        try await atUserInitiatedPriority {
            let folder = try temporaryFolder()
            defer { try? FileManager.default.removeItem(at: folder) }
            let store = try await legacyStore([("t1", "m1", true), ("t2", "m2", false), ("t4", "m4", true)], in: folder)
            let gmail = FakeGmail()
            addLegacy(gmail, "m1", thread: "t1", minutes: 1, inInbox: true)
            addLegacy(gmail, "m2", thread: "t2", minutes: 2, inInbox: false)
            addLegacy(gmail, "m4", thread: "t4", minutes: 4, inInbox: false)
            let engine = SyncEngine(client: gmail.client(), store: store)

            try await engine.redecodeStoredText()
            #expect(gmail.calls.isEmpty)
            #expect(try text(store, "m2") == Self.garbled)

            #expect(try await engine.sync() == .full)
            await engine.waitForRedecode()
            #expect(try ["m1", "m2", "m4"].map { try text(store, $0) } == [Self.fixed, Self.fixed, Self.fixed])
            #expect(calls(gmail, "messages/m1") == 0 && calls(gmail, "messages/m2") == 1 && calls(gmail, "messages/m4") == 1)
        }
    }

    /// FR-27: the pass is bounded and resumable. It works one batch per store transaction; one cut short by a
    /// network failure keeps the batches it stored, and the next call carries on with the messages still owed
    /// without fetching the stored ones again.
    @Test func aPassCutShortCarriesOnWithTheMessagesLeft() async throws {
        try await atUserInitiatedPriority {
            let folder = try temporaryFolder()
            defer { try? FileManager.default.removeItem(at: folder) }
            let store = try await legacyStore([("t2", "m2", false), ("t3", "m3", false), ("t4", "m4", false)], in: folder)
            let gmail = FakeGmail()
            for (index, id) in ["2", "3", "4"].enumerated() {
                addLegacy(gmail, "m\(id)", thread: "t\(id)", minutes: index, inInbox: false)
            }
            gmail.goOffline(paths: ["messages/m3"])
            let engine = SyncEngine(client: gmail.client(), store: store, redecodeBatchSize: 1)

            #expect(try await engine.sync() == .full)
            await engine.waitForRedecode()
            // Batches go in id order: m2 is stored, m3 fails on the network, and the pass stops before m4.
            #expect(try ["m2", "m3", "m4"].map { try text(store, $0) } == [Self.fixed, Self.garbled, Self.garbled])
            #expect(calls(gmail, "messages/m4") == 0)

            gmail.goOnline()
            try await engine.redecodeStoredText()
            #expect(try ["m2", "m3", "m4"].map { try text(store, $0) } == [Self.fixed, Self.fixed, Self.fixed])
            #expect(calls(gmail, "messages/m2") == 1)
        }
    }

    /// A malformed body or permanent refusal affects only that message, including across batch boundaries.
    @Test(arguments: [200, 400])
    func aPermanentRedecodeFailureDoesNotBlockLaterMessages(status: Int) async throws {
        try await atUserInitiatedPriority {
            let folder = try temporaryFolder()
            defer { try? FileManager.default.removeItem(at: folder) }
            let store = try await legacyStore([
                ("t1", "m1", false), ("t2", "m2", false), ("t3", "m3", false),
            ], in: folder)
            let gmail = FakeGmail()
            for id in 1...3 { addLegacy(gmail, "m\(id)", thread: "t\(id)", minutes: id, inInbox: false) }
            // A 200 error object is not a message and exercises invalidResponse.
            gmail.fail("messages/m1", with: Array(repeating: status, count: 10))
            let engine = SyncEngine(client: gmail.client(), store: store, redecodeBatchSize: 2)
            #expect(try await engine.sync() == .full)
            await engine.waitForRedecode()
            #expect(try ["m1", "m2", "m3"].map { try text(store, $0) } == [Self.garbled, Self.fixed, Self.fixed])
            #expect(try await store.messagesToRedecode(limit: 10).isEmpty)
            try await engine.redecodeStoredText()
            #expect(calls(gmail, "messages/m1") == 1)
        }
    }

    /// Transient and account-wide errors leave the whole batch owed for the next pass.
    @Test(arguments: [
        (401, nil as String?, 1), (429, nil, 5), (500, nil, 5),
        (403, "rateLimitExceeded", 5), (403, "userRateLimitExceeded", 5),
        (403, "dailyLimitExceeded", 1), (403, "insufficientPermissions", 1),
        (403, "accessNotConfigured", 1), (403, "domainPolicy", 1), (403, nil, 1),
    ])
    func aRecoverableRedecodeFailureKeepsItsBatch(status: Int, reason: String?, attempts: Int) async throws {
        try await atUserInitiatedPriority {
            let folder = try temporaryFolder()
            defer { try? FileManager.default.removeItem(at: folder) }
            let store = try await legacyStore([("t1", "m1", false), ("t2", "m2", false)], in: folder)
            let gmail = FakeGmail()
            for id in 1...2 { addLegacy(gmail, "m\(id)", thread: "t\(id)", minutes: id, inInbox: false) }
            gmail.fail("messages/m1", with: Array(repeating: status, count: attempts), reason: reason)
            let engine = SyncEngine(client: gmail.client(), store: store)
            #expect(try await engine.sync() == .full)
            await engine.waitForRedecode()
            #expect(calls(gmail, "messages/m1") == attempts)
            #expect(try ["m1", "m2"].map { try text(store, $0) } == [Self.garbled, Self.garbled])
            #expect(try await store.messagesToRedecode(limit: 10) == ["m1", "m2"])
            try await engine.redecodeStoredText()
            #expect(try ["m1", "m2"].map { try text(store, $0) } == [Self.fixed, Self.fixed])
        }
    }

    /// Sign-out's `cancel()` stops the pass: a batch whose fetch was in flight stores nothing.
    @Test func cancelStopsThePass() async throws {
        try await atUserInitiatedPriority {
            let folder = try temporaryFolder()
            defer { try? FileManager.default.removeItem(at: folder) }
            let store = try await legacyStore([("t1", "m1", false), ("t2", "m2", false)], in: folder)
            let gmail = FakeGmail()
            addLegacy(gmail, "m2", thread: "t2", minutes: 2, inInbox: false)
            gmail.fail("messages/m1", with: [400])
            let fetch = gmail.hold("messages/m2")
            let engine = SyncEngine(client: gmail.client(), store: store)

            #expect(try await engine.sync() == .full)
            await fetch.arrived()
            await engine.cancel()
            fetch.open()
            await engine.waitForRedecode()
            #expect(try text(store, "m2") == Self.garbled)
            #expect(try await store.messagesToRedecode(limit: 10) == ["m1", "m2"])
        }
    }

    /// The invariant, checked against the fake's mailbox after a finished sync: the store shows in the inbox exactly
    /// the threads Gmail does, and each has every message Gmail has in it, with Gmail's labels, and a body for every
    /// message it shows.
    private func expectInboxWholeAndCurrent(
        _ gmail: FakeGmail, _ store: MailStore, sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
        let shown = try inbox(store)
        #expect(Set(shown) == gmail.inboxThreadIDs, "inbox", sourceLocation: sourceLocation)
        for thread in shown {
            let truth = gmail.labels(inThread: thread)
            #expect(Set(try ids(store, thread: thread)) == Set(truth.keys), "messages of \(thread)", sourceLocation: sourceLocation)
            for (id, labels) in truth {
                #expect(Set(try self.labels(store, message: id)) == labels, "labels of \(id)", sourceLocation: sourceLocation)
                if labels.isDisjoint(with: [Label.trashID, Label.spamID, Label.draftID]) {
                    #expect(try !store.bodyParts(messageID: id).isEmpty, "body of \(id)", sourceLocation: sourceLocation)
                }
            }
        }
    }

    /// Cancels at the selected response and waits for the sync worker to finish before checking the store.
    private func syncCancelled(
        _ engine: SyncEngine, holding response: Hold, sourceLocation: SourceLocation = #_sourceLocation
    ) async {
        let ended = AsyncStream<Void>.makeStream()
        await engine.setObservers(workerEnded: { ended.continuation.yield() })
        let sync = Task { try await engine.sync() }
        await response.arrived()
        await engine.cancel()
        response.open()
        await #expect(throws: CancellationError.self, sourceLocation: sourceLocation) { try await sync.value }
        for await _ in ended.stream { break }
        await engine.setObservers()
    }

    /// Runs a first full sync that stops on page 2: t4 answers 400, once t3, fetched beside it, has reached the fake.
    /// The sync cancels t3's fetch. Were t3 still on its way, the fake could record it after the sync has thrown, among
    /// the calls of the test's next sync.
    private func syncFailsOnPage2(
        _ engine: SyncEngine, _ gmail: FakeGmail, sourceLocation: SourceLocation = #_sourceLocation
    ) async {
        gmail.fail("threads/t4", with: [400])
        let t3 = gmail.hold("threads/t3"), t4 = gmail.hold("threads/t4")
        let sync = Task { try await engine.sync() }
        await t3.arrived()
        await t4.arrived()
        t4.open()
        await #expect(throws: GmailError.http(status: 400), sourceLocation: sourceLocation) { try await sync.value }
        t3.open()
    }

    private func inbox(_ store: MailStore) throws -> [String] {
        try store.reader.read { db in try String.fetchAll(db, sql: "SELECT id FROM thread WHERE isInInbox = 1 ORDER BY id") }
    }

    private func storedMessageIDs(_ store: MailStore) throws -> [String] {
        try store.reader.read { db in try String.fetchAll(db, sql: "SELECT id FROM message ORDER BY id") }
    }

    private func ids(_ store: MailStore, thread: String) throws -> [String] {
        try store.reader.read { db in
            try String.fetchAll(db, sql: "SELECT id FROM message WHERE threadId = ? ORDER BY internalDate, id", arguments: [thread])
        }
    }

    private func labels(_ store: MailStore, message: String) throws -> [String] {
        try store.reader.read { db in
            try String.fetchAll(db, sql: "SELECT labelId FROM messageLabel WHERE messageId = ?", arguments: [message])
        }
    }

    private func rowCounts(_ store: MailStore, _ tables: [String]) throws -> [Int] {
        try store.reader.read { db in
            try tables.map { try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \($0)") ?? -1 }
        }
    }

    private func listedThreadIDs(_ store: MailStore) throws -> [String] {
        try store.reader.read { db in try String.fetchAll(db, sql: "SELECT threadId FROM fullSyncListedThread ORDER BY threadId") }
    }

    /// The page token of each `threads.list` call, in order; nil for a first page.
    private func listTokens(_ gmail: FakeGmail) -> [String?] {
        gmail.calls.filter { $0.path == "threads" }.map { $0.query["pageToken"] }
    }

    /// Every row of every table the sync writes, as text, sorted.
    private func contents(_ store: MailStore) throws -> [String: [String]] {
        let tables = [
            "thread", "message", "messageLabel", "messagePart", "label", "syncState", "fullSyncProgress",
            "fullSyncListedThread",
        ]
        return try store.reader.read { db in
            try Dictionary(uniqueKeysWithValues: tables.map { table in
                (table, try Row.fetchAll(db, sql: "SELECT * FROM \(table)").map(\.description).sorted())
            })
        }
    }

    /// Runs the setUp mailbox's first sync without interruption on a fresh fake and store, and compares every row.
    private func expectSameStoreAsAnUninterruptedRun(
        _ store: MailStore, sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        let (_, clean, engine) = setUp()
        try await engine.sync()
        #expect(try contents(store) == contents(clean), sourceLocation: sourceLocation)
    }

    // MARK: FR-31

    @Test func firstSyncIsAFullSyncWithBodiesAndTheHistoryID() async throws {
        let (gmail, store, engine) = setUp()

        #expect(try await engine.sync() == .full)

        #expect(try inbox(store) == ["t1", "t2", "t3", "t4", "t5"])
        #expect(try storedMessageIDs(store) == ["m1", "m1b", "m2", "m3", "m4", "m5"])
        #expect(try store.historyID() == String(gmail.historyID))
        #expect(try store.bodyParts(messageID: "m1") == [
            MessagePart(partID: "0", mimeType: "text/plain", text: "Text of m1", size: 10),
            MessagePart(partID: "1", mimeType: "text/html", text: "<p>Text of m1</p>", size: 17),
        ])
        #expect(try store.bodyParts(messageID: "m1b").map(\.text) == ["Text of m1b"])
        let labels = try await store.reader.read { db in try String.fetchAll(db, sql: "SELECT id FROM label") }
        #expect(labels.contains("Label_1"))

        let paths = gmail.calls.map(\.path)
        #expect(paths.filter { $0 == "threads" }.count == 3)
        // The listing, each thread whole, one history call replaying changes made while it listed (none), and the
        // labels, listed after the replay.
        #expect(Set(paths) == ["profile", "labels", "threads", "threads/t1", "threads/t2", "threads/t3", "threads/t4", "threads/t5", "history"])
        #expect(gmail.calls.filter { $0.path.hasPrefix("threads/") }.allSatisfy { $0.query["format"] == "full" })
        #expect(Array(paths.suffix(2)) == ["history", "labels"])
        #expect(gmail.calls.filter { $0.path == "threads" }.map { $0.query["pageToken"] } == [nil, "2", "4"])
    }

    @Test func laterSyncReadsHistoryAndFetchesOnlyChangedMessages() async throws {
        let (gmail, store, engine) = setUp()
        try await engine.sync()
        gmail.clearCalls()

        gmail.add("m6", thread: "t6", minutes: 100, subject: "New plan")   // messagesAdded
        gmail.add("m2b", thread: "t2", minutes: 101)                       // a reply in a stored thread
        gmail.archive(thread: "t3")                                        // labelsRemoved INBOX, elsewhere
        gmail.addLabels(["Label_1"], to: "m4")                             // labelsAdded
        gmail.removeLabels([Label.unreadID], from: "m5")                   // labelsRemoved
        gmail.delete("m1b")                                                // messagesDeleted

        #expect(try await engine.sync() == .incremental)

        // Only history and fetches of what changed: the reply by itself, and the new thread whole (threads.get,
        // since the store holds whole threads). No listing, profile or labels.
        let calls = gmail.calls
        // No labels.list either: every label id the history names is stored, and the refresh interval is far off.
        #expect(calls.allSatisfy { $0.path == "history" || $0.path.hasPrefix("messages/") || $0.path.hasPrefix("threads/") })
        #expect(calls.filter { $0.path.hasPrefix("messages/") }.map { "\($0.path) \($0.query["format"] ?? "")" }
            == ["messages/m2b full"])
        #expect(calls.map(\.path).filter { $0.hasPrefix("threads/") } == ["threads/t6"])
        #expect(calls.filter { $0.path == "history" }.allSatisfy { $0.query["startHistoryId"] == "1007" })

        #expect(try inbox(store) == ["t1", "t2", "t4", "t5", "t6"])
        #expect(try storedMessageIDs(store) == ["m1", "m2", "m2b", "m3", "m4", "m5", "m6"])
        #expect(try store.bodyParts(messageID: "m6").map(\.text) == ["Text of m6"])
        let m4 = try await MailStore.threadMessages(id: "t4").values(in: store.reader).first { _ in true }
        #expect(m4?.first?.message.labelIDs == [Label.inboxID, Label.unreadID, "Label_1"])
        let m5 = try await MailStore.threadMessages(id: "t5").values(in: store.reader).first { _ in true }
        #expect(m5?.first?.message.labelIDs.contains(Label.unreadID) == false)
        #expect(try store.historyID() == String(gmail.historyID))
        try expectInboxWholeAndCurrent(gmail, store)

        // Nothing changed since: one history call and no fetches.
        gmail.clearCalls()
        #expect(try await engine.sync() == .incremental)
        #expect(gmail.calls.map(\.path) == ["history"])
    }

    // MARK: Labels on incremental syncs

    private func storedLabels(_ store: MailStore) throws -> [String: String] {
        try store.reader.read { db in
            let rows = try Row.fetchAll(db, sql: "SELECT id, name FROM label")
            return Dictionary(uniqueKeysWithValues: rows.map { row in (row["id"] as String, row["name"] as String) })
        }
    }

    private func labelListings(_ gmail: FakeGmail) -> Int { gmail.calls.filter { $0.path == "labels" }.count }

    @Test func aLabelCreatedAfterTheFirstSyncAndAppliedToAThreadIsKnownAfterTheNextSync() async throws {
        let (gmail, store, engine) = setUp()
        try await engine.sync()
        #expect(try storedLabels(store)["Label_2"] == nil)
        gmail.clearCalls()

        gmail.createLabel("Label_2", name: "Travel")
        gmail.addLabels(["Label_2"], to: "m4")
        #expect(try await engine.sync() == .incremental)

        #expect(try storedLabels(store)["Label_2"] == "Travel")
        #expect(labelListings(gmail) == 1)
        #expect(!gmail.calls.contains { $0.path == "threads" || $0.path == "profile" })
    }

    @Test func aRenamedLabelShowsItsNewNameWithinTheRefreshInterval() async throws {
        let (gmail, store, _) = setUp()
        let engine = SyncEngine(client: gmail.client(), store: store, pageSize: 2, labelRefreshInterval: 3)
        try await engine.sync()   // full: lists the labels
        gmail.renameLabel("Label_1", to: "Invoices")

        // The history names no new label id, so the rename shows at the third incremental sync after the listing.
        for _ in 1...2 {
            try await engine.sync()
            #expect(try storedLabels(store)["Label_1"] == "Receipts")
        }
        gmail.clearCalls()
        try await engine.sync()
        #expect(try storedLabels(store)["Label_1"] == "Invoices")
        #expect(labelListings(gmail) == 1)
    }

    @Test func aDeletedLabelIsRemovedWithinTheRefreshInterval() async throws {
        let (gmail, store, _) = setUp()
        let engine = SyncEngine(client: gmail.client(), store: store, pageSize: 2, labelRefreshInterval: 2)
        gmail.addLabels(["Label_1"], to: "m4")
        try await engine.sync()
        #expect(try storedLabels(store)["Label_1"] == "Receipts")

        gmail.deleteLabel("Label_1")
        try await engine.sync()
        #expect(try storedLabels(store)["Label_1"] == "Receipts")
        try await engine.sync()
        #expect(try storedLabels(store)["Label_1"] == nil)
        try expectInboxWholeAndCurrent(gmail, store)
    }

    @Test func scheduledLabelListingsAreOneIntervalApart() async throws {
        for interval in [2, 3] {
            let (gmail, store, _) = setUp()
            let engine = SyncEngine(client: gmail.client(), store: store, pageSize: 2, labelRefreshInterval: interval)
            try await engine.sync()   // full: lists the labels
            try await engine.sync()
            gmail.clearCalls()
            for _ in 1...(interval * 4) { try await engine.sync() }
            #expect(labelListings(gmail) == 4, "interval \(interval)")
        }
    }

    @Test func aFailedLabelListingDoesNotStopAnIncrementalSyncAndIsTriedAgain() async throws {
        let (gmail, store, engine) = setUp()
        try await engine.sync()
        gmail.createLabel("Label_2", name: "Travel")
        gmail.addLabels(["Label_2"], to: "m4")
        gmail.clearCalls()
        let restarted = SyncEngine(client: gmail.client(), store: store, pageSize: 2)
        gmail.fail("labels", with: [403], reason: "insufficientPermissions")

        #expect(try await restarted.sync() == .incremental)
        #expect(try labels(store, message: "m4").contains("Label_2"))
        #expect(try storedLabels(store)["Label_2"] == nil)

        try await restarted.sync()
        #expect(try storedLabels(store)["Label_2"] == "Travel")
    }

    @Test func aListingThatFailedOnAnUnknownIDInHistoryIsRetriedBeforeTheNextSync() async throws {
        let (gmail, store, engine) = setUp()
        try await engine.sync()
        gmail.createLabel("Label_2", name: "Travel")
        gmail.addLabels(["Label_2"], to: "m4")
        gmail.clearCalls()
        gmail.fail("labels", with: [403], reason: "insufficientPermissions")

        try await engine.sync()   // the same engine: the listing the unknown id owes fails
        #expect(labelListings(gmail) == 1)
        #expect(try storedLabels(store)["Label_2"] == nil)

        try await engine.sync()
        #expect(labelListings(gmail) == 2)
        #expect(try storedLabels(store)["Label_2"] == "Travel")
        try await engine.sync()
        #expect(labelListings(gmail) == 2)
    }

    @Test func aSyncListsLabelsOnceWhenSeveralHistoryPagesNameAnUnknownID() async throws {
        let (gmail, store, engine) = setUp(pageSize: 1)
        try await engine.sync()
        gmail.createLabel("Label_2", name: "Travel")
        gmail.addLabels(["Label_2"], to: "m3")
        gmail.addLabels(["Label_2"], to: "m4")
        gmail.clearCalls()
        gmail.fail("labels", with: [403], reason: "insufficientPermissions")

        try await engine.sync()
        #expect(gmail.calls.filter { $0.path == "history" }.count >= 2)
        #expect(labelListings(gmail) == 1)
        #expect(try labels(store, message: "m4").contains("Label_2"))
    }

    /// Label_1 is put on m4 and then deleted between two syncs. The history keeps the labelsAdded record, and Gmail
    /// records nothing for the deletion. A sync that lists (a restarted engine's first, or one on the schedule) must
    /// not end with the replay having put Label_1 back on m4.
    @Test(arguments: [true, false])
    func aLabelPutOnAMessageAndDeletedBetweenSyncsIsGoneAfterTheNextListing(restarted: Bool) async throws {
        let (gmail, store, _) = setUp()
        let first = SyncEngine(client: gmail.client(), store: store, pageSize: 2, labelRefreshInterval: 1)
        try await first.sync()
        gmail.addLabels(["Label_1"], to: "m4")
        gmail.deleteLabel("Label_1")
        gmail.clearCalls()

        let engine = restarted ? SyncEngine(client: gmail.client(), store: store, pageSize: 2) : first
        #expect(try await engine.sync() == .incremental)
        #expect(labelListings(gmail) == 1)
        #expect(try !labels(store, message: "m4").contains("Label_1"))
        #expect(try storedLabels(store)["Label_1"] == nil)
        try expectInboxWholeAndCurrent(gmail, store)
    }

    /// The same during a full sync: the label is put on m4 and deleted while the inbox is listed, so only the
    /// replay at the end names it.
    @Test func aLabelPutOnAMessageAndDeletedWhileAFullSyncListsIsGoneWhenItEnds() async throws {
        let (gmail, store, engine) = setUp()
        gmail.onCall("threads/t2") {
            gmail.addLabels(["Label_1"], to: "m4")
            gmail.deleteLabel("Label_1")
        }

        #expect(try await engine.sync() == .full)
        #expect(try !labels(store, message: "m4").contains("Label_1"))
        #expect(try storedLabels(store)["Label_1"] == nil)
        try expectInboxWholeAndCurrent(gmail, store)
    }

    @Test func aNewEngineListsTheLabelsOnItsFirstIncrementalSync() async throws {
        let (gmail, store, engine) = setUp()
        try await engine.sync()
        gmail.renameLabel("Label_1", to: "Invoices")
        gmail.clearCalls()

        let restarted = SyncEngine(client: gmail.client(), store: store, pageSize: 2)
        #expect(try await restarted.sync() == .incremental)
        #expect(try storedLabels(store)["Label_1"] == "Invoices")
        #expect(labelListings(gmail) == 1)
        gmail.clearCalls()
        try await restarted.sync()
        #expect(labelListings(gmail) == 0)
    }

    @Test func mailMovedBackToTheInboxIsFetchedWhenTheStoreLacksIt() async throws {
        let (gmail, store, engine) = setUp()
        try await engine.sync()
        gmail.addLabels([Label.inboxID], to: "s1")
        try await engine.sync()
        #expect(try inbox(store).contains("sent"))
        try expectInboxWholeAndCurrent(gmail, store)
    }

    // MARK: Whole threads (FR-20) and inbox mail only

    @Test func aReplyToAnArchivedThreadTheStoreLacksBringsTheWholeThread() async throws {
        let (gmail, store, engine) = setUp()
        gmail.add("a1", thread: "arch", minutes: 0, subject: "Old plan", labels: [])
        try await engine.sync()
        #expect(try !storedMessageIDs(store).contains("a1"))

        gmail.add("a2", thread: "arch", minutes: 600, from: FakeGmail.bruno, subject: "Old plan")
        gmail.clearCalls()
        #expect(try await engine.sync() == .incremental)

        #expect(gmail.calls.map(\.path).filter { $0 != "history" } == ["threads/arch"])
        let thread = try await MailStore.threadMessages(id: "arch").values(in: store.reader).first { _ in true }
        #expect(thread?.map(\.id) == ["a1", "a2"])
        #expect(try inbox(store).contains("arch"))
        #expect(try store.bodyParts(messageID: "a1").map(\.text) == ["Text of a1"])
        try expectInboxWholeAndCurrent(gmail, store)
    }

    @Test func fetchesBodiesOnlyForInboxMail() async throws {
        let (gmail, store, engine) = setUp()
        try await engine.sync()
        gmail.archive(thread: "t3")
        try await engine.sync()
        gmail.clearCalls()

        gmail.add("sp1", thread: "spam1", minutes: 700, labels: ["SPAM"])        // spam in a new thread
        gmail.add("f1", thread: "filtered", minutes: 701, labels: ["Label_1"])   // filtered past the inbox
        gmail.add("sp2", thread: "t1", minutes: 702, labels: ["SPAM"])           // spam in an inbox thread
        gmail.add("m3b", thread: "t3", minutes: 703, from: FakeGmail.me, labels: ["SENT"]) // archived thread
        gmail.add("m2b", thread: "t2", minutes: 704)                             // inbox reply
        try await engine.sync()

        // Mail outside the inbox isn't fetched at all; a hidden message in an inbox thread only as metadata.
        let fetches = gmail.calls.filter { $0.path != "history" }.map { "\($0.path) \($0.query["format"] ?? "")" }
        #expect(fetches.sorted() == ["messages/m2b full", "messages/sp2 metadata"])
        let stored = try storedMessageIDs(store)
        #expect(!stored.contains("sp1") && !stored.contains("f1") && !stored.contains("m3b"))
        #expect(stored.contains("sp2"))
        #expect(try store.bodyParts(messageID: "sp2").isEmpty)
        #expect(try store.bodyParts(messageID: "m2b").map(\.text) == ["Text of m2b"])
        try expectInboxWholeAndCurrent(gmail, store)
    }

    // MARK: The invariant: a thread in the inbox is whole and current, with bodies

    @Test func anArchivedThreadThatWentStaleIsFetchedWholeWhenItReturns() async throws {
        let (gmail, store, engine) = setUp()
        gmail.add("m3a", thread: "t3", minutes: 31, from: FakeGmail.bruno)
        try await engine.sync()
        gmail.archive(thread: "t3")
        try await engine.sync()
        // While the history id goes stale, t3 loses m3 for good and gains a reply sent from Gmail's web client.
        gmail.delete("m3")
        gmail.add("m3b", thread: "t3", minutes: 33, from: FakeGmail.me, labels: ["SENT"])
        gmail.expireHistory()
        #expect(try await engine.sync() == .full)

        gmail.add("m3c", thread: "t3", minutes: 34, from: FakeGmail.bruno)
        #expect(try await engine.sync() == .incremental)
        #expect(try ids(store, thread: "t3") == ["m3a", "m3b", "m3c"])
        #expect(try store.bodyParts(messageID: "m3b").map(\.text) == ["Text of m3b"])
        try expectInboxWholeAndCurrent(gmail, store)
    }

    @Test func mailAddedToAnArchivedThreadGetsItsBodyWhenTheThreadReturns() async throws {
        let (gmail, store, engine) = setUp()
        try await engine.sync()
        gmail.archive(thread: "t3")
        try await engine.sync()
        gmail.add("m3b", thread: "t3", minutes: 31, from: FakeGmail.me, labels: ["SENT"])
        try await engine.sync()
        gmail.add("m3c", thread: "t3", minutes: 32, from: FakeGmail.bruno)
        gmail.clearCalls()
        try await engine.sync()

        #expect(gmail.calls.map(\.path).filter { $0 != "history" } == ["threads/t3"])
        #expect(try inbox(store).contains("t3"))
        #expect(try ids(store, thread: "t3") == ["m3", "m3b", "m3c"])
        #expect(try store.bodyParts(messageID: "m3b").map(\.text) == ["Text of m3b"])
        try expectInboxWholeAndCurrent(gmail, store)
    }

    @Test func anArchivedThreadMovedBackByALabelIsFetchedWhole() async throws {
        let (gmail, store, engine) = setUp()
        try await engine.sync()
        gmail.archive(thread: "t3")
        try await engine.sync()
        gmail.add("m3b", thread: "t3", minutes: 31, from: FakeGmail.me, labels: ["SENT"])   // not fetched
        try await engine.sync()
        #expect(try ids(store, thread: "t3") == ["m3"])

        gmail.addLabels([Label.inboxID], to: "m3")
        try await engine.sync()
        #expect(try inbox(store).contains("t3"))
        #expect(try ids(store, thread: "t3") == ["m3", "m3b"])
        #expect(try store.bodyParts(messageID: "m3b").map(\.text) == ["Text of m3b"])
        try expectInboxWholeAndCurrent(gmail, store)
    }

    @Test func anArchivedThreadBackInTheInboxWhileHistoryWasStaleIsFetchedWhole() async throws {
        let (gmail, store, engine) = setUp()
        try await engine.sync()
        gmail.archive(thread: "t3")
        try await engine.sync()
        gmail.add("m3b", thread: "t3", minutes: 31, from: FakeGmail.bruno)
        gmail.delete("m3")
        gmail.expireHistory()

        #expect(try await engine.sync() == .full)
        #expect(try inbox(store).contains("t3"))
        #expect(try ids(store, thread: "t3") == ["m3b"])
        #expect(try store.bodyParts(messageID: "m3b").map(\.text) == ["Text of m3b"])
        try expectInboxWholeAndCurrent(gmail, store)
    }

    @Test func aMessageTakenOutOfTheTrashGetsItsBody() async throws {
        let (gmail, store, engine) = setUp()
        try await engine.sync()
        gmail.add("m1c", thread: "t1", minutes: 5, labels: [Label.inboxID, Label.trashID])
        try await engine.sync()
        #expect(try store.bodyParts(messageID: "m1c").isEmpty)

        gmail.removeLabels([Label.trashID], from: "m1c")
        try await engine.sync()
        #expect(try store.bodyParts(messageID: "m1c").map(\.text) == ["Text of m1c"])
        #expect(try ids(store, thread: "t1") == ["m1", "m1b", "m1c"])
        try expectInboxWholeAndCurrent(gmail, store)
    }

    @Test func aFullSyncConfirmsAThreadItsListingMissedBeforeTakingItOutOfTheInbox() async throws {
        let (gmail, store, engine) = setUp()
        try await engine.sync()
        gmail.add("m3b", thread: "t3", minutes: 31)       // missed by the stale history
        gmail.archive(thread: "t4")
        gmail.expireHistory()
        gmail.hideFromListing("t3")                       // still in the inbox, but the listing skips it
        gmail.clearCalls()

        #expect(try await engine.sync() == .full)
        #expect(try inbox(store) == ["t1", "t2", "t3", "t5"])
        // t3 and t4 were confirmed with a metadata fetch; only t3, still in the inbox, was then fetched whole.
        let fetches = gmail.calls.filter { $0.path == "threads/t3" || $0.path == "threads/t4" }
            .map { "\($0.path) \($0.query["format"] ?? "")" }
        #expect(fetches.sorted() == ["threads/t3 full", "threads/t3 metadata", "threads/t4 metadata"])
        #expect(try ids(store, thread: "t3") == ["m3", "m3b"])
        #expect(try store.bodyParts(messageID: "m3b").map(\.text) == ["Text of m3b"])
        try expectInboxWholeAndCurrent(gmail, store)
    }

    @Test func aFirstSyncWhoseListingShiftsStillFindsEveryInboxThread() async throws {
        let (gmail, store, engine) = setUp()
        // Page 1 (t1, t2) is stored. Archiving t1 as page 2 is listed shifts the offset listing, so it skips t3.
        gmail.onCall("threads", skipping: 1) { gmail.archive(thread: "t1") }

        #expect(try await engine.sync() == .full)

        #expect(try inbox(store) == ["t2", "t3", "t4", "t5"])
        #expect(gmail.calls.filter { $0.path == "threads" }.count > 3)
        try expectInboxWholeAndCurrent(gmail, store)
    }

    // MARK: The invariant on every path: races with the fetch, page boundaries, cancellation

    @Test(arguments: [2, 100])
    func aThreadArchivedAgainBeforeItsFetchStaysOutOfTheInbox(pageSize: Int) async throws {
        let (gmail, store, engine) = setUp(pageSize: pageSize)
        try await engine.sync()
        gmail.archive(thread: "t3")
        try await engine.sync()
        gmail.add("m3b", thread: "t3", minutes: 31, from: FakeGmail.me, labels: ["SENT"])   // not fetched
        try await engine.sync()

        // t3 comes back, and is archived again after history.list answered but before threads.get.
        gmail.addLabels([Label.inboxID], to: "m3")
        gmail.onCall("threads/t3") { gmail.archive(thread: "t3") }
        try await engine.sync()
        #expect(try !inbox(store).contains("t3"))
        // Gmail's fresh copy replaced the stale one, as metadata.
        #expect(try ids(store, thread: "t3") == ["m3", "m3b"])
        #expect(try store.bodyParts(messageID: "m3b").isEmpty)
        try expectInboxWholeAndCurrent(gmail, store)

        // A reply brings it back whole, with the body it lacked.
        gmail.add("m3c", thread: "t3", minutes: 32, from: FakeGmail.bruno)
        try await engine.sync()
        #expect(try ids(store, thread: "t3") == ["m3", "m3b", "m3c"])
        #expect(try store.bodyParts(messageID: "m3b").map(\.text) == ["Text of m3b"])
        try expectInboxWholeAndCurrent(gmail, store)
    }

    @Test func aThreadDeletedBeforeItsFetchLeavesTheStore() async throws {
        let (gmail, store, engine) = setUp()
        try await engine.sync()
        gmail.archive(thread: "t3")
        try await engine.sync()

        gmail.addLabels([Label.inboxID], to: "m3")
        gmail.onCall("threads/t3") { gmail.delete("m3") }
        try await engine.sync()
        #expect(try ids(store, thread: "t3").isEmpty)
        try expectInboxWholeAndCurrent(gmail, store)
    }

    @Test func aNewThreadArchivedBeforeItsFetchIsNotStored() async throws {
        let (gmail, store, engine) = setUp()
        try await engine.sync()

        gmail.add("n1", thread: "new", minutes: 50)
        gmail.onCall("threads/new") { gmail.archive(thread: "new") }
        try await engine.sync()
        #expect(try ids(store, thread: "new").isEmpty)
        try expectInboxWholeAndCurrent(gmail, store)
    }

    /// If history gives a message's labels as they are now rather than at the record, a record giving `INBOX` to a
    /// message since trashed plans no fetch. Its label change alone must not bring the stale thread in, even for
    /// the moment between that page and the next.
    @Test func aLabelChangeAloneNeverBringsAThreadIntoTheInbox() async throws {
        let (gmail, store, engine) = setUp()
        gmail.historyShowsCurrentLabels = true
        try await engine.sync()
        gmail.archive(thread: "t3")
        try await engine.sync()
        gmail.add("m3b", thread: "t3", minutes: 31, from: FakeGmail.me, labels: ["SENT"])   // not fetched
        try await engine.sync()

        gmail.addLabels(["Label_1"], to: "m1")          // page 1
        gmail.addLabels([Label.inboxID], to: "m3")      // page 1: t3 back, but m3 is trashed by fetch time
        gmail.addLabels([Label.trashID], to: "m3")      // page 2
        await syncCancelled(engine, holding: gmail.hold("history", skipping: 1))
        // Page 1 is applied. The stale t3, missing m3b, isn't in the inbox.
        #expect(try labels(store, message: "m1").contains("Label_1"))
        #expect(try !inbox(store).contains("t3"))

        try await engine.sync()
        try expectInboxWholeAndCurrent(gmail, store)
    }

    @Test func aMessageHistoryNamesWithoutItsThreadIsPlannedByItsThread() async throws {
        let (gmail, store, engine) = setUp()
        gmail.historyOmitsThreadIDs = true
        try await engine.sync()
        gmail.archive(thread: "t3")
        try await engine.sync()
        gmail.add("m3b", thread: "t3", minutes: 31, from: FakeGmail.me, labels: ["SENT"])
        gmail.clearCalls()
        try await engine.sync()
        // Looked up, found outside the inbox, and not fetched further.
        #expect(gmail.calls.map(\.path).filter { $0 != "history" } == ["messages/m3b"])
        #expect(try ids(store, thread: "t3") == ["m3"])

        gmail.add("m3c", thread: "t3", minutes: 32, from: FakeGmail.bruno)
        gmail.add("m2b", thread: "t2", minutes: 21)
        gmail.add("gone", thread: "t4", minutes: 41)
        gmail.onCall("messages/gone") { gmail.delete("gone") }
        gmail.clearCalls()
        try await engine.sync()
        // Each looked up, then t3 fetched whole and m2b by itself, as when history names the thread.
        let fetches = gmail.calls.filter { $0.path != "history" }.map { "\($0.path) \($0.query["format"] ?? "")" }
        #expect(fetches.sorted() == [
            "messages/gone metadata", "messages/m2b full", "messages/m2b metadata", "messages/m3c metadata",
            "threads/t3 full",
        ])
        #expect(try ids(store, thread: "t3") == ["m3", "m3b", "m3c"])
        try expectInboxWholeAndCurrent(gmail, store)
    }

    /// Every kind of history record, and the interleavings that matter, in one sync. With pages of one record each
    /// change is its own transaction, so every page boundary is crossed; with pages of 100 they all net out in one.
    /// Either way, and whether history gives labels at the record or as they are now, the inbox ends whole and
    /// current.
    @Test(arguments: [1, 2, 3, 100], [false, true])
    func everyHistoryRecordKeepsTheInboxWholeAtAnyPageSize(pageSize: Int, currentLabels: Bool) async throws {
        let (gmail, store, engine) = setUp(pageSize: pageSize)
        gmail.historyShowsCurrentLabels = currentLabels
        try await engine.sync()
        gmail.archive(thread: "t3")
        gmail.archive(thread: "t4")
        try await engine.sync()
        try expectInboxWholeAndCurrent(gmail, store)

        gmail.add("m3b", thread: "t3", minutes: 31, from: FakeGmail.me, labels: ["SENT"])   // to an archived thread
        gmail.addLabels([Label.inboxID], to: "m3")                                         // back in the inbox
        gmail.archive(thread: "t3")                                                        // and out again
        gmail.add("m4b", thread: "t4", minutes: 41, from: FakeGmail.me, labels: ["SENT"])
        gmail.addLabels([Label.inboxID], to: "m4")                                         // back, and stays
        gmail.add("m2b", thread: "t2", minutes: 21)                                        // reply in the inbox
        gmail.delete("m2")                                                                 // deleted in the inbox
        gmail.add("n1", thread: "new", minutes: 60)                                        // new, then deleted
        gmail.delete("n1")
        gmail.add("m5b", thread: "t5", minutes: 51, labels: [Label.inboxID, Label.trashID]) // hidden, then shown
        gmail.removeLabels([Label.trashID], from: "m5b")
        gmail.archive(thread: "t1")                                                        // archived, then back
        gmail.addLabels([Label.inboxID], to: "m1b")                                        // through another message
        gmail.removeLabels([Label.unreadID], from: "m1")                                   // read
        gmail.add("f1", thread: "filtered", minutes: 70, labels: ["Label_1"])              // never in the inbox
        gmail.add("sp1", thread: "t2", minutes: 22, labels: ["SPAM"])                      // spam in an inbox thread
        gmail.addLabels([Label.trashID], to: "m2b")                                        // t2 leaves the inbox
        gmail.removeLabels([Label.trashID], from: "m2b")                                   // and comes back

        #expect(try await engine.sync() == .incremental)
        try expectInboxWholeAndCurrent(gmail, store)
        #expect(try store.historyID() == String(gmail.historyID))
    }

    /// The points a full sync awaits, by the call it makes there, as (path, calls to that path to let through).
    /// On a first run whose listing shifts: profile, two listing pages and their thread fetches, the replay, the
    /// relist and its fetch of the skipped t3, the second replay, and labels.
    static let firstRunAwaits: [(String, Int)] = [
        ("profile", 0), ("threads", 0), ("threads/t1", 0), ("threads", 1), ("threads/t4", 0),
        ("history", 0), ("threads", 2), ("threads", 3), ("threads/t3", 0), ("history", 1), ("labels", 0),
    ]

    @Test(arguments: SyncEngineTests.firstRunAwaits)
    func aFirstSyncCancelledAtAnyAwaitStoresNoHistoryIDAndTheNextSyncFinishesIt(path: String, skipping: Int) async throws {
        let (gmail, store, engine) = setUp()
        // Archiving t1 while page 1 is fetched shifts the offset listing, so page 2 skips t3.
        gmail.onCall("threads/t2") { gmail.archive(thread: "t1") }
        await syncCancelled(engine, holding: gmail.hold(path, skipping: skipping))
        #expect(try store.historyID() == nil)

        #expect(try await engine.sync() == .full)
        try expectInboxWholeAndCurrent(gmail, store)
        #expect(try inbox(store) == ["t2", "t3", "t4", "t5"])
        #expect(try store.historyID() == String(gmail.historyID))
    }

    /// The same after a 404: the stale history call first, then the listing, the confirmation of stored inbox
    /// threads it missed (t1 archived, t3 skipped; t3 still in the inbox, so fetched whole), the replay, the relist,
    /// and labels.
    static let afterExpiryAwaits: [(String, Int)] = [
        ("history", 0), ("profile", 0), ("threads", 0), ("threads/t1", 0), ("threads", 1),
        ("threads/t4", 0), ("threads/t3", 0), ("threads/t3", 1), ("history", 1), ("threads", 2), ("history", 2),
        ("labels", 0),
    ]

    @Test(arguments: SyncEngineTests.afterExpiryAwaits)
    func aFullSyncAfterA404CancelledAtAnyAwaitKeepsTheStaleIDAndTheNextSyncFinishesIt(
        path: String, skipping: Int
    ) async throws {
        let (gmail, store, engine) = setUp()
        try await engine.sync()
        gmail.add("m3b", thread: "t3", minutes: 31)
        gmail.add("m4b", thread: "t4", minutes: 41, from: FakeGmail.me, labels: ["SENT"])
        gmail.delete("m5")
        gmail.expireHistory()
        let stale = try store.historyID()
        gmail.onCall("threads/t2") { gmail.archive(thread: "t1") }
        await syncCancelled(engine, holding: gmail.hold(path, skipping: skipping))
        #expect(try store.historyID() == stale)

        #expect(try await engine.sync() == .full)
        try expectInboxWholeAndCurrent(gmail, store)
        #expect(try inbox(store) == ["t2", "t3", "t4"])
    }

    /// The points an incremental sync awaits: each history page, and the thread and message fetches it plans.
    static let incrementalAwaits: [(String, Int)] = [
        ("history", 0), ("threads/t10", 0), ("history", 1), ("messages/m4b", 0), ("threads/t3", 0), ("history", 2),
    ]

    @Test(arguments: SyncEngineTests.incrementalAwaits)
    func anIncrementalSyncCancelledAtAnyAwaitResumesWhole(path: String, skipping: Int) async throws {
        let (gmail, store, engine) = setUp()
        try await engine.sync()
        gmail.archive(thread: "t3")
        try await engine.sync()
        let start = try #require(try store.historyID())
        gmail.archive(thread: "t2")                                                         // page 1
        gmail.add("m10", thread: "t10", minutes: 500)                                       // page 1
        gmail.add("m4b", thread: "t4", minutes: 501)                                        // page 2
        gmail.add("m3b", thread: "t3", minutes: 502, from: FakeGmail.me, labels: ["SENT"])  // page 2
        gmail.addLabels([Label.inboxID], to: "m3")                                          // page 3
        await syncCancelled(engine, holding: gmail.hold(path, skipping: skipping))
        // Whole pages only: the id is the start or the end of a page.
        let pageEnds = [0, 2, 4].map { String(Int(start)! + $0) }
        #expect(try pageEnds.contains(#require(try store.historyID())))

        #expect(try await engine.sync() == .incremental)
        try expectInboxWholeAndCurrent(gmail, store)
        #expect(try storedMessageIDs(store) == ["m1", "m10", "m1b", "m2", "m3", "m3b", "m4", "m4b", "m5"])
    }

    // MARK: Hard cases

    @Test func pagesThroughHistory() async throws {
        let (gmail, store, engine) = setUp()
        try await engine.sync()
        gmail.clearCalls()
        for index in 2...5 { gmail.archive(thread: "t\(index)") }

        try await engine.sync()
        #expect(gmail.calls.filter { $0.path == "history" }.map { $0.query["pageToken"] } == [nil, "2"])
        #expect(try inbox(store) == ["t1"])
        try expectInboxWholeAndCurrent(gmail, store)
    }

    @Test func aStaleHistoryIDTriggersAFullSync() async throws {
        let (gmail, store, engine) = setUp()
        try await engine.sync()
        gmail.archive(thread: "t2")
        gmail.add("m7", thread: "t7", minutes: 200)
        gmail.expireHistory()
        gmail.clearCalls()

        #expect(try await engine.sync() == .full)
        #expect(gmail.calls.first?.path == "history")
        #expect(gmail.calls.contains { $0.path == "profile" })
        // Mail archived while the history id went stale leaves the inbox too.
        #expect(try inbox(store) == ["t1", "t3", "t4", "t5", "t7"])
        #expect(try store.historyID() == String(gmail.historyID))
        try expectInboxWholeAndCurrent(gmail, store)
    }

    @Test func aFullSyncDeletesMessagesGmailNoLongerHas() async throws {
        let (gmail, store, engine) = setUp()
        try await engine.sync()
        gmail.delete("m1b")
        gmail.addLabels([Label.trashID], to: "m2")
        gmail.expireHistory()

        #expect(try await engine.sync() == .full)
        #expect(try ids(store, thread: "t1") == ["m1"])
        // A message trashed elsewhere takes its new labels, so its thread drops out of the inbox.
        #expect(try !inbox(store).contains("t2"))
        #expect(try labels(store, message: "m2").contains(Label.trashID))
        try expectInboxWholeAndCurrent(gmail, store)
    }

    @Test func anInterruptedFullSyncReconcilesOnlyWhatItFetchedWhole() async throws {
        let (gmail, store, engine) = setUp()
        try await engine.sync()
        gmail.delete("m1b")                 // t1, page 1
        gmail.archive(thread: "t5")         // not listed any more
        gmail.expireHistory()
        gmail.fail("threads/t4", with: [400])

        await #expect(throws: GmailError.http(status: 400)) { try await engine.sync() }
        // Page 1's threads were fetched whole and reconciled. The listing is incomplete, so t5 keeps its inbox
        // state until a full sync finishes.
        #expect(try ids(store, thread: "t1") == ["m1"])
        #expect(try inbox(store).contains("t5"))

        #expect(try await engine.sync() == .full)
        #expect(try inbox(store) == ["t1", "t2", "t3", "t4"])
        try expectInboxWholeAndCurrent(gmail, store)
    }

    @Test func aMessageOrThreadDeletedBeforeItIsFetchedIsSkipped() async throws {
        let (gmail, store, engine) = setUp()
        try await engine.sync()
        gmail.add("m8", thread: "t2", minutes: 300)     // a reply in a stored thread: messages.get
        gmail.add("m9", thread: "t9", minutes: 301)     // a new thread: threads.get
        gmail.fail("messages/m8", with: [404])
        gmail.fail("threads/t9", with: [404])

        #expect(try await engine.sync() == .incremental)
        #expect(try storedMessageIDs(store) == ["m1", "m1b", "m2", "m3", "m4", "m5"])
        #expect(try store.historyID() == String(gmail.historyID))
    }

    @Test func retries429And5xxDuringASync() async throws {
        let (gmail, store, engine) = setUp()
        gmail.fail("threads", with: [429])
        gmail.fail("threads/t2", with: [500, 503])
        #expect(try await engine.sync() == .full)
        #expect(try inbox(store).count == 5)
    }

    @Test func a401StopsTheSyncAsNeedsSignIn() async throws {
        let (gmail, store, engine) = setUp()
        try await engine.sync()
        let before = try store.historyID()
        gmail.add("m9", thread: "t9", minutes: 400)
        gmail.fail("history", with: [401])

        await #expect(throws: GmailError.needsSignIn) { try await engine.sync() }
        #expect(try store.historyID() == before)
        #expect(try !inbox(store).contains("t9"))
    }

    // MARK: Transactions and resuming

    @Test func anInterruptedFullSyncContinuesFromItsLastPageWithoutDuplicates() async throws {
        let (gmail, store, engine) = setUp()
        // The second page's second thread fails, after its first was fetched.
        gmail.fail("threads/t4", with: [400])

        await #expect(throws: GmailError.http(status: 400)) { try await engine.sync() }
        // The first page committed whole, with its progress; the second not at all, and no history id yet.
        #expect(try inbox(store) == ["t1", "t2"])
        #expect(try store.historyID() == nil)
        #expect(try store.fullSyncProgress() == FullSyncProgress(startHistoryID: "1007", pageToken: "2"))
        #expect(try listedThreadIDs(store) == ["t1", "t2"])

        gmail.clearCalls()
        #expect(try await engine.sync() == .full)
        // The listing continues at page 2 with the stored start history id: page 1 isn't listed or fetched again,
        // and the profile isn't asked again.
        #expect(listTokens(gmail) == ["2", "4"])
        #expect(!gmail.calls.contains { ["profile", "threads/t1", "threads/t2"].contains($0.path) })
        #expect(gmail.calls.filter { $0.path == "history" }.allSatisfy { $0.query["startHistoryId"] == "1007" })
        // Finished: the progress is gone and the start history id is the history id.
        #expect(try store.fullSyncProgress() == nil)
        #expect(try listedThreadIDs(store).isEmpty)
        #expect(try store.historyID() == "1007")
        #expect(try rowCounts(store, ["thread", "messagePart", "messageLabel"]) == [5, 7, 11])
        try expectInboxWholeAndCurrent(gmail, store)
        try await expectSameStoreAsAnUninterruptedRun(store)
    }

    @Test func anInterruptedIncrementalSyncResumesAfterTheLastWholePage() async throws {
        let (gmail, store, engine) = setUp()
        try await engine.sync()
        let start = try #require(try store.historyID())
        gmail.archive(thread: "t2")                     // record 1, page 1
        gmail.add("m10", thread: "t10", minutes: 500)   // record 2, page 1
        gmail.add("m11", thread: "t11", minutes: 501)   // record 3, page 2
        gmail.archive(thread: "t3")                     // record 4, page 2
        gmail.fail("threads/t11", with: [400])

        await #expect(throws: GmailError.http(status: 400)) { try await engine.sync() }
        let resumeFrom = String(Int(start)! + 2)
        #expect(try store.historyID() == resumeFrom)
        #expect(try inbox(store) == ["t1", "t10", "t3", "t4", "t5"])

        gmail.clearCalls()
        #expect(try await engine.sync() == .incremental)
        #expect(gmail.calls.first?.query["startHistoryId"] == resumeFrom)
        #expect(try inbox(store) == ["t1", "t10", "t11", "t4", "t5"])
        #expect(try storedMessageIDs(store) == ["m1", "m10", "m11", "m1b", "m2", "m3", "m4", "m5"])
        try expectInboxWholeAndCurrent(gmail, store)
    }

    // MARK: Resuming a full sync: the states a launch can find its progress in

    /// Criterion 3: the reconcile at the end of the listing counts the pages an earlier run committed.
    @Test func theReconcileCountsThreadsListedByAnEarlierRun() async throws {
        let (gmail, store, engine) = setUp()
        try await engine.sync()
        gmail.archive(thread: "t5")
        gmail.expireHistory()
        gmail.fail("threads/t4", with: [400])
        await #expect(throws: GmailError.http(status: 400)) { try await engine.sync() }
        #expect(try store.fullSyncProgress()?.pageToken == "2")

        gmail.clearCalls()
        #expect(try await engine.sync() == .full)
        // Only t5, in the stored inbox and on no page, is confirmed. t1 and t2, listed by the first run, aren't.
        #expect(gmail.calls.filter { $0.query["format"] == "metadata" }.map(\.path) == ["threads/t5"])
        #expect(try inbox(store) == ["t1", "t2", "t3", "t4"])
        try expectInboxWholeAndCurrent(gmail, store)
    }

    /// Progress beside a stored history id: the id Gmail refused isn't tried again.
    @Test func anUnfinishedFullSyncBesideAStaleHistoryIDContinuesWithoutTryingTheStaleID() async throws {
        let (gmail, store, engine) = setUp()
        try await engine.sync()
        let stale = try store.historyID()
        gmail.add("m6", thread: "t6", minutes: 60)
        gmail.expireHistory()
        gmail.fail("threads/t4", with: [400])
        await #expect(throws: GmailError.http(status: 400)) { try await engine.sync() }
        #expect(try store.historyID() == stale)
        let start = try #require(try store.fullSyncProgress()).startHistoryID

        gmail.clearCalls()
        #expect(try await engine.sync() == .full)
        #expect(gmail.calls.filter { $0.path == "history" }.allSatisfy { $0.query["startHistoryId"] == start })
        #expect(!gmail.calls.contains { $0.path == "profile" })
        #expect(listTokens(gmail) == ["2", "4"])
        #expect(try store.historyID() == String(gmail.historyID))
        #expect(try store.fullSyncProgress() == nil)
        try expectInboxWholeAndCurrent(gmail, store)
    }

    /// Progress whose listing is done (no page token): only the replay is owed, so nothing is listed again.
    @Test func aFullSyncInterruptedAfterItsLastPageOnlyReplays() async throws {
        let (gmail, store, engine) = setUp()
        await syncCancelled(engine, holding: gmail.hold("history"))
        #expect(try store.fullSyncProgress() == FullSyncProgress(startHistoryID: "1007", pageToken: nil))
        #expect(try listedThreadIDs(store) == ["t1", "t2", "t3", "t4", "t5"])
        #expect(try store.historyID() == nil)

        gmail.clearCalls()
        #expect(try await engine.sync() == .full)
        #expect(gmail.calls.allSatisfy { $0.path == "history" || $0.path == "labels" })
        #expect(try store.historyID() == "1007")
        #expect(try store.fullSyncProgress() == nil)
        try await expectSameStoreAsAnUninterruptedRun(store)
    }

    /// Progress whose start history id Gmail has dropped since: it couldn't replay what changed since its pages
    /// were listed, so the full sync starts over rather than finish without a history id.
    @Test func aFullSyncWhoseStartHistoryExpiredStartsOver() async throws {
        let (gmail, store, engine) = setUp()
        await syncFailsOnPage2(engine, gmail)
        gmail.archive(thread: "t1")
        gmail.expireHistory()

        gmail.clearCalls()
        #expect(try await engine.sync() == .full)
        #expect(gmail.calls.first.map { "\($0.path) \($0.query["maxResults"] ?? "")" } == "history 1")
        #expect(gmail.calls.filter { $0.path == "profile" }.count == 1)
        #expect(listTokens(gmail) == [nil, "2"])
        #expect(try inbox(store) == ["t2", "t3", "t4", "t5"])
        #expect(try store.historyID() == String(gmail.historyID))
        #expect(try store.fullSyncProgress() == nil)
        try expectInboxWholeAndCurrent(gmail, store)
    }

    /// A stored page token Gmail refuses. Google's reference for threads.list doesn't say what it answers to a
    /// token it no longer accepts; the engine takes a 400 or a 404 to the first call made with it as that.
    @Test(arguments: [400, 404])
    func aStoredPageTokenGmailRefusesStartsTheFullSyncOver(status: Int) async throws {
        let (gmail, store, engine) = setUp()
        gmail.fail("threads/t4", with: [400])
        await #expect(throws: GmailError.http(status: 400)) { try await engine.sync() }
        gmail.fail("threads", with: [status])

        gmail.clearCalls()
        #expect(try await engine.sync() == .full)
        #expect(listTokens(gmail) == ["2", nil, "2", "4"])
        #expect(gmail.calls.filter { $0.path == "profile" }.count == 1)
        #expect(try store.fullSyncProgress() == nil)
        try expectInboxWholeAndCurrent(gmail, store)
        try await expectSameStoreAsAnUninterruptedRun(store)
    }

    /// A 400 to a page token this run was given isn't taken as a stale token, even in a resumed run whose stored
    /// token Gmail accepted: the sync fails and keeps the progress of its last committed page.
    @Test func aRefusedTokenFromThisRunStopsTheSyncAndKeepsTheProgress() async throws {
        let (gmail, store, engine) = setUp()
        gmail.fail("threads/t4", with: [400])
        await #expect(throws: GmailError.http(status: 400)) { try await engine.sync() }
        gmail.clearCalls()
        // The resumed run's second listing call, with the token page 2 gave, answers 400.
        gmail.onCall("threads", skipping: 1) { gmail.fail("threads", with: [400]) }

        await #expect(throws: GmailError.http(status: 400)) { try await engine.sync() }
        #expect(listTokens(gmail) == ["2", "4"])
        #expect(try store.fullSyncProgress() == FullSyncProgress(startHistoryID: "1007", pageToken: "4"))
        #expect(try store.historyID() == nil)
    }

    // MARK: Resuming a full sync: mail that changed between the runs

    /// t1, listed on the committed page 1, is archived before the second run. The replay from the start history
    /// id takes it out, and the offset listing, shifted by one, skips t3, which the relist fetches.
    @Test func aThreadListedOnACommittedPageThatLeftTheInboxSinceIsTakenOut() async throws {
        let (gmail, store, engine) = setUp()
        gmail.fail("threads/t4", with: [400])
        await #expect(throws: GmailError.http(status: 400)) { try await engine.sync() }
        gmail.archive(thread: "t1")

        #expect(try await engine.sync() == .full)
        #expect(try inbox(store) == ["t2", "t3", "t4", "t5"])
        #expect(try store.historyID() == String(gmail.historyID))
        #expect(try store.fullSyncProgress() == nil)
        try expectInboxWholeAndCurrent(gmail, store)
    }

    /// t0 arrives before the second run and sorts onto page 1, which the second run doesn't list. The replay
    /// from the start history id brings it in whole.
    @Test func aNewThreadOnACommittedPageArrivesThroughTheReplay() async throws {
        let (gmail, store, engine) = setUp()
        gmail.fail("threads/t4", with: [400])
        await #expect(throws: GmailError.http(status: 400)) { try await engine.sync() }
        gmail.add("m0", thread: "t0", minutes: 0)

        gmail.clearCalls()
        #expect(try await engine.sync() == .full)
        #expect(listTokens(gmail).first == "2")
        #expect(try inbox(store) == ["t0", "t1", "t2", "t3", "t4", "t5"])
        #expect(try store.bodyParts(messageID: "m0").map(\.text) == ["Text of m0"])
        #expect(try store.historyID() == String(gmail.historyID))
        try expectInboxWholeAndCurrent(gmail, store)
    }

    /// The points a resumed full sync awaits, when t1 was archived between the runs: the start history id check,
    /// the resumed page (t4, t5; the shift skips t3), the replay, the relist, its fetch of t3, the second replay,
    /// and labels.
    static let resumedAwaits: [(String, Int)] = [
        ("history", 0), ("threads", 0), ("threads/t4", 0), ("threads/t5", 0), ("history", 1),
        ("threads", 1), ("threads", 2), ("threads/t3", 0), ("history", 2), ("labels", 0),
    ]

    @Test(arguments: SyncEngineTests.resumedAwaits)
    func aResumedFullSyncCancelledAtAnyAwaitKeepsItsProgressAndTheNextSyncFinishesIt(
        path: String, skipping: Int
    ) async throws {
        let (gmail, store, engine) = setUp()
        await syncFailsOnPage2(engine, gmail)
        gmail.archive(thread: "t1")
        gmail.clearCalls()
        await syncCancelled(engine, holding: gmail.hold(path, skipping: skipping))
        // The selected response was held in flight, so the sync still owes its saved progress.
        #expect(try store.historyID() == nil)
        #expect(try store.fullSyncProgress()?.startHistoryID == "1007")

        #expect(try await engine.sync() == .full)
        #expect(try inbox(store) == ["t2", "t3", "t4", "t5"])
        #expect(try store.historyID() == String(gmail.historyID))
        #expect(try store.fullSyncProgress() == nil)
        try expectInboxWholeAndCurrent(gmail, store)
    }

    /// A sync requested while a resumed full sync runs waits for it, and is answered by an incremental pass from
    /// the history id the full sync stored, not by a second resume.
    @Test func aSyncRequestedDuringAResumedFullSyncRunsIncrementallyAfterIt() async throws {
        let (gmail, store, engine) = setUp()
        gmail.fail("threads/t4", with: [400])
        await #expect(throws: GmailError.http(status: 400)) { try await engine.sync() }
        gmail.clearCalls()
        let page = gmail.hold("threads")
        defer { page.open() }
        let queued = AsyncStream<Int>.makeStream()
        await engine.setObservers(callerWaiting: { queued.continuation.yield($0) })

        let first = Task { try await engine.sync() }
        await page.arrived()                            // the resumed listing's call with the stored token is in flight
        async let second = engine.sync()
        for await count in queued.stream where count == 2 { break }   // both callers are waiting
        #expect(try store.fullSyncProgress() == FullSyncProgress(startHistoryID: "1007", pageToken: "2"))
        page.open()

        #expect(try await [first.value, second] == [.full, .incremental])
        #expect(listTokens(gmail) == ["2", "4"])
        // The start history id check and the replay, then the incremental pass from the stored id.
        #expect(gmail.calls.filter { $0.path == "history" }.map { $0.query["startHistoryId"] } == ["1007", "1007", "1007"])
        #expect(try store.fullSyncProgress() == nil)
        #expect(try store.historyID() == "1007")
        try expectInboxWholeAndCurrent(gmail, store)
    }

    // MARK: One at a time

    @Test func requestsDuringASyncShareOneMorePass() async throws {
        let (gmail, store, engine) = setUp()
        let profile = gmail.hold("profile")
        defer { profile.open() }
        let queued = AsyncStream<Int>.makeStream()
        await engine.setObservers(callerWaiting: { queued.continuation.yield($0) })

        let first = Task { try await engine.sync() }
        await profile.arrived()                         // the first sync is running
        async let second = engine.sync()
        async let third = engine.sync()
        for await count in queued.stream where count == 3 { break }   // the first and both others are waiting
        profile.open()
        let outcomes = try await [first.value, second, third]

        // One full sync (ending in its own history replay), then one incremental pass for both requests made
        // while it ran.
        #expect(outcomes == [.full, .incremental, .incremental])
        #expect(gmail.calls.filter { $0.path == "profile" }.count == 1)
        #expect(gmail.calls.filter { $0.path == "threads/t1" }.count == 1)
        #expect(gmail.calls.filter { $0.path == "history" }.count == 2)
        #expect(try inbox(store).count == 5)
    }

    @Test func aRequestAfterTheRunningSyncReadHistoryGetsItsChange() async throws {
        let (gmail, store, engine) = setUp()
        try await engine.sync()
        gmail.clearCalls()
        gmail.add("m6", thread: "t2", minutes: 100)
        let fetch = gmail.hold("messages/m6")
        defer { fetch.open() }
        let queued = AsyncStream<Int>.makeStream()
        await engine.setObservers(callerWaiting: { queued.continuation.yield($0) })

        // The first sync has read history and is fetching m6 when m7 arrives and the second request is made.
        let first = Task { try await engine.sync() }
        await fetch.arrived()
        gmail.add("m7", thread: "t3", minutes: 101)
        async let secondRequest = engine.sync()
        for await count in queued.stream where count == 2 { break }   // the first and the second request are waiting
        fetch.open()
        let second = try await secondRequest

        #expect(try await first.value == .incremental)
        #expect(second == .incremental)
        #expect(try storedMessageIDs(store).contains("m7"))
        #expect(gmail.calls.filter { $0.path == "history" }.count == 2)
    }

    @Test func cancellingStopsBeforeTheNextBatch() async throws {
        let (gmail, store, engine) = setUp()
        let page2 = gmail.hold("threads/t3")
        defer { page2.open() }
        let ended = AsyncStream<Void>.makeStream()
        await engine.setObservers(workerEnded: { ended.continuation.yield() })

        let running = Task { try await engine.sync() }
        await page2.arrived()                           // page 1 is stored, page 2's first fetch is in flight
        await engine.cancel()
        page2.open()

        await #expect(throws: CancellationError.self) { try await running.value }
        for await _ in ended.stream { break }           // the cancelled worker has stopped, or run on to the end
        // The first page was applied whole; nothing after it, and no history id.
        #expect(try inbox(store) == ["t1", "t2"])
        #expect(try store.historyID() == nil)

        #expect(try await engine.sync() == .full)
        #expect(try inbox(store).count == 5)
    }

    @Test func aSyncRequestedRightAfterCancelRunsAfresh() async throws {
        let (gmail, store, engine) = setUp()
        let stuck = gmail.hold("threads/t1")
        defer { stuck.open() }

        let cancelled = Task { try await engine.sync() }
        await stuck.arrived()
        await engine.cancel()
        // The cancelled sync is still unwinding, its fetch unanswered; a new request doesn't wait for it or share
        // its fate.
        #expect(try await engine.sync() == .full)
        stuck.open()
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        #expect(try inbox(store).count == 5)
    }
}

extension SyncEngineTests {
    // MARK: Send-as addresses (FR-21)

    private func sendable(_ store: MailStore) throws -> [String] { try store.sendableAddresses().map(\.address) }

    /// FR-21
    @Test func aFullSyncStoresTheSendAsListAndTheStoreOffersTheVerifiedAddresses() async throws {
        let (gmail, store, engine) = setUp()
        #expect(try await engine.sync() == .full)
        await engine.sendAsRefreshEnded()

        #expect(gmail.settingsCalls.map(\.path) == ["settings/sendAs"])
        #expect(try sendable(store) == ["sam@example.com", "sam.alias@example.com"])
        #expect(try store.sendableAddresses().map(\.isDefault) == [true, false])
    }

    /// FR-21
    @Test func anIncrementalSyncRefreshesTheList() async throws {
        let (gmail, store, engine) = setUp()
        try await engine.sync()
        await engine.sendAsRefreshEnded()
        // The pending alias is verified, and the default moves to it.
        gmail.setSendAs([
            ["sendAsEmail": "sam@example.com", "displayName": "Sam Tester", "isPrimary": true],
            ["sendAsEmail": "sam.pending@example.com", "displayName": "Sam Pending", "isDefault": true,
             "verificationStatus": "accepted"],
        ])
        #expect(try await engine.sync() == .incremental)
        await engine.sendAsRefreshEnded()

        #expect(gmail.settingsCalls.count == 2)
        #expect(try sendable(store) == ["sam@example.com", "sam.pending@example.com"])
        #expect(try store.sendableAddresses().map(\.isDefault) == [false, true])
    }

    /// FR-21
    @Test func aRefusedSendAsCallLeavesTheStoredListAndTheSyncsOutcomeAlone() async throws {
        let (gmail, store, engine) = setUp()
        try await engine.sync()
        await engine.sendAsRefreshEnded()
        let before = try store.sendableAddresses()

        gmail.add("m6", thread: "t6", minutes: 60)
        gmail.setSendAs([["sendAsEmail": "other@example.com", "isPrimary": true]])
        gmail.refuse("settings/sendAs", status: 403, reason: "insufficientPermissions")
        #expect(try await engine.sync() == .incremental)
        await engine.sendAsRefreshEnded()

        #expect(try store.sendableAddresses() == before)
        #expect(try inbox(store).contains("t6"))
    }

    /// FR-21
    @Test func aFirstSyncWhoseSendAsCallIsRefusedStillSucceedsWithNoList() async throws {
        let (gmail, store, engine) = setUp()
        gmail.refuse("settings/sendAs", status: 403, reason: "insufficientPermissions")

        #expect(try await engine.sync() == .full)
        await engine.sendAsRefreshEnded()
        #expect(try inbox(store).count == 5)
        #expect(try store.sendableAddresses().isEmpty)
    }

    /// FR-21
    @Test func aSendAsCallThatFindsNoNetworkLeavesTheStoredListAndTheSyncsOutcomeAlone() async throws {
        let (gmail, store, engine) = setUp()
        try await engine.sync()
        await engine.sendAsRefreshEnded()
        let before = try store.sendableAddresses()

        gmail.add("m6", thread: "t6", minutes: 60)
        gmail.goOffline(paths: ["settings/sendAs"])
        #expect(try await engine.sync() == .incremental)
        await engine.sendAsRefreshEnded()

        #expect(try store.sendableAddresses() == before)
        #expect(try inbox(store).contains("t6"))
    }

    /// FR-21
    @Test func afterTheFirstSyncTheListReadsFromTheStoreWithNoNetwork() async throws {
        let (gmail, store, engine) = setUp()
        try await engine.sync()
        await engine.sendAsRefreshEnded()
        gmail.clearCalls()
        gmail.goOffline()

        #expect(try sendable(store) == ["sam@example.com", "sam.alias@example.com"])
        #expect(gmail.calls.isEmpty && gmail.settingsCalls.isEmpty)
        // A sync with the network down fails, and the list is still there.
        await #expect(throws: (any Error).self) { try await engine.sync() }
        #expect(try sendable(store) == ["sam@example.com", "sam.alias@example.com"])
    }

    /// FR-21
    @Test func aSendAsListingIsNotStoredAfterTheEngineWasCancelled() async throws {
        let (gmail, store, engine) = setUp()
        let response = gmail.hold("settings/sendAs")
        try await engine.sync()
        await response.arrived()
        await engine.cancel()
        response.open()
        await engine.sendAsRefreshEnded()
        #expect(try store.sendableAddresses().isEmpty)
    }

    /// FR-21: the client retries a 429 for up to two minutes, and a silent push has 25 seconds, so the sync's
    /// result must not wait on the send-as call. The test's sleep never returns until cancelled.
    @Test func aSendAsCallAnswering429WithALongRetryAfterDoesNotHoldUpTheSyncOrChangeItsOutcome() async throws {
        let (gmail, store, _) = setUp()
        let waits = AsyncStream<Void>.makeStream()
        let client = gmail.client(sleep: { _ in
            waits.continuation.yield()
            try await Task.sleep(for: .seconds(3600))
        })
        let engine = SyncEngine(client: client, store: store, pageSize: 2)
        try await engine.sync()
        await engine.sendAsRefreshEnded()
        let before = try store.sendableAddresses()

        gmail.add("m6", thread: "t6", minutes: 60)
        gmail.setSendAs([["sendAsEmail": "other@example.com", "isPrimary": true]])
        gmail.fail("settings/sendAs", with: [429, 429, 429, 429, 429], retryAfter: "3600")
        #expect(try await engine.sync() == .incremental)
        #expect(try inbox(store).contains("t6"))

        // The send-as call is now waiting out its Retry-After, and the sync has already returned.
        for await _ in waits.stream { break }
        #expect(try store.sendableAddresses() == before)

        await engine.cancel()
        await engine.sendAsRefreshEnded()
        #expect(try store.sendableAddresses() == before)
    }
}

extension MailStore {
    /// A message's stored body parts in order; empty if it has none. The app reads them with the thread
    /// (`MailStore.threadMessages(id:)`); these tests read one message's.
    fileprivate func bodyParts(messageID: String) throws -> [MessagePart] {
        try reader.read { db in try Self.fetchBodyParts(messageID, db) }
    }
}
