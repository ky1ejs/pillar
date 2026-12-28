import Foundation
import PillarContacts
import PillarStore
import Synchronization
import Testing

/// An allowed Contacts whose every photo read waits for `answer(_:)`, cancelled or not, as a read under way does.
final class HeldContacts: ContactsProviding {
    private struct State {
        var access = ContactsAccess.allowed
        var reads = 0
        var cancelled = 0
        var waiting: [CheckedContinuation<Data?, Never>] = []
    }

    private let state = Mutex(State())
    private let heldAddress: String?

    init(heldAddress: String? = nil) { self.heldAddress = heldAddress }

    var access: ContactsAccess { state.withLock { $0.access } }
    var reads: Int { state.withLock { $0.reads } }
    /// How many reads were cancelled while they waited.
    var cancelled: Int { state.withLock { $0.cancelled } }
    var isHolding: Bool { state.withLock { !$0.waiting.isEmpty } }

    func setAccess(_ access: ContactsAccess) { state.withLock { $0.access = access } }
    func requestAccess() async -> ContactsAccess { access }
    func people(matching text: String) async -> [RecipientSuggestion] { [] }
    func changes() -> AsyncStream<Void> { AsyncStream { _ in } }

    func photo(for address: String) async -> Data? {
        guard heldAddress == nil || heldAddress == address else { return nil }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                state.withLock {
                    $0.reads += 1
                    $0.waiting.append(continuation)
                }
            }
        } onCancel: {
            state.withLock { $0.cancelled += 1 }
        }
    }

    /// Answers every read that waits.
    func answer(_ data: Data?) {
        let waiting = state.withLock { state in
            defer { state.waiting = [] }
            return state.waiting
        }
        for continuation in waiting { continuation.resume(returning: data) }
    }

    func waitForReads(_ count: Int) async throws {
        try await wait("photo read \(count)", seen: { @MainActor in seen }) { @MainActor in reads >= count }
    }

    func waitForCancellation() async throws {
        try await wait("photo read cancellation", seen: { @MainActor in seen }) { @MainActor in cancelled > 0 }
    }

    private var seen: String { "Reads: \(reads), cancelled: \(cancelled), still held: \(isHolding)" }
}

/// Waits for `condition` until the test's time limit, however slow the machine, so only for a suite that has one. The
/// limit cancels the test: the wait then fails it, saying what it waited for and what `seen` gives.
@MainActor
func wait(
    _ what: String, seen: @MainActor () -> String = { "" }, until condition: @MainActor () -> Bool
) async throws {
    while !condition() {
        do {
            try await Task.sleep(for: .milliseconds(10))
        } catch {
            Issue.record("Waited in vain for \(what). \(seen())")
            throw error
        }
    }
}
