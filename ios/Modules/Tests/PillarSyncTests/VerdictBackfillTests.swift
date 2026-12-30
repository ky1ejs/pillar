import Foundation
import GRDB
import PillarStore
import Synchronization
import Testing
@testable import PillarSync

/// Decision 0132: after a sync, the DMARC verdicts of inbox mail stored before the app read them are read in the
/// background, with no thread opened.
@Suite(.timeLimit(.minutes(10)))
struct VerdictBackfillTests {
    private static let news = EmailAddress(name: "Gazette", address: "news@gazette.example.com")
    private static let pass = "mx.google.com; dmarc=pass header.from=gazette.example.com"

    /// Runs `body` at `.userInitiated`, the priority of GRDB's queues and of the backfill (decision 0065).
    private func atUserInitiatedPriority(_ body: @escaping @Sendable () async throws -> Void) async throws {
        try await Task.detached(priority: .userInitiated, operation: body).value
    }

    /// A store holding what `gmail` has, synced and then left as the "sender domains" migration left older mail: with
    /// no verdicts. The fake's record of calls starts empty.
    private func olderStore(_ gmail: FakeGmail) async throws -> MailStore {
        let store = try MailStore.inMemory()
        let engine = SyncEngine(client: gmail.client(), store: store)
        try await engine.sync()
        await engine.sendAsRefreshEnded()
        try await forgetVerdicts(store)
        gmail.clearCalls()
        return store
    }

    private func forgetVerdicts(_ store: MailStore) async throws {
        // An in-memory store reads through its own writer.
        let writer = try #require(store.reader as? any DatabaseWriter)
        try await writer.write { try $0.execute(sql: "UPDATE message SET dmarcVerdict = NULL") }
    }

    /// Adds `count` inbox mails that pass, one a thread, and returns their ids newest first.
    @discardableResult
    private func addInbox(_ count: Int, to gmail: FakeGmail) -> [String] {
        (1...count).reversed().map { index in
            gmail.add("m\(index)", thread: "t\(index)", minutes: index, from: Self.news)
            gmail.setAuthenticationResults([Self.pass], of: "m\(index)")
            return "m\(index)"
        }
    }

    /// The messages asked for their verdict, in order.
    private func asked(_ gmail: FakeGmail) -> [String] {
        gmail.calls.filter { $0.query["metadataHeaders"] == "Authentication-Results" }
            .map { $0.path.replacingOccurrences(of: "messages/", with: "") }
    }

    /// Each stored message's verdict as the column holds it, without those that have none.
    private func verdicts(_ store: MailStore) throws -> [String: String] {
        try store.reader.read { db in
            Dictionary(uniqueKeysWithValues: try Row.fetchAll(
                db, sql: "SELECT id, dmarcVerdict FROM message WHERE dmarcVerdict IS NOT NULL")
                .map { ($0["id"] as String, $0["dmarcVerdict"] as String) })
        }
    }

    // MARK: What is asked

    /// Every message an inbox thread shows is asked for its header alone, and its verdict stored; mail out of the
    /// inbox and a trashed reply aren't. A message with no such header is stored as unknown, so a second sync asks
    /// nothing.
    @Test func aSyncReadsEachVerdictTheInboxOwesOnce() async throws {
        try await atUserInitiatedPriority {
            let gmail = FakeGmail()
            gmail.add("m1", thread: "t1", minutes: 1, from: Self.news)
            gmail.add("m2", thread: "t1", minutes: 2, from: Self.news)
            gmail.add("trashed", thread: "t1", minutes: 3, from: Self.news, labels: [Label.trashID])
            gmail.add("m3", thread: "t2", minutes: 4, from: Self.news)
            gmail.add("archived", thread: "t3", minutes: 5, from: Self.news)
            gmail.setAuthenticationResults([Self.pass], of: "m1")
            gmail.setAuthenticationResults(["mx.google.com; dmarc=fail header.from=gazette.example.com"], of: "m2")
            let store = try await olderStore(gmail)
            gmail.archive(thread: "t3")
            let engine = SyncEngine(client: gmail.client(), store: store)

            #expect(try await engine.sync() == .incremental)
            await engine.waitForVerdictBackfill()

            #expect(asked(gmail).sorted() == ["m1", "m2", "m3"])
            #expect(gmail.calls.filter { $0.path.hasPrefix("messages/") }.allSatisfy {
                $0.query == ["format": "metadata", "metadataHeaders": "Authentication-Results"]
            })
            #expect(try verdicts(store) == ["m1": "pass", "m2": "notPass", "m3": "unknown"])

