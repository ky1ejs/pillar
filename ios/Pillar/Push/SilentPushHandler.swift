import Foundation
import MailFeature
import PillarSync
import UIKit
import os

/// What a silent push (`content-available`) does (FR-33): runs a sync, and says how it went so the system can
/// schedule the next one. The system gives a background push about 30 seconds, so the handler answers before that.
@MainActor
struct SilentPushHandler {
    let syncer: any MailSyncing
    /// Whether a session is in place, restoring it first if this launch is the push's (the app may have started in
    /// the background with no window). A signed-out app has no mail to fetch.
    let isSignedIn: @MainActor () async -> Bool
    /// Stays under the system's limit. It counts from the push's arrival and covers the sign-in wait and the sync
    /// together; past it the push counts as failed, and a sync that has started is cancelled.
    var timeLimit: Duration = .seconds(25)

    private nonisolated static let log = Logger(subsystem: "dev.kylejs.pillar", category: "push")

    /// `.newData` when the sync finished, `.noData` with no session (nothing was asked), `.failed` when the sync
    /// failed or the limit passed first, whether during the sign-in wait or the sync.
    ///
    /// The sign-in wait can't be cancelled (`AuthModel.start()` waits for the launch restore, which may be waiting on
    /// Google), so the work runs in its own task and the answer is whichever of it and the timer ends first. A restore
    /// that ends after the limit carries on and leaves the session as it finds it; no sync is started for it.
    func handle() async -> UIBackgroundFetchResult {
        let syncer = syncer
        let isSignedIn = isSignedIn
        let limit = timeLimit
        let answer = Answer()
        return await withCheckedContinuation { continuation in
            answer.continuation = continuation
            let timer = Task { @MainActor in
                do { try await Task.sleep(for: limit) } catch { return }
                guard answer.claim() else { return }
                Self.log.error("silent push ran out of time (sync started: \(answer.syncStarted, privacy: .public))")
                // A sync that is running is stopped, so its pass doesn't go on past the answer. A sync that failed or
                // finished on its own never reaches here: the engine is shared, and a pass someone else asked may follow.
                if answer.syncStarted { await syncer.cancelSync() }
                answer.resume(.failed)
            }
            answer.timer = timer
            Task { @MainActor in
                guard await isSignedIn() else { return answer.give(.noData) }
                // The limit passed while the session was restored: the push is already answered.
                guard !answer.claimed else { return }
                answer.syncStarted = true
                do {
                    try await syncer.sync()
                    answer.give(.newData)
                } catch {
                    Self.log.error("silent push sync failed: \(String(describing: error), privacy: .public)")
                    answer.give(.failed)
                }
            }
        }
    }

    /// The one answer to a push: whichever side claims it first resumes the handler, and the other does nothing.
    @MainActor
    private final class Answer {
        var continuation: CheckedContinuation<UIBackgroundFetchResult, Never>?
        var timer: Task<Void, Never>?
        private(set) var claimed = false
        var syncStarted = false

        /// True for the first caller only.
        func claim() -> Bool {
            guard !claimed else { return false }
            claimed = true
            return true
        }

        func resume(_ result: UIBackgroundFetchResult) {
            continuation?.resume(returning: result)
            continuation = nil
        }

        /// Claims and answers at once, and stops the timer. Does nothing once the push is answered.
        func give(_ result: UIBackgroundFetchResult) {
            guard claim() else { return }
            timer?.cancel()
            resume(result)
        }
    }
}
