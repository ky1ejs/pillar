import Foundation
import MailFeature
import PillarStore
import PillarSync
import Synchronization

/// A syncer that records its calls and answers each one as the test says: at once, or when released.
final class ScriptedSyncer: MailSyncing {
    private let state = Mutex<(calls: Int, cancels: Int, held: [CheckedContinuation<Void, any Error>])>((0, 0, []))
    private let result: @Sendable () throws -> SyncEngine.Outcome
    private let holds: Bool

    init(holds: Bool = false, result: @escaping @Sendable () throws -> SyncEngine.Outcome = { .full }) {
        self.holds = holds
        self.result = result
    }

    var calls: Int { state.withLock { $0.calls } }
    var cancels: Int { state.withLock { $0.cancels } }

    func sync() async throws -> SyncEngine.Outcome {
        state.withLock { $0.calls += 1 }
        if holds {
            try await withCheckedThrowingContinuation { continuation in
                state.withLock { $0.held.append(continuation) }
            }
        }
        return try result()
    }

    func cancel() async {
        await cancelSync()
    }

    func cancelSync() async {
        let held = state.withLock { state in
            state.cancels += 1
            defer { state.held = [] }
            return state.held
        }
        for continuation in held { continuation.resume(throwing: CancellationError()) }
    }

    /// Lets every held sync go on to its result.
    func release() {
        let held = state.withLock { state in
            defer { state.held = [] }
            return state.held
        }
        for continuation in held { continuation.resume() }
    }

    var heldCount: Int { state.withLock { $0.held.count } }
}

/// What a test's syncer doesn't answer.
extension MailSyncing {
    func archive(threadID: String, accountID: String) async throws {
        throw CancellationError()
    }

    func bulkEdit(threadIDs: Set<String>, accountID: String, edit: BulkMailboxEdit) async throws {
        throw CancellationError()
    }

    func trash(threadID: String, accountID: String, visibleMessageIDs: Set<String>?) async throws {
        throw CancellationError()
    }

    func setSnooze(threadID: String, accountID: String, returnAt: Date?) async throws {
        throw CancellationError()
    }

    func setLabel(threadID: String, accountID: String, labelID: String, add: Bool) async throws {
        throw CancellationError()
    }

    func markRead(threadID: String, accountID: String, messageIDs: Set<String>) async throws {
        throw CancellationError()
    }
}

extension MailModel {
    /// A model whose part bytes come from an empty `FakeAttachmentCache`, whose sends go to a
    /// `FakeMailSender`, with a draft file of its own.
    convenience init(store: MailStore, syncer: any MailSyncing) {
        self.init(store: store, syncer: syncer, attachments: FakeAttachmentCache())
    }

    /// A model whose sends go to a `FakeMailSender`, with a draft file of its own.
    convenience init(store: MailStore, syncer: any MailSyncing, attachments: any AttachmentCaching) {
        self.init(store: store, syncer: syncer, attachments: attachments, sender: FakeMailSender(), drafts: .temporary())
    }
}

/// A token for the fake Gmail, which ignores it.
struct FixedToken: AccessTokenProvider {
    func accessToken() async throws -> String { "fixture-token" }
}
