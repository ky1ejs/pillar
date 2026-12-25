import Foundation
import GRDB
import PillarStore
import Synchronization
import Testing
@testable import PillarSync

private actor FixtureSnoozeService: SnoozeService {
    struct Request: Equatable {
        let threadID: String
        let returnAt: Date?
    }

    var isOffline = false
    private(set) var requests: [Request] = []
    private var pending: [String: Date] = [:]

    func setOffline(_ offline: Bool) {
        isOffline = offline
    }

    func deliverSnooze(threadID: String, returnAt: Date?) throws {
        requests.append(Request(threadID: threadID, returnAt: returnAt))
        if isOffline { throw URLError(.notConnectedToInternet) }
        pending[threadID] = returnAt
    }

    func scheduledSnoozeThreads() throws -> Set<String> {
        if isOffline { throw URLError(.notConnectedToInternet) }
        return Set(pending.keys)
    }
}

@Suite(.timeLimit(.minutes(1)))
struct SnoozeTests {
    @Test func offlineIntentSurvivesReopeningTheStoreAndIgnoresStaleGmailData() async throws {
        // GRDB's pool can hand a connection back at the test's priority. Match the app's store callers.
        try await Task.detached(priority: .userInitiated) {
            let gmail = FakeGmail()
            gmail.add("m1", thread: "t1", minutes: 1)
            let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let url = directory.appending(path: "mail.sqlite")
            let service = FixtureSnoozeService()
            let returnAt = Date(timeIntervalSince1970: 1_790_000_000)
            gmail.goOffline(paths: ["threads/t1/modify"])

            do {
                let store = try MailStore(url: url)
                let engine = SyncEngine(client: gmail.client(), store: store, accountID: { "fixture" },
                                        archiveNow: { returnAt.addingTimeInterval(-60) }, snoozeService: service)
                try await engine.sync()
                try await engine.setSnooze(threadID: "t1", accountID: "fixture", returnAt: returnAt)
                try await engine.setSnooze(threadID: "t1", accountID: "fixture", returnAt: returnAt)
                await engine.waitForArchiveDelivery()
                let edits = try store.pendingArchives(accountID: "fixture")
                #expect(edits.count == 1)
                #expect(edits.first?.retryAt != nil)
                #expect(await service.requests.isEmpty)
                try await engine.sync()
                #expect(gmail.labels(inThread: "t1")["m1"]?.contains(Label.inboxID) == true)
                #expect(try store.inboxStates(threadIDs: ["t1"]) == ["t1": false])
                await engine.waitForArchiveDelivery()
                await engine.waitForSnoozeDelivery()
                await engine.cancel()
                await engine.waitForRedecode()
                // Cancelled tasks can retain the store. Close its connections before simulating a restart.
                let pool = try #require(store.reader as? DatabasePool)
                try pool.close()
            }

            gmail.goOnline()
            let reopened = try MailStore(url: url)
            let restarted = SyncEngine(client: gmail.client(), store: reopened, accountID: { "fixture" },
                                       archiveNow: { returnAt.addingTimeInterval(600) }, snoozeService: service)
            let observation = MailStore.snoozeReturnTime(threadID: "t1", accountID: "fixture")
            var times = observation.values(in: reopened.reader).makeAsyncIterator()
            #expect(try await times.next() == .some(returnAt))
            try await restarted.sync()
            await restarted.waitForArchiveDelivery()
            await restarted.waitForSnoozeDelivery()
            #expect(await service.requests == [.init(threadID: "t1", returnAt: returnAt)])
            #expect(try reopened.snoozeServiceIntents(accountID: "fixture").first?.serviceDelivered == true)
            await restarted.cancel()
        }.value
    }

    @Test func retriesServiceIndependentlyAndRestoresInboxOnCancellation() async throws {
        let gmail = FakeGmail()
        gmail.add("m1", thread: "t1", minutes: 1)
        gmail.add("m2", thread: "t2", minutes: 2)
        let store = try MailStore.inMemory()
        let service = FixtureSnoozeService()
        let clock = Mutex(Date(timeIntervalSince1970: 1_790_000_000))
        let engine = SyncEngine(client: gmail.client(), store: store, accountID: { "fixture" },
                                archiveNow: { clock.withLock { $0 } }, snoozeService: service)
        try await engine.sync()
        await service.setOffline(true)
        let heldGmail = gmail.hold("threads/t1/modify")
        defer { heldGmail.open() }
        let returnAt = clock.withLock { $0.addingTimeInterval(3600) }

        var observation = MailStore.snoozeReturnTime(threadID: "t1", accountID: "fixture")
            .values(in: store.reader).makeAsyncIterator()
        #expect(try await observation.next() == .some(nil))
        try await engine.setSnooze(threadID: "t1", accountID: "fixture", returnAt: returnAt)
        await heldGmail.arrived()
        #expect(try store.inboxStates(threadIDs: ["t1"]) == ["t1": false])
        #expect(try await observation.next() == .some(returnAt))
        #expect(await service.requests.isEmpty)

        heldGmail.open()
        await engine.waitForArchiveDelivery()
        await engine.waitForSnoozeDelivery()
        #expect(await service.requests == [.init(threadID: "t1", returnAt: returnAt)])
        #expect(gmail.labels(inThread: "t1")["m1"]?.contains("Label_2") == true)
        #expect(try store.snoozeServiceIntents(accountID: "fixture").first?.retryAt != nil)
        try await engine.archive(threadID: "t2", accountID: "fixture")
        await engine.waitForArchiveDelivery()
        #expect(gmail.labels(inThread: "t2")["m2"]?.contains(Label.inboxID) == false)

        await service.setOffline(false)
        clock.withLock { $0 = $0.addingTimeInterval(6) }
        try await engine.sync()
        await engine.waitForSnoozeDelivery()
        #expect(await service.requests == [
            .init(threadID: "t1", returnAt: returnAt), .init(threadID: "t1", returnAt: returnAt),
        ])

        try await engine.setSnooze(threadID: "t1", accountID: "fixture", returnAt: nil)
        #expect(try store.inboxStates(threadIDs: ["t1"]) == ["t1": true])
        var cancellation = try await observation.next()
        while let observed = cancellation, observed != nil {
            cancellation = try await observation.next()
        }
        #expect(cancellation == .some(nil))
        await engine.waitForArchiveDelivery()
        await engine.waitForSnoozeDelivery()
        #expect(await service.requests.last == .init(threadID: "t1", returnAt: nil))
        #expect(gmail.labels(inThread: "t1")["m1"]?.contains("Label_2") == false)
        #expect(try store.snoozeServiceIntents(accountID: "fixture").isEmpty)
        await engine.cancel()
    }
}
