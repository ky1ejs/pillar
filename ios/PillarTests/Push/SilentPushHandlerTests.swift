import MailFeature
import PillarSync
import Testing
import UIKit
@testable import Pillar

@MainActor
struct SilentPushHandlerTests {
    func handler(
        _ syncer: ScriptedSyncer, signedIn: Bool = true, limit: Duration = .seconds(5)
    ) -> SilentPushHandler {
        SilentPushHandler(syncer: syncer, isSignedIn: { signedIn }, timeLimit: limit)
    }

    @Test func aFinishedSyncReportsNewData() async {
        let syncer = ScriptedSyncer()
        #expect(await handler(syncer).handle() == .newData)
        #expect(syncer.calls == 1)
    }

    @Test func aFailedSyncReportsFailed() async {
        let syncer = ScriptedSyncer(result: { throw URLError(.notConnectedToInternet) })
        #expect(await handler(syncer).handle() == .failed)
        #expect(syncer.calls == 1)
        // Only a sync past the limit is stopped: the engine is shared, and a pass someone else asked may follow.
        #expect(syncer.cancels == 0)
    }

    @Test func signedOutSyncsNothing() async {
        let syncer = ScriptedSyncer()
        #expect(await handler(syncer, signedIn: false).handle() == .noData)
        #expect(syncer.calls == 0)
    }

    @Test func aSyncPastTheLimitIsCancelledAndReportsFailed() async {
        let syncer = ScriptedSyncer(holds: true)
        let result = await handler(syncer, limit: .milliseconds(50)).handle()
        #expect(result == .failed)
        #expect(syncer.cancels == 1)
    }

    /// The launch restore can wait on Google for as long as the network takes. The limit counts from the push, so the
    /// answer comes in time, and a restore that ends later starts no sync.
    @Test func aRestorePastTheLimitAnswersFailedInTimeAndStartsNoSync() async throws {
        let syncer = ScriptedSyncer()
        let restore = HookGate()
        let handler = SilentPushHandler(
            syncer: syncer, isSignedIn: { await restore.wait(); return true }, timeLimit: .milliseconds(100)
        )
        // A handler whose limit started after the restore would wait for it: open it late, so such a handler ends.
        let late = Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            restore.open()
        }
        let result = await handler.handle()
        let restoreStillWaiting = restore.isWaiting
        late.cancel()
        restore.open()
        // Lets the restore's caller run on to its end.
        try await Task.sleep(for: .milliseconds(200))

        #expect(result == .failed)
        #expect(restoreStillWaiting)
        #expect(syncer.calls == 0)
        #expect(syncer.cancels == 0)
    }

    /// A restore that ends inside the limit leaves the sync only what remains of it, not a fresh limit.
    @Test func oneLimitCoversTheRestoreAndTheSync() async {
        let syncer = ScriptedSyncer(holds: true)
        let restore = HookGate()
        let handler = SilentPushHandler(
            syncer: syncer, isSignedIn: { await restore.wait(); return true }, timeLimit: .seconds(1)
        )
        let opener = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(700))
            restore.open()
        }
        let clock = ContinuousClock()
        let start = clock.now
        let result = await handler.handle()
        let elapsed = clock.now - start
        await opener.value

        #expect(result == .failed)
        #expect(syncer.calls == 1)
        #expect(syncer.cancels == 1)
        // About 1 s; a limit that started after the restore would answer at about 1.7 s.
        #expect(elapsed < .milliseconds(1500))
    }
}
