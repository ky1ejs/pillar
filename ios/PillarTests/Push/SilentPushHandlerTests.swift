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
}
