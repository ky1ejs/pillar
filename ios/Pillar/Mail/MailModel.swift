import Foundation
import GRDB
import Observation
import PillarStore
import PillarSync
import os

/// Brings the store up to date. `SyncEngine` in the app; tests pass one that fails or waits.
protocol MailSyncing: Sendable {
    @discardableResult func sync() async throws -> SyncEngine.Outcome
    /// Stops a running sync before its next store write.
    func cancel() async
}

extension SyncEngine: MailSyncing {}

/// The signed-in mail: the inbox as the store's observation gives it, and the syncs that fill the store.
///
/// The inbox renders from the store alone (NFR-2). A sync only writes the store, and the observation passes the
/// change on, so no view waits on the network.
@Observable @MainActor
final class MailModel {
    /// What the inbox shows when it has no threads, or `.threads` when it has some.
    enum Content: Equatable {
        case threads
        /// No sync has finished yet, so there is nothing to show while the first one runs.
        case firstSync
        /// No sync has finished, and the last one failed.
        case failed(String)
        /// A sync has finished and the inbox has no mail.
        case empty
    }

    let store: MailStore
    private let syncer: any MailSyncing

    /// The inbox, newest first, as the store last delivered it.
    private(set) var threads: [InboxThread] = []
    /// Why the last sync failed, until one succeeds.
    private(set) var syncError: String?
    /// Whether the store holds a finished sync, so an empty inbox means no mail rather than mail still to come.
    private(set) var hasSynced: Bool
    private(set) var syncsRunning = 0

    @ObservationIgnored private var observation: AnyDatabaseCancellable?
    @ObservationIgnored private let log = Logger(subsystem: "dev.kylejs.pillar", category: "mail")

    init(store: MailStore, syncer: any MailSyncing) {
        self.store = store
        self.syncer = syncer
        hasSynced = ((try? store.historyID()) ?? nil) != nil
        // Immediate: the first value is read here, so a launch with cached mail shows it on its first frame.
        observation = MailStore.inbox.start(
            in: store.reader, scheduling: .immediate,
            onError: { [log] error in log.error("inbox observation failed: \(String(describing: error), privacy: .public)") },
            onChange: { [weak self] threads in self?.threads = threads })
    }

    var isSyncing: Bool { syncsRunning > 0 }

    var content: Content {
        if !threads.isEmpty { return .threads }
        if hasSynced { return .empty }
        if !isSyncing, let syncError { return .failed(syncError) }
        return .firstSync
    }

    /// Syncs, for pull to refresh, a foreground and the inbox's first appearance. Returns when the sync ends.
    func refresh() async {
        syncsRunning += 1
        defer { syncsRunning -= 1 }
        do {
            try await syncer.sync()
            hasSynced = true
            syncError = nil
        } catch is CancellationError {
            // Sign-out cancelled it; `eraseAll()` resets the state.
        } catch {
            log.error("sync failed: \(String(describing: error), privacy: .public)")
            syncError = Self.message(for: error)
        }
    }

    /// The sign-out hook: stops any sync and deletes the account's mail. Safe to run more than once.
    func eraseAll() async {
        await syncer.cancel()
        do {
            try store.eraseAll()
        } catch {
            log.error("couldn't erase the store: \(String(describing: error), privacy: .public)")
        }
        hasSynced = false
        syncError = nil
    }

    /// What the inbox says when a sync fails.
    static func message(for error: any Error) -> String {
        switch error {
        case is URLError, AccessTokenError.refreshUnavailable:
            "Gmail can't be reached. Mail on this iPhone can still be read."
        case GmailError.needsSignIn, AccessTokenError.needsSignIn:
            "Sign in again to get new mail."
        case GmailError.http(let status):
            "Gmail answered with an error (\(status))."
        default:
            "Mail couldn't be updated."
        }
    }
}

/// One thread's messages as the store's observation gives them, for the thread view. Reads only the store, so a
/// cached thread opens with no network (FR-34).
@Observable @MainActor
final class ThreadModel {
    let threadID: String
    private(set) var messages: [ThreadMessage] = []
    @ObservationIgnored private var observation: AnyDatabaseCancellable?

    init(threadID: String, store: MailStore) {
        self.threadID = threadID
        observation = MailStore.threadMessages(id: threadID).start(
            in: store.reader, scheduling: .immediate,
            onError: { error in
                Logger(subsystem: "dev.kylejs.pillar", category: "mail")
                    .error("thread observation failed: \(String(describing: error), privacy: .public)")
            },
            onChange: { [weak self] messages in self?.messages = messages })
    }

    /// The subject of the thread's first message.
    var subject: String { messages.first?.message.headers.subject ?? "" }
}
