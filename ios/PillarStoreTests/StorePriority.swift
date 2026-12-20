/// Runs `body` at `.userInitiated`, the priority of GRDB's own queues (its default `Configuration.qos`), as the app
/// calls the store: the main thread's reads, and the search and the index fill from `.userInitiated` tasks.
///
/// A test runs at the default priority otherwise. After one of its async reads or writes, a synchronous read from it
/// can wait for a pooled connection that GRDB hands back on a thread at that lower priority, and the Thread
/// Performance Checker reports a priority inversion, which `scripts/test-ios` fails on (decision 0063). Swift
/// Testing's scoping traits can't do this for a whole suite: they get the test as a closure that mustn't escape,
/// and a task at another priority needs one that may.
func atStorePriority(_ body: @escaping @Sendable () async throws -> Void) async throws {
    try await Task.detached(priority: .userInitiated, operation: body).value
}
