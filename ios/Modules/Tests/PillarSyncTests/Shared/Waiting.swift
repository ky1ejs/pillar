import Synchronization
import Testing

/// Waits for `condition` until the test's time limit, however slow the machine, so only for a suite that has one. The
/// limit cancels the test: the wait then fails it, saying what it waited for.
func wait(
    for what: String, isolation: isolated (any Actor)? = #isolation, sourceLocation: SourceLocation = #_sourceLocation,
    until condition: () async throws -> Bool
) async throws {
    while try await !condition() {
        do {
            try await Task.sleep(for: .milliseconds(10))
        } catch {
            Issue.record("Waited in vain for \(what).", sourceLocation: sourceLocation)
            throw error
        }
    }
}

/// Waits for `work` to end, as above. A test that awaited it itself would hang, and not fail, where it never ends: the
/// test's time limit can't end such an await.
func wait(
    for what: String, isolation: isolated (any Actor)? = #isolation, sourceLocation: SourceLocation = #_sourceLocation,
    toEnd work: @escaping @Sendable () async -> Void
) async throws {
    let ended = Mutex(false)
    Task {
        await work()
        ended.withLock { $0 = true }
    }
    try await wait(for: what, sourceLocation: sourceLocation) { ended.withLock { $0 } }
}
