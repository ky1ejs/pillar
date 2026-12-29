import Foundation
import MailFeature
import PillarStore
import PillarSync
import Synchronization

/// A syncer that writes each read mark to the store as `SyncEngine` does, and records it.
final class MarkingSyncer: MailSyncing {
    private let store: MailStore
    private let state = Mutex<(marks: [Set<String>], failures: Int)>(([], 0))

    init(store: MailStore, failures: Int = 0) {
        self.store = store
        state.withLock { $0.failures = failures }
    }

    var marks: [Set<String>] { state.withLock { $0.marks } }

    func sync() async throws -> SyncEngine.Outcome { .full }
    func cancelSync() async {}
    func cancel() async {}

    func markRead(threadID: String, accountID: String, messageIDs: Set<String>) async throws {
        let fails = state.withLock { state in
            state.marks.append(messageIDs)
            defer { state.failures = max(0, state.failures - 1) }
            return state.failures > 0
        }
        if fails { throw CocoaError(.fileWriteUnknown) }
        _ = try store.markRead(threadID: threadID, accountID: accountID, messageIDs: messageIDs)
    }
}
