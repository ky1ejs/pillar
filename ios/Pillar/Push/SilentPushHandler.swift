import Foundation
import PillarSync
import UIKit
import os

/// What a silent push (`content-available`) does (FR-33): runs a sync, and says how it went so the system can
/// schedule the next one. The system gives a background push about 30 seconds, so the sync is stopped before that.
@MainActor
struct SilentPushHandler {
    let syncer: any MailSyncing
    /// Whether a session is in place, restoring it first if this launch is the push's (the app may have started in
    /// the background with no window). A signed-out app has no mail to fetch.
    let isSignedIn: @MainActor () async -> Bool
    /// Stays under the system's limit; past it the sync is cancelled and the push counts as failed.
    var timeLimit: Duration = .seconds(25)

    private nonisolated static let log = Logger(subsystem: "dev.kylejs.pillar", category: "push")

    /// `.newData` when the sync finished, `.noData` with no session (nothing was asked), `.failed` when the sync
    /// failed or ran out of time.
    func handle() async -> UIBackgroundFetchResult {
        guard await isSignedIn() else { return .noData }
        let syncer = syncer
        let limit = timeLimit
        let finished = await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                do {
                    try await syncer.sync()
                    return true
                } catch {
                    Self.log.error("silent push sync failed: \(String(describing: error), privacy: .public)")
                    return false
                }
            }
            group.addTask {
                try? await Task.sleep(for: limit)
                return false
            }
            // The first to end decides; the other is cancelled.
            let first = await group.next() ?? false
            group.cancelAll()
            // The group waits for the sync to end, so a sync that ran out of time is stopped from here.
            if !first { await syncer.cancel() }
            return first
        }
        return finished ? .newData : .failed
    }
}
