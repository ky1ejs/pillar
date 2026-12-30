import Foundation
import GRDB
import PillarStore
import Synchronization
import Testing
@testable import PillarSync

@Suite(.timeLimit(.minutes(10)))
struct OfflineJourneyTests {
    private static let account = "fixture"
    private static let threads = ["t-archive", "t-trash", "t-label", "t-snooze"]
    private static let now = Date(timeIntervalSince1970: 1_900_000_000)
    private static let returnAt = now.addingTimeInterval(3600)

    @Test func allFiveOfflineActionsSurviveReopeningAndReachAnotherClientOnce() async throws {
        // Match the priority of the app's callers when opening and closing the on-disk GRDB pool.
        try await Task(priority: .userInitiated) {
            let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let url = folder.appending(path: "Mail.sqlite")
            let gmail = Self.mailbox()
            let service = FixtureSnoozeService()
            await service.setSchedules([:])
            let observerClient = gmail.client()
            let observerStore = try MailStore.inMemory()
            let observer = Self.engine(observerClient, observerStore, service: service)
            try await Self.sync(observer)
            #expect(try observerStore.inboxStates(threadIDs: Self.threads) == Dictionary(
                uniqueKeysWithValues: Self.threads.map { ($0, true) }))
            let outgoing = MailSenderTests.mail(from: FakeGmail.me, inReplyTo: "<m-label@mail.example.com>")

            do {
                let store = try MailStore(url: url)
                let client = gmail.client()
                let writer = Self.engine(client, store, service: service)
                try await Self.sync(writer)
                await writer.sendAsRefreshEnded()
                gmail.clearCalls()
                gmail.goOffline()
                await service.setOffline(true)

                try await writer.archive(threadID: "t-archive", accountID: Self.account)
                try await writer.trash(threadID: "t-trash", accountID: Self.account)
                try await writer.setLabel(threadID: "t-label", accountID: Self.account, labelID: "Label_1", add: true)
                try await writer.setSnooze(threadID: "t-snooze", accountID: Self.account, returnAt: Self.returnAt)
                let sender = MailSenders.gmail(client: client, store: store, syncer: writer)
                #expect(try await sender.send(outgoing, threadID: "t-label") == .queued)
                try await Self.expectQueued(in: store, draftID: outgoing.draftID)

                await writer.waitForArchiveDelivery()
                await writer.waitForOutgoingReplay()
                #expect(gmail.calls.isEmpty)
                #expect(gmail.received.isEmpty)
                #expect(await service.requests.isEmpty)
                await writer.cancel()
                await writer.waitForRedecode()
                let pool = try #require(store.reader as? DatabasePool)
                try pool.close()
            }

            let reopened = try MailStore(url: url)
            try await Self.expectQueued(in: reopened, draftID: outgoing.draftID)
            let restarted = SyncEngine(client: gmail.client(), store: reopened, accountID: { Self.account },
                                       archiveNow: { Self.now.addingTimeInterval(60) }, snoozeService: service)
            gmail.goOnline()
            await service.setOffline(false)
            try await Self.sync(restarted)
            try await Self.sync(observer)
            #expect(try reopened.pendingArchives(accountID: Self.account).isEmpty)
            #expect(try reopened.outgoingOutcome(draftID: outgoing.draftID) == .delivered)
            try await Self.expectRemoteState(observerClient, observerStore)
            try await Self.expectOneDelivery(gmail, service: service)

