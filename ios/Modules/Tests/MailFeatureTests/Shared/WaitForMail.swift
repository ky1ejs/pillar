import Testing

/// Waits for `condition` until the test's time limit, however slow the machine, so only for a suite that has one. The
/// limit cancels the test: the wait then fails it, saying what it waited for and what `seen` gives. The app's tests
/// compile every module's `Shared` folder into one module, so each module's wait has a name of its own.
@MainActor
func waitForMail(
    _ what: String, seen: () -> String = { "" }, sourceLocation: SourceLocation = #_sourceLocation,
    until condition: () async throws -> Bool
) async throws {
    while try await !condition() {
        do {
            try await Task.sleep(for: .milliseconds(10))
        } catch {
            Issue.record("Waited in vain for \(what). \(seen())", sourceLocation: sourceLocation)
            throw error
        }
    }
}
