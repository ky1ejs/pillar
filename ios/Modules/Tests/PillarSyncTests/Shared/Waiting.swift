import Synchronization
import Testing

/// Waits for `condition`, for up to 60 seconds (decision 0176). A wait in vain ends the test there, saying what it waited
/// for.
func wait(
    for what: String, isolation: isolated (any Actor)? = #isolation, sourceLocation: SourceLocation = #_sourceLocation,
    until condition: () async throws -> Bool
) async throws {
    let deadline = ContinuousClock.now + .seconds(60)
    while try await !condition() {
        try #require(
            !Task.isCancelled && ContinuousClock.now < deadline, "Waited in vain for \(what).",
            sourceLocation: sourceLocation)
        try? await Task.sleep(for: .milliseconds(10))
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
