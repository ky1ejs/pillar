import Foundation
import GRDB
import PillarStore
import Synchronization
import Testing
@testable import PillarSync

actor FixtureSnoozeService: SnoozeService {
    struct Request: Equatable {
        let threadID: String
        let returnAt: Date?
    }

    var isOffline = false
    var statusIsOffline = false
    private(set) var statusChecks = 0
    private(set) var requests: [Request] = []
    private var pending: [String: Date] = [:]
    private var heldCancellation: String?
    private var reportsCancellations = true
    private var scheduleApplied: Bool? = true

    private var snapshotsEnabled = false
    private var snapshotHold: Hold?

    func setSchedules(_ schedules: [String: Date], hold: Hold? = nil) {
        pending = schedules
        snapshotsEnabled = true
        snapshotHold = hold
    }

    func snoozeSchedules() async throws -> SnoozeSchedules? {
        guard snapshotsEnabled else { return nil }
        if isOffline { throw URLError(.notConnectedToInternet) }
        let snapshot = SnoozeSchedules(returnTimes: pending, cancellingThreadIDs: [])
        let hold = snapshotHold
        snapshotHold = nil
        await hold?.waitForRelease()
        return snapshot
    }

    func holdCancellation(_ threadID: String, reportsCancellations: Bool) {
        heldCancellation = threadID
        self.reportsCancellations = reportsCancellations
    }

    func finishCancellation() {
        heldCancellation = nil
        reportsCancellations = true
    }

    func setOffline(_ offline: Bool) {
        isOffline = offline
    }

    func deliverSnooze(threadID: String, returnAt: Date?) throws {
        requests.append(Request(threadID: threadID, returnAt: returnAt))
        if isOffline { throw URLError(.notConnectedToInternet) }
        pending[threadID] = returnAt
    }

    func setScheduleApplied(_ applied: Bool?) { scheduleApplied = applied }

    func hasAppliedSnooze(threadID: String, returnAt: Date) -> Bool? {
        guard pending[threadID] == returnAt else { return false }
        return scheduleApplied
    }

    func setStatusOffline() { statusIsOffline = true }

    func returnThread(_ threadID: String) {
        pending[threadID] = nil
        statusIsOffline = false
    }

    func hasPendingSnoozeWork(threadID: String, cancelling: Bool) throws -> Bool? {
        statusChecks += 1
        if isOffline || statusIsOffline { throw URLError(.notConnectedToInternet) }
        if cancelling, !reportsCancellations { return nil }
        return pending[threadID] != nil || (cancelling && heldCancellation == threadID)
    }
}