            gmail.clearCalls()
            try await engine.sync()
            await engine.waitForVerdictBackfill()
            #expect(asked(gmail).isEmpty)
        }
    }

    @Test func aRunWithNothingOwedAsksNothing() async throws {
        try await atUserInitiatedPriority {
            let gmail = FakeGmail()
            addInbox(3, to: gmail)
            let store = try await olderStore(gmail)
            let backfill = VerdictBackfill(client: gmail.client(), store: store)
            #expect(try await backfill.run() == .init(stored: 3))
            gmail.clearCalls()

            #expect(try await backfill.run() == .init())
            #expect(gmail.calls.isEmpty)
        }
    }

    /// Newest first across pages, with a wait after each full page. A message whose verdict was stored during the
    /// wait, as opening its thread does, isn't asked for.
    @Test func pagesGoNewestFirstWithAPauseBetweenThem() async throws {
        try await atUserInitiatedPriority {
            let gmail = FakeGmail()
            let ids = addInbox(5, to: gmail)
            let store = try await olderStore(gmail)
            let pauses = Mutex<[Duration]>([])
            var backfill = VerdictBackfill(client: gmail.client(), store: store, width: 1, pageSize: 2)
            #expect(VerdictBackfill(client: gmail.client(), store: store).pageSize == 50)
            backfill.sleep = { duration in
                pauses.withLock { $0.append(duration) }
                try await ThreadFetcher(client: gmail.client(), store: store).fetchMissingVerdicts(threadID: "t3")
            }

            #expect(try await backfill.run() == .init(stored: 4))

            #expect(asked(gmail) == ids, "The third was asked for by the open, in the pause, and only by it")
            #expect(pauses.withLock { $0 } == [.seconds(20), .seconds(20)])
            #expect(try verdicts(store).count == 5)
        }
    }

    // MARK: Failures

    /// A message Gmail refuses or answers with nonsense keeps no verdict and is asked for again by the next run, which
    /// asks for no other; one Gmail no longer has is passed over. The rest go on.
    @Test func aFailedMessageIsLeftForTheNextRunAndAMissingOneIsPassedOver() async throws {
        try await atUserInitiatedPriority {
            let gmail = FakeGmail()
            addInbox(5, to: gmail)
            let store = try await olderStore(gmail)
            gmail.refuse("messages/m5", status: 400)
            gmail.delete("m4")
            // A 200 whose body is no message.
            gmail.refuse("messages/m3", status: 200)
            let backfill = VerdictBackfill(client: gmail.client(), store: store)

            #expect(try await backfill.run() == .init(stored: 2, skipped: 3))
            #expect(try verdicts(store) == ["m1": "pass", "m2": "pass"])

            gmail.clearCalls()
            #expect(try await backfill.run() == .init(stored: 2, skipped: 1))
            #expect(asked(gmail).sorted() == ["m3", "m4", "m5"])
            #expect(try verdicts(store) == ["m1": "pass", "m2": "pass", "m3": "pass", "m5": "pass"])
        }
    }

    /// A rate limit is waited out as the client does for any read. One that outlasts that ends the run, keeping what
    /// it read, and the next run carries on from there.
    @Test(arguments: [429, 403, 503])
    func aRateLimitOrServerErrorThatLastsEndsTheRunAndTheNextCarriesOn(status: Int) async throws {
        try await atUserInitiatedPriority {
            let gmail = FakeGmail()
            addInbox(4, to: gmail)
            let store = try await olderStore(gmail)
            let waits = SleepRecorder()
            let backfill = VerdictBackfill(client: gmail.client(sleep: waits.sleep), store: store, width: 1)

            gmail.fail("messages/m3", with: [status], reason: "rateLimitExceeded")
            gmail.fail("messages/m2", with: Array(repeating: status, count: 5), reason: "rateLimitExceeded")
            #expect(try await backfill.run() == .init(stored: 2, stoppedEarly: true))
            #expect(asked(gmail) == ["m4", "m3", "m3", "m2", "m2", "m2", "m2", "m2"])
            #expect(waits.delays == [1, 1, 2, 4, 8].map { .seconds($0) })
            #expect(try verdicts(store) == ["m4": "pass", "m3": "pass"])

            gmail.clearCalls()
            #expect(try await backfill.run() == .init(stored: 2))
            #expect(asked(gmail) == ["m2", "m1"])
        }
    }

    /// Offline, the sync fails and no run starts. A connection lost after the sync ends the run at once. Neither stores
    /// anything, and the sync after the connection is back reads every verdict.
    @Test func offlineNothingIsAskedAndTheNextSyncReadsThem() async throws {
        try await atUserInitiatedPriority {
            let gmail = FakeGmail()
            let ids = addInbox(6, to: gmail)
            let store = try await olderStore(gmail)
            let engine = SyncEngine(client: gmail.client(), store: store)

            gmail.goOffline()
            await #expect(throws: URLError.self) { try await engine.sync() }
            await engine.waitForVerdictBackfill()
            #expect(gmail.calls.isEmpty)

            gmail.goOffline(paths: Set(ids.map { "messages/\($0)" }))
            try await engine.sync()
            await engine.waitForVerdictBackfill()
            #expect(asked(gmail).isEmpty)
            #expect(try verdicts(store).isEmpty)

            gmail.goOnline()
            try await engine.sync()
            await engine.waitForVerdictBackfill()
            #expect(asked(gmail).sorted() == ids.sorted())
            #expect(try verdicts(store).count == 6)
        }
    }

    // MARK: What the app is told (decision 0157)

    /// Each time the app is told that the inbox may hold newly verified mail, with how many verdicts the store then has.
    private final class Told: Sendable {
        private let counts = Mutex<[Int]>([])
        var all: [Int] { counts.withLock { $0 } }

        func note(_ store: MailStore) -> @Sendable () -> Void {
            { [self] in
                let count = try? store.reader.read {
                    try Int.fetchOne($0, sql: "SELECT count(*) FROM message WHERE dmarcVerdict IS NOT NULL")
                }
                counts.withLock { $0.append((count ?? nil) ?? -1) }
            }
        }
    }

    /// After the first sync's own verdicts, and again once the account's own addresses are in. A later sync tells once,
    /// and one that fails doesn't.
    @Test func eachSyncTellsTheAppAndSoDoTheFirstOwnAddresses() async throws {
        try await atUserInitiatedPriority {
            let gmail = FakeGmail(), told = Told(), store = try MailStore.inMemory()
            addInbox(3, to: gmail)
            let engine = SyncEngine(client: gmail.client(), store: store, onVerifiedMail: told.note(store))
            try await engine.sync()
            await engine.sendAsRefreshEnded()
            await engine.waitForVerdictBackfill()
            #expect(told.all == [3, 3])

            try await engine.sync()
            await engine.sendAsRefreshEnded()
            await engine.waitForVerdictBackfill()
            #expect(told.all == [3, 3, 3])

            gmail.goOffline()
            await #expect(throws: URLError.self) { try await engine.sync() }
            #expect(told.all.count == 3)
        }
    }

    /// After the sync, and after each page of older verdicts is stored, not at the run's end. A page that stored none
    /// tells nothing.
    @Test func eachPageOfOlderVerdictsTellsTheApp() async throws {
        try await atUserInitiatedPriority {
            let gmail = FakeGmail(), told = Told()
            addInbox(5, to: gmail)
            let store = try await olderStore(gmail)
            var backfill = VerdictBackfill(client: gmail.client(), store: store, pageSize: 2)
            backfill.sleep = { _ in }
            backfill.onStored = told.note(store)
            #expect(try await backfill.run().stored == 5)
            #expect(told.all == [2, 4, 5])
            #expect(try await backfill.run().stored == 0)
            #expect(told.all.count == 3)

            try await forgetVerdicts(store)
            let engine = SyncEngine(client: gmail.client(), store: store, onVerifiedMail: told.note(store))
            try await engine.sync()
            await engine.waitForVerdictBackfill()
            #expect(told.all == [2, 4, 5, 0, 5])
        }
    }

    /// Opening a thread tells the app only when it stored a verdict.
    @Test func anOpenThatStoresAVerdictTellsTheApp() async throws {
        try await atUserInitiatedPriority {
            let gmail = FakeGmail(), told = Told()
            addInbox(2, to: gmail)
            let store = try await olderStore(gmail)
            let fetcher = ThreadFetcher(client: gmail.client(), store: store, onVerifiedMail: told.note(store))
            try await fetcher.fetchMissingVerdicts(threadID: "t1")
            #expect(told.all == [1])
            try await fetcher.fetchMissingVerdicts(threadID: "t1")
            gmail.goOffline()
            await #expect(throws: URLError.self) { try await fetcher.fetchMissingVerdicts(threadID: "t2") }
            #expect(told.all == [1])
        }
    }

    // MARK: Beside the app's other work

    @Test func atMostFourAreAskedAtOnce() async throws {
        try await atUserInitiatedPriority {
            let gmail = FakeGmail()
            let ids = addInbox(7, to: gmail)
            let store = try await olderStore(gmail)
            let holds = ids.map { gmail.hold("messages/\($0)") }
            defer { holds.forEach { $0.open() } }
            let engine = SyncEngine(client: gmail.client(), store: store)

            try await engine.sync()
            for hold in holds.prefix(4) { await hold.arrived() }
            for index in 4..<holds.count {
                // Long enough for one request too many to arrive.
                try await Task.sleep(for: .milliseconds(100))
                #expect(asked(gmail).count == index)
                holds[index - 4].open()
                await holds[index].arrived()
            }
            holds.forEach { $0.open() }
            await engine.waitForVerdictBackfill()
            #expect(asked(gmail).sorted() == ids.sorted())
        }
    }

    /// Sign-out while four answers are on their way: none is stored, even with the store not yet erased, and no other
    /// message is asked for.
    @Test func signOutStopsItWithNothingStoredAfterwards() async throws {
        try await atUserInitiatedPriority {
            let gmail = FakeGmail()
            let ids = addInbox(7, to: gmail)
            let store = try await olderStore(gmail)
            let holds = ids.prefix(4).map { gmail.hold("messages/\($0)") }
            defer { holds.forEach { $0.open() } }
            let engine = SyncEngine(client: gmail.client(), store: store)

            try await engine.sync()
            for hold in holds { await hold.arrived() }
            await engine.cancel()
            holds.forEach { $0.open() }
            await engine.waitForVerdictBackfill()

            #expect(asked(gmail).sorted() == ids.prefix(4).sorted())
            #expect(try verdicts(store).isEmpty)
            try store.eraseAll()
            #expect(try await store.reader.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM message") } == 0)
        }
    }

    /// Sign-out during a pause ends the run there.
    @Test func cancellingDuringAPauseEndsTheRun() async throws {
        try await atUserInitiatedPriority {
            let gmail = FakeGmail()
            addInbox(4, to: gmail)
            let store = try await olderStore(gmail)
            let paused = AsyncStream<Void>.makeStream()
            var backfill = VerdictBackfill(client: gmail.client(), store: store, pageSize: 2)
            // Far longer than the app's pause: however slowly the test runs, only the cancellation ends it.
            backfill.sleep = { _ in
                paused.continuation.yield()
                try await Task.sleep(for: .seconds(3600))
            }
            let run = Task(priority: .userInitiated) { [backfill] in try await backfill.run() }
            for await _ in paused.stream { break }
            run.cancel()
            try await wait(for: "the cancelled run to end", toEnd: { _ = try? await run.value })
            await #expect(throws: CancellationError.self) { try await run.value }
            #expect(asked(gmail).sorted() == ["m3", "m4"])
        }
    }

    /// With every one of its requests stuck, a sync finishes and stores new mail, and an opened thread reads its own
    /// verdict. The first run then ends on a lost connection, and the run the second sync asked for reads what is left.
    @Test func aStuckBackfillHoldsUpNeitherASyncNorAnOpenThread() async throws {
        try await atUserInitiatedPriority {
            let gmail = FakeGmail()
            let ids = addInbox(5, to: gmail)
            let store = try await olderStore(gmail)
            gmail.dropAnswer("messages/m5")
            let holds = ids.prefix(4).map { gmail.hold("messages/\($0)") }
            defer { holds.forEach { $0.open() } }
            let engine = SyncEngine(client: gmail.client(), store: store)
            try await engine.sync()
            for hold in holds { await hold.arrived() }

            gmail.add("new", thread: "t-new", minutes: 9, from: Self.news)
            try await engine.sync()
            #expect(try store.inboxThreadIDs().contains("t-new"))
            try await ThreadFetcher(client: gmail.client(), store: store).fetchMissingVerdicts(threadID: "t1")
            #expect(try verdicts(store) == ["new": "unknown", "m1": "pass"])

            holds.forEach { $0.open() }
            await engine.waitForVerdictBackfill()
            #expect(asked(gmail).filter { $0 == "m5" }.count == 2)
            #expect(try verdicts(store).count == 6)
        }
    }
}