            try await Self.sync(restarted)
            try await Self.sync(observer)
            try await Self.expectRemoteState(observerClient, observerStore)
            try await Self.expectOneDelivery(gmail, service: service)
            await restarted.cancel()
            await restarted.waitForRedecode()
            let pool = try #require(reopened.reader as? DatabasePool)
            try pool.close()
            await observer.cancel()
        }.value
    }

    @Test func onlyTheSchedulerWaitsDuringServiceOutage() async throws {
        let gmail = Self.mailbox()
        let service = FixtureSnoozeService()
        await service.setSchedules([:])
        let client = gmail.client()
        let store = try MailStore.inMemory()
        let clock = Mutex(Self.now)
        let writer = SyncEngine(client: client, store: store, accountID: { Self.account },
                                archiveNow: { clock.withLock { $0 } }, snoozeService: service)
        try await Self.sync(writer)
        await writer.sendAsRefreshEnded()
        await service.setOffline(true)

        let cached = try await Self.messages("t-archive", in: store)
        #expect(cached.first?.bodyParts.first?.text == "Text of m-archive")
        try await writer.setSnooze(threadID: "t-snooze", accountID: Self.account, returnAt: Self.returnAt)
        await writer.waitForArchiveDelivery()
        await writer.waitForSnoozeDelivery()
        let owed = try #require(store.snoozeServiceIntents(accountID: Self.account).first)
        #expect(!owed.serviceDelivered)
        let retry = try #require(owed.retryAt)

        try await writer.archive(threadID: "t-archive", accountID: Self.account)
        try await writer.trash(threadID: "t-trash", accountID: Self.account)
        try await writer.setLabel(threadID: "t-label", accountID: Self.account, labelID: "Label_1", add: true)
        let sender = MailSenders.gmail(client: client, store: store, syncer: writer)
        let outgoing = MailSenderTests.mail(from: FakeGmail.me, inReplyTo: "<m-label@mail.example.com>")
        guard case .sent = try await sender.send(outgoing, threadID: "t-label") else {
            Issue.record("Gmail should accept a send during a scheduler outage")
            return
        }
        try await Self.sync(writer)
        #expect(try store.pendingArchives(accountID: Self.account).isEmpty)
        #expect(try store.snoozeServiceIntents(accountID: Self.account).first?.serviceDelivered == false)
        let observerClient = gmail.client()
        let observerStore = try MailStore.inMemory()
        let observer = Self.engine(observerClient, observerStore, service: service)
        try await Self.sync(observer)
        let schedule = MailStore.snoozeReturnTime(threadID: "t-snooze", accountID: Self.account)
        var unavailable = schedule.values(in: observerStore.reader).makeAsyncIterator()
        #expect(try await unavailable.next() == .some(nil))

        await service.setOffline(false)
        clock.withLock { $0 = retry }
        try await Self.sync(writer)
        try await Self.sync(observer)
        try await Self.expectRemoteState(observerClient, observerStore)
        #expect(await service.requests == [
            .init(threadID: "t-snooze", returnAt: Self.returnAt),
            .init(threadID: "t-snooze", returnAt: Self.returnAt),
        ])
        #expect(gmail.calls.filter { $0.path == "threads/t-snooze/modify" }.count == 1)
        #expect(gmail.received.count == 1)
        await writer.cancel()
        await observer.cancel()
    }

    private static func mailbox() -> FakeGmail {
        let gmail = FakeGmail()
        for threadID in threads {
            gmail.add("m-" + threadID.dropFirst(2), thread: threadID, minutes: 0)
        }
        return gmail
    }

    private static func engine(_ client: GmailClient, _ store: MailStore, service: FixtureSnoozeService) -> SyncEngine {
        SyncEngine(client: client, store: store, accountID: { account }, archiveNow: { now }, snoozeService: service)
    }

    private static func sync(_ engine: SyncEngine) async throws {
        try await engine.sync()
        await engine.waitForArchiveDelivery()
        await engine.waitForOutgoingReplay()
        await engine.waitForSnoozeDelivery()
    }

    private static func messages(_ threadID: String, in store: MailStore) async throws -> [ThreadMessage] {
        var values = MailStore.threadMessages(id: threadID).values(in: store.reader).makeAsyncIterator()
        return try #require(try await values.next())
    }

    private static func expectQueued(in store: MailStore, draftID: UUID) async throws {
        #expect(try store.inboxStates(threadIDs: threads) == [
            "t-archive": false, "t-trash": false, "t-label": true, "t-snooze": false,
        ])
        #expect(try await messages("t-trash", in: store).isEmpty)
        #expect(try await messages("t-label", in: store).first?.message.labelIDs.contains("Label_1") == true)
        let queue = try store.pendingArchives(accountID: account)
        #expect(queue.map(\.threadID) == threads)
        #expect(queue.map(\.messageIDs) == [["m-archive"], ["m-trash"], ["m-label"], ["m-snooze"]])
        // The scheduler's delivery intent is ready only after Gmail applies the edit. The list reads this time immediately.
        var times = MailStore.snoozeReturnTime(threadID: "t-snooze", accountID: account)
            .values(in: store.reader).makeAsyncIterator()
        #expect(try await times.next() == .some(returnAt))
        #expect(try store.outgoingOutcome(draftID: draftID) == .queued)
    }

    private static func expectRemoteState(_ client: GmailClient, _ store: MailStore) async throws {
        // Read through a separate Gmail client for labels the local inbox intentionally hides.
        let archived = try await client.thread(id: "t-archive")
        #expect(archived.messages?.first?.labelIds?.contains(Label.inboxID) == false)
        let trashed = try await client.thread(id: "t-trash")
        #expect(trashed.messages?.first?.labelIds?.contains(Label.trashID) == true)
        let snoozed = try await client.thread(id: "t-snooze")
        #expect(snoozed.messages?.first?.labelIds?.contains("Label_2") == true)
        #expect(snoozed.messages?.first?.labelIds?.contains(Label.inboxID) == false)

        let thread = try await messages("t-label", in: store)
        #expect(thread.first?.message.labelIDs.contains("Label_1") == true)
        let sent = thread.filter { $0.message.labelIDs.contains("SENT") }
        #expect(sent.map(\.id) == ["sent-1"])
        #expect(sent.first?.message.headers.subject == "Lunch on Friday")
        #expect(sent.first?.bodyParts.first?.text?.contains("Noon works.") == true)

        var times = MailStore.snoozeReturnTime(threadID: "t-snooze", accountID: account)
            .values(in: store.reader).makeAsyncIterator()
        #expect(try await times.next() == .some(returnAt))
    }

    private static func expectOneDelivery(_ gmail: FakeGmail, service: FixtureSnoozeService) async throws {
        let mutations = gmail.calls.filter { $0.method == "POST" }
        #expect(mutations.map(\.path).sorted() == [
            "labels", "messages/batchModify", "messages/batchModify", "messages/m-trash/trash",
            "messages/send", "threads/t-snooze/modify",
        ])
        let batches = try mutations.filter { $0.path == "messages/batchModify" }.map { call in
            let body = try #require(call.body)
            return try #require(JSONSerialization.jsonObject(with: body) as? [String: [String]])
        }
        #expect(batches.map { $0["ids"] } == [["m-archive"], ["m-label"]])
        #expect(gmail.received.count == 1)
        #expect(await service.requests == [.init(threadID: "t-snooze", returnAt: returnAt)])
    }
}