@Suite(.timeLimit(.minutes(10)))
struct SnoozeTests {
    @Test func remoteSchedulesMergeInOrderWithoutRevivingAnEditedConversation() async throws {
        let gmail = FakeGmail()
        gmail.add("m1", thread: "t1", minutes: 1)
        let store = try MailStore.inMemory()
        let engine = SyncEngine(client: gmail.client(), store: store)
        try await engine.sync()
        let account = "fixture"
        let early = Date(timeIntervalSince1970: 1_900_000_000)
        let middle = early.addingTimeInterval(3600)
        let late = middle.addingTimeInterval(3600)

        try store.reconcileSnoozeSchedules(accountID: account, returnTimes: ["t1": early, "t2": middle],
                                           cancellingThreadIDs: [])
        let observation = MailStore.snoozedConversations(accountID: account)
        var snapshots = observation.values(in: store.reader).makeAsyncIterator()
        let imported = try #require(try await snapshots.next())
        #expect(imported.map(\.id) == ["t1", "t2"])
        #expect(imported.map(\.returnAt) == [early, middle])
        #expect(imported[1].subject == nil, "A remote schedule can arrive before the corresponding mail")

        try store.reconcileSnoozeSchedules(accountID: account, returnTimes: ["t1": late, "t2": middle],
                                           cancellingThreadIDs: [])
        var afterRemoteEdit = observation.values(in: store.reader).makeAsyncIterator()
        let rescheduledRemotely = try #require(try await afterRemoteEdit.next())
        #expect(rescheduledRemotely.map(\.id) == ["t2", "t1"])

        _ = try store.queueSnooze(threadID: "t1", accountID: account, returnAt: early)
        // A read begun before the local edit may still contain the old time when it finishes.
        try store.reconcileSnoozeSchedules(accountID: account, returnTimes: ["t1": late, "t2": middle],
                                           cancellingThreadIDs: [])
        var afterReschedule = observation.values(in: store.reader).makeAsyncIterator()
        let rescheduledLocally = try #require(try await afterReschedule.next())
        #expect(rescheduledLocally.map(\.returnAt) == [early, middle])
        #expect(try store.inboxStates(threadIDs: ["t1"]) == ["t1": false])

        _ = try store.queueSnooze(threadID: "t1", accountID: account, returnAt: nil)
        try store.reconcileSnoozeSchedules(accountID: account, returnTimes: ["t1": late],
                                           cancellingThreadIDs: ["t2"])
        var afterCancellation = observation.values(in: store.reader).makeAsyncIterator()
        #expect(try await afterCancellation.next()?.map(\.id) == ["t2"])
        #expect(try store.inboxStates(threadIDs: ["t1"]) == ["t1": true])
        #expect(try store.snoozeServiceIntents(accountID: account).first?.refreshOwed == false)

        try store.reconcileSnoozeSchedules(accountID: account, returnTimes: [:], cancellingThreadIDs: [])
        let refresh = try #require(store.snoozeServiceIntents(accountID: account).first)
        #expect(refresh.threadID == "t2")
        #expect(refresh.refreshOwed)
        await engine.cancel()
    }

