import Foundation
import PillarStore
import PillarSync
import Synchronization
import Testing
@testable import MailFeature

/// The timer that syncs an app with no push (PILLAR-281), on a clock the test moves: none waits for real time (decision 0176).
@MainActor
struct MailSyncTimerTests {
    private let clock = ManualClock()

    private func mail(_ syncer: ScriptedSyncer) throws -> MailModel {
        MailModel(store: try MailStore.inMemory(), syncer: syncer)
    }

    /// Runs the timer in a task of its own, until the test ends it.
    private func start(_ timer: MailSyncTimer) -> Task<Void, Never> {
        Task { await timer.run() }
    }

    /// Waits until the timer is asleep, where moving the clock ends its sleep.
    private func waitUntilAsleep(_ sleepers: Int = 1) async throws {
        try await waitForMail("the timer to wait", seen: { "\(clock.sleepers) sleeping" }) { clock.sleepers == sleepers }
    }

    @Test func theIntervalIsSixtySeconds() {
        #expect(MailSyncTimer.interval == .seconds(60))
    }

    @Test func itSyncsOnceAfterAnIntervalAndNotBefore() async throws {
        let syncer = ScriptedSyncer()
        let task = start(MailSyncTimer(mail: try mail(syncer), clock: clock))
        defer { task.cancel() }
        try await waitUntilAsleep()

        clock.advance(by: MailSyncTimer.interval - .milliseconds(1))
        try await waitUntilAsleep()
        #expect(syncer.calls == 0)

        clock.advance(by: .milliseconds(1))
        try await waitForMail("the first sync") { syncer.calls == 1 }
        try await waitUntilAsleep()
        clock.advance(by: MailSyncTimer.interval)
        try await waitForMail("the second sync") { syncer.calls == 2 }
    }

    /// A sync some other trigger started is the one the tick would have been: no second queues behind it.
    @Test func itStartsNoSyncWhileOneRuns() async throws {
        let syncer = ScriptedSyncer(holds: true)
        let mail = try mail(syncer)
        let task = start(MailSyncTimer(mail: mail, clock: clock))
        defer { task.cancel() }
        let running = Task { await mail.refresh() }
        try await waitForMail("a sync to start") { syncer.heldCount == 1 }
        try await waitUntilAsleep()

        clock.advance(by: MailSyncTimer.interval)
        try await waitUntilAsleep()
        #expect(syncer.calls == 1)

        syncer.release()
        await running.value
        clock.advance(by: MailSyncTimer.interval)
        try await waitForMail("the sync once none runs") { syncer.calls == 2 }
    }

    /// The timer's own sync is one too: while it runs the next interval can end, and starts nothing.
    @Test func itsOwnSyncHoldsBackTheNextInterval() async throws {
        let syncer = ScriptedSyncer(holds: true)
        let mail = try mail(syncer)
        let task = start(MailSyncTimer(mail: mail, clock: clock))
        defer { task.cancel() }
        try await waitUntilAsleep()
        clock.advance(by: MailSyncTimer.interval)
        try await waitForMail("the timer's sync") { syncer.heldCount == 1 }

        // The timer waits for its sync before it sleeps again, so a long sync skips the intervals it took.
        #expect(clock.sleepers == 0)
        syncer.release()
        try await waitUntilAsleep()
        #expect(syncer.calls == 1)
    }

    /// A Mac that slept, or a clock that jumped, runs one sync for the intervals it missed, not one for each.
    @Test func manyIntervalsAtOnceSyncOnce() async throws {
        let syncer = ScriptedSyncer()
        let task = start(MailSyncTimer(mail: try mail(syncer), clock: clock))
        defer { task.cancel() }
        try await waitUntilAsleep()

        clock.advance(by: MailSyncTimer.interval * 10)
        try await waitForMail("the sync") { syncer.calls == 1 }
        try await waitUntilAsleep()
        #expect(syncer.calls == 1)
    }

    /// After a refusal the timer skips intervals: five, or as many as Gmail's `Retry-After` fills. With no connection it
    /// skips none.
    @Test(arguments: [
        (GmailError.http(status: 429), 5), (GmailError.http(status: 503), 5), (GmailError.needsSignIn, 5),
        (GmailRefusals.scopeMissing, 5), (GmailRefusals.rateLimited(retryAfter: .seconds(60)), 5),
        (GmailRefusals.rateLimited(retryAfter: .seconds(601)), 11), (URLError(.notConnectedToInternet), 0),
    ] as [(any Error, Int)])
    func itLeavesAGmailThatRefusesAlone(error: any Error, skipped: Int) async throws {
        let failure = Mutex<(any Error)?>(error)
        let syncer = ScriptedSyncer { if let error = failure.withLock({ $0 }) { throw error } else { .incremental } }
        let mail = try mail(syncer)
        let task = start(MailSyncTimer(mail: mail, clock: clock))
        defer { task.cancel() }
        func endInterval() async throws {
            clock.advance(by: MailSyncTimer.interval)
            try await waitUntilAsleep()
        }
        try await waitUntilAsleep()
        try await endInterval()
        #expect(syncer.calls == 1)

        for _ in 0..<skipped { try await endInterval() }
        #expect(syncer.calls == 1)
        try await endInterval()
        #expect(syncer.calls == 2)

        // Anyone else may ask meanwhile, and a sync that works has the timer go on as before.
        failure.withLock { $0 = nil }
        await mail.refresh()
        try await endInterval()
        #expect(syncer.calls == 4)
    }

    @Test func aCancelledTimerSyncsNoMore() async throws {
        let syncer = ScriptedSyncer()
        let task = start(MailSyncTimer(mail: try mail(syncer), clock: clock))
        try await waitUntilAsleep()

        task.cancel()
        await task.value
        clock.advance(by: MailSyncTimer.interval * 2)
        #expect(clock.sleepers == 0)
        #expect(syncer.calls == 0)
    }

    /// The task that runs the timer is cancelled only once the app sees it must: an interval that ends before then is skipped.
    @Test func anIntervalThatEndsWhereTheAppSaysNoSyncsNothing() async throws {
        let syncer = ScriptedSyncer()
        let allowed = Allowed()
        let task = start(MailSyncTimer(mail: try mail(syncer), clock: clock) { allowed.value })
        defer { task.cancel() }
        try await waitUntilAsleep()

        clock.advance(by: MailSyncTimer.interval)
        try await waitUntilAsleep()
        #expect(syncer.calls == 0)

        allowed.value = true
        clock.advance(by: MailSyncTimer.interval)
        try await waitForMail("the sync") { syncer.calls == 1 }
    }
}

@MainActor
private final class Allowed {
    var value = false
}