    @Test func syncHydratesImportedSchedulesAndReconcilesRemoteChanges() async throws {
        let gmail = FakeGmail()
        gmail.add("m1", thread: "t1", minutes: 1, labels: [])
        gmail.add("m2", thread: "t2", minutes: 2, labels: [])
        gmail.add("m3", thread: "t3", minutes: 3)
        let hydration = gmail.hold("threads/t1")
        let store = try MailStore.inMemory()
        let service = FixtureSnoozeService()
        let now = Date(timeIntervalSince1970: 1_900_000_000)
        let first = now.addingTimeInterval(300)
        let revised = first.addingTimeInterval(300)
        let engine = SyncEngine(client: gmail.client(), store: store, accountID: { "fixture" },
                                archiveNow: { now }, snoozeService: service)

        await service.setSchedules(["t1": first, "t2": first])
        try await engine.sync()
        await hydration.arrived()
        #expect(try store.threadRows(ids: ["t1"]).isEmpty)
        try await engine.archive(threadID: "t3", accountID: "fixture")
        await engine.waitForArchiveDelivery()
        hydration.open()
        await engine.waitForSnoozeDelivery()
        #expect(try store.inboxStates(threadIDs: ["t3"]) == ["t3": false])
        #expect(try store.threadRows(ids: ["t1", "t2"]).count == 2)
        #expect(try store.snoozeServiceIntents(accountID: "fixture").map(\.returnAt) == [first, first])

        await service.setSchedules(["t1": revised, "t2": first])
        try await engine.sync()
        await engine.waitForSnoozeDelivery()
        #expect(try store.snoozeServiceIntents(accountID: "fixture").contains {
            $0.threadID == "t1" && $0.returnAt == revised
        })

        await service.setScheduleApplied(false)
        try await engine.setSnooze(threadID: "t2", accountID: "fixture", returnAt: revised)
        await engine.waitForArchiveDelivery()
        await engine.waitForSnoozeDelivery()
        #expect(try store.snoozeServiceIntents(accountID: "fixture").contains {
            $0.threadID == "t2" && $0.serviceDelivered && $0.needsScheduleRefresh
        })
        await service.setSchedules(["t1": revised, "t2": first])
        try await engine.sync()
        await engine.waitForSnoozeDelivery()
        #expect(try store.snoozeServiceIntents(accountID: "fixture").contains {
            $0.threadID == "t2" && $0.returnAt == first && !$0.needsScheduleRefresh
        })

        let delayed = Hold()
        await service.setSchedules(["t1": first, "t2": first], hold: delayed)
        try await engine.sync()
        await delayed.arrived()
        try await engine.setSnooze(threadID: "t1", accountID: "fixture", returnAt: nil)
        #expect(try store.inboxStates(threadIDs: ["t1"]) == ["t1": true])
        delayed.open()
        await engine.waitForArchiveDelivery()
        await engine.waitForSnoozeDelivery()

        let returning = Hold()
        await service.setSchedules([:], hold: returning)
        try await engine.sync()
        await returning.arrived()
        #expect(try store.inboxStates(threadIDs: ["t2"]) == ["t2": false])
        gmail.addLabels([Label.inboxID], to: "m2")
        returning.open()
        await engine.waitForSnoozeDelivery()
        #expect(try store.inboxStates(threadIDs: ["t1", "t2"]) == ["t1": true, "t2": true])
        #expect(try store.snoozeServiceIntents(accountID: "fixture").isEmpty)
        await engine.cancel()
    }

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

    @Test(arguments: [true, false])
    func retriesServiceIndependentlyAndRestoresInboxOnCancellation(existingLabel: Bool) async throws {
        let gmail = FakeGmail()
        if existingLabel { gmail.createLabel("Label_2", name: "Snoozed") }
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
        let heldLabelLookup = existingLabel ? nil : gmail.hold("labels")
        defer {
            heldLabelLookup?.open()
            heldGmail.open()
        }
        let returnAt = clock.withLock { $0.addingTimeInterval(3600) }

        var observation = MailStore.snoozeReturnTime(threadID: "t1", accountID: "fixture")
            .values(in: store.reader).makeAsyncIterator()
        #expect(try await observation.next() == .some(nil))
        try await engine.setSnooze(threadID: "t1", accountID: "fixture", returnAt: returnAt)
        if let heldLabelLookup {
            await heldLabelLookup.arrived()
        } else {
            await heldGmail.arrived()
        }
        #expect(try store.inboxStates(threadIDs: ["t1"]) == ["t1": false])
        #expect(try await observation.next() == .some(returnAt))
        #expect(await service.requests.isEmpty)

        let pendingLabel = existingLabel ? "Label_2" : Label.localSnoozedID
        #expect(try await storedLabels(in: store).contains(pendingLabel))
        let menuLabels = try await MailStore.userLabelCatalog.values(in: store.reader).first { _ in true }
        #expect(menuLabels?.contains { $0.id == pendingLabel && $0.name == "Snoozed" } == true)
        try await engine.bulkEdit(threadIDs: ["t1", "t2"], accountID: "fixture", edit: .label(id: pendingLabel, add: true))
        #expect(try store.pendingArchives(accountID: "fixture").allSatisfy(\.isSnooze))
        #expect(gmail.labels(inThread: "t2")["m2"]?.contains(pendingLabel) == false)
        try store.apply(SyncBatch(labelChanges: [
            LabelChange(messageID: "m1", added: [Label.inboxID], removed: [pendingLabel]),
        ]))
        try store.replaceLabels(existingLabel ? [Label(id: "Label_2", name: "Snoozed", kind: .user)] : [])
        #expect(try await storedLabels(in: store).contains(pendingLabel))
        #expect(try store.inboxStates(threadIDs: ["t1"]) == ["t1": false])

        if let heldLabelLookup {
            heldLabelLookup.open()
            await heldGmail.arrived()
        }
        heldGmail.open()
        await engine.waitForArchiveDelivery()
        await engine.waitForSnoozeDelivery()
        #expect(await service.requests == [.init(threadID: "t1", returnAt: returnAt)])
        #expect(gmail.labels(inThread: "t1")["m1"]?.contains("Label_2") == true)
        let deliveredLabels = try await storedLabels(in: store)
        #expect(deliveredLabels.contains("Label_2"))
        #expect(!deliveredLabels.contains(Label.localSnoozedID))
        try await engine.setLabel(threadID: "t1", accountID: "fixture", labelID: "Label_2", add: false)
        try await engine.bulkEdit(threadIDs: ["t1", "t2"], accountID: "fixture", edit: .label(id: "Label_2", add: false))
        await engine.waitForArchiveDelivery()
        #expect(try await storedLabels(in: store).contains("Label_2"))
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

        let heldCancellation = gmail.hold("threads/t1/modify")
        defer { heldCancellation.open() }
        try await engine.setSnooze(threadID: "t1", accountID: "fixture", returnAt: nil)
        await heldCancellation.arrived()
        #expect(try store.inboxStates(threadIDs: ["t1"]) == ["t1": true])
        #expect(try await !storedLabels(in: store).contains("Label_2"))
        try store.apply(SyncBatch(labelChanges: [
            LabelChange(messageID: "m1", added: ["Label_2"], removed: [Label.inboxID]),
        ]))
        #expect(try await !storedLabels(in: store).contains("Label_2"))
        #expect(try store.inboxStates(threadIDs: ["t1"]) == ["t1": true])
        heldCancellation.open()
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

    enum LaterEdit: CaseIterable { case none, archive, bulkArchive }

    @Test(arguments: [true, false], LaterEdit.allCases)
    func waitsForSchedulerCancellationBeforeRetiringTheInboxOverlay(
        reportsCancellations: Bool, laterEdit: LaterEdit
    ) async throws {
        let archiveAfterCancel = laterEdit != .none
        let gmail = FakeGmail()
        gmail.add("m1", thread: "t1", minutes: 1)
        gmail.add("m2", thread: "t2", minutes: 2)
        let store = try MailStore.inMemory()
        let service = FixtureSnoozeService()
        let engine = SyncEngine(client: gmail.client(), store: store, accountID: { "fixture" }, snoozeService: service)
        try await engine.sync()
        try await engine.setSnooze(threadID: "t1", accountID: "fixture", returnAt: Date.now.addingTimeInterval(3600))
        await engine.waitForArchiveDelivery()
        await engine.waitForSnoozeDelivery()

        await service.holdCancellation("t1", reportsCancellations: reportsCancellations)
        try await engine.setSnooze(threadID: "t1", accountID: "fixture", returnAt: nil)
        await engine.waitForArchiveDelivery()
        await engine.waitForSnoozeDelivery()
        let held = try #require(store.snoozeServiceIntents(accountID: "fixture").first)
        #expect(held.serviceDelivered)
        #expect(!held.refreshOwed)
        #expect((held.retryAt != nil) == reportsCancellations)

        switch laterEdit {
        case .none:
            break
        case .archive:
            try await engine.archive(threadID: "t1", accountID: "fixture")
        case .bulkArchive:
            try await engine.bulkEdit(threadIDs: ["t1", "t2"], accountID: "fixture", edit: .archive)
        }
        if archiveAfterCancel {
            #expect(try store.inboxStates(threadIDs: ["t1"]) == ["t1": false])
            await engine.waitForArchiveDelivery()
            #expect(gmail.labels(inThread: "t1")["m1"]?.contains(Label.inboxID) == false)
        }

        // The scheduler's earlier apply reached Gmail after the app's Gmail cancellation.
        gmail.addLabels(["Label_2"], to: "m1")
        gmail.removeLabels([Label.inboxID], from: "m1")
        try store.apply(SyncBatch(labelChanges: [
            LabelChange(messageID: "m1", added: ["Label_2"], removed: [Label.inboxID]),
        ]))
        #expect(try store.inboxStates(threadIDs: ["t1"]) == ["t1": !archiveAfterCancel])
        #expect(try await !storedLabels(in: store).contains("Label_2"))

        // Scheduler restores Gmail without a push. The current service settles via the worker's
        // timer. The older service settles on the next normal sync after it has been updated.
        gmail.addLabels([Label.inboxID], to: "m1")
        gmail.removeLabels(["Label_2"], from: "m1")
        if laterEdit == .bulkArchive { gmail.add("reply", thread: "t1", minutes: 3) }
        await service.finishCancellation()
        if !reportsCancellations { try await engine.sync() }
        try await wait(for: "the cancelled snooze to settle") {
            try store.snoozeServiceIntents(accountID: "fixture").isEmpty
        }
        #expect(try store.inboxStates(threadIDs: ["t1"]) == ["t1": !archiveAfterCancel || laterEdit == .bulkArchive])
        #expect(try await !storedLabels(in: store).contains("Label_2"))
        await engine.waitForArchiveDelivery()
        if laterEdit == .bulkArchive {
            #expect(gmail.labels(inThread: "t1")["reply"]?.contains(Label.inboxID) == true)
            #expect(gmail.labels(inThread: "t2")["m2"]?.contains(Label.inboxID) == false)
        }
        #expect(gmail.labels(inThread: "t1")["m1"]?.contains(Label.inboxID) == !archiveAfterCancel)
        #expect(try store.archivesAwaitingReconciliation().isEmpty)
        #expect(await service.requests.filter { $0.returnAt == nil }.count == 1)
        await engine.cancel()
    }

    @Test(arguments: [true, false])
    func replacementKeepsItsOverlayThroughAnEarlierSchedulerReturn(reportsApplication: Bool) async throws {
        let gmail = FakeGmail()
        gmail.add("m1", thread: "t1", minutes: 1)
        let store = try MailStore.inMemory()
        let service = FixtureSnoozeService()
        let engine = SyncEngine(client: gmail.client(), store: store, accountID: { "fixture" }, snoozeService: service)
        let returnAt = Date(timeIntervalSince1970: floor(Date.now.timeIntervalSince1970) + 3600)
        try await engine.sync()
        try await engine.setSnooze(threadID: "t1", accountID: "fixture", returnAt: returnAt)
        await engine.waitForArchiveDelivery()
        await engine.waitForSnoozeDelivery()

        await service.holdCancellation("t1", reportsCancellations: true)
        try await engine.setSnooze(threadID: "t1", accountID: "fixture", returnAt: nil)
        await engine.waitForArchiveDelivery()
        await engine.waitForSnoozeDelivery()
        await service.setScheduleApplied(reportsApplication ? false : nil)
        let response = gmail.hold("threads/t1/modify")
        defer { response.open() }
        let replacement = returnAt.addingTimeInterval(3600)
        try await engine.setSnooze(threadID: "t1", accountID: "fixture", returnAt: replacement)
        await response.arrived()
        #expect(gmail.labels(inThread: "t1")["m1"]?.contains("Label_2") == true)
        // The earlier return reaches Gmail after the replacement modification, before app reconciliation.
        gmail.addLabels([Label.inboxID], to: "m1")
        gmail.removeLabels(["Label_2"], from: "m1")
        response.open()
        await engine.waitForArchiveDelivery()
        await engine.waitForSnoozeDelivery()
        try await engine.sync()
        #expect(try store.inboxStates(threadIDs: ["t1"]) == ["t1": false])
        #expect(try await storedLabels(in: store).contains("Label_2"))
        let intent = try #require(store.snoozeServiceIntents(accountID: "fixture").first)
        #expect(intent.returnAt == replacement)
        #expect(intent.serviceDelivered && intent.needsScheduleRefresh)

        if reportsApplication {
            // The scheduler reapplies the replacement without a push. Its next status check owes a fresh read.
            gmail.addLabels(["Label_2"], to: "m1")
            gmail.removeLabels([Label.inboxID], from: "m1")
            await service.setScheduleApplied(true)
            try await wait(for: "the replacement schedule to be read again") {
                try store.snoozeServiceIntents(accountID: "fixture").first?.needsScheduleRefresh != true
            }
            #expect(try store.inboxStates(threadIDs: ["t1"]) == ["t1": false])
            #expect(try await storedLabels(in: store).contains("Label_2"))
        } else {
            #expect(intent.retryAt == replacement)
        }
        await engine.cancel()
    }

    /// The engine's clock stands still until the test moves it on, so however slowly the test runs, no check comes
    /// before it is ready for one. The engine's timers still sleep in real time, and find nothing due until then.
    @Test func refreshesOverdueReturnAfterGmailFailsWithoutAnotherSync() async throws {
        let gmail = FakeGmail()
        gmail.add("m1", thread: "t1", minutes: 1)
        let store = try MailStore.inMemory()
        let service = FixtureSnoozeService()
        let clock = Mutex(Date(timeIntervalSince1970: 1_900_000_000))
        let engine = SyncEngine(client: gmail.client(), store: store, accountID: { "fixture" },
                                archiveNow: { clock.withLock { $0 } }, snoozeService: service)
        try await engine.sync()
        await service.setStatusOffline()
        let returnAt = clock.withLock { $0.addingTimeInterval(1) }
        try await engine.setSnooze(threadID: "t1", accountID: "fixture", returnAt: returnAt)
        await engine.waitForArchiveDelivery()
        await engine.waitForSnoozeDelivery()
        #expect(try store.inboxStates(threadIDs: ["t1"]) == ["t1": false])

        // The overdue status check fails during the outage. Recover the service without sending a push.
        clock.withLock { $0 = returnAt }
        try await wait(for: "the overdue check to fail") {
            try store.snoozeServiceIntents(accountID: "fixture").first?.retryAt != nil
        }
        #expect(await service.statusChecks == 1)
        gmail.addLabels([Label.inboxID], to: "m1")
        gmail.removeLabels(["Label_2"], from: "m1")
        gmail.fail("threads/t1", with: Array(repeating: 503, count: GmailClient.RetryPolicy().maxAttempts))
        let retry = gmail.hold("threads/t1", skipping: GmailClient.RetryPolicy().maxAttempts)
        defer { retry.open() }
        await service.returnThread("t1")
        clock.withLock { $0 = $0.addingTimeInterval(5) }
        try await wait(for: "the read of the returned thread to fail") {
            guard let intent = try store.snoozeServiceIntents(accountID: "fixture").first,
                  let retryAt = intent.retryAt else { return false }
            return intent.refreshOwed && retryAt > clock.withLock { $0 }
        }
        clock.withLock { $0 = $0.addingTimeInterval(300) }

        await retry.arrived()
        let owed = try #require(store.snoozeServiceIntents(accountID: "fixture").first)
        #expect(owed.refreshOwed)
        #expect(owed.retryAt != nil)
        #expect(try store.inboxStates(threadIDs: ["t1"]) == ["t1": false])

        retry.open()
        await engine.waitForSnoozeDelivery()
        #expect(try store.snoozeServiceIntents(accountID: "fixture").isEmpty)
        #expect(try store.inboxStates(threadIDs: ["t1"]) == ["t1": true])
        #expect(try await !storedLabels(in: store).contains("Label_2"))
        #expect(await service.statusChecks == 2)
        #expect(await service.requests == [.init(threadID: "t1", returnAt: returnAt)])
        await engine.cancel()
    }

    private func storedLabels(in store: MailStore) async throws -> Set<String> {
        let rows = try await MailStore.threadMessages(id: "t1").values(in: store.reader).first { _ in true }
        return try #require(rows?.first?.message.labelIDs)
    }
}
