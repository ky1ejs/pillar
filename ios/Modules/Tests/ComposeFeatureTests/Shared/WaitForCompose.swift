import Testing

/// Waits for `condition` until the test's time limit, however slow the machine, so only for a suite that has one. The
/// limit cancels the test: the wait then fails it, saying what it waited for. The app's tests compile every module's
/// `Shared` folder into one module, so each module's wait has a name of its own.
@MainActor
func waitForCompose(
    _ what: String, sourceLocation: SourceLocation = #_sourceLocation, until condition: () throws -> Bool
) async throws {
    while try !condition() {
        do {
            try await Task.sleep(for: .milliseconds(10))
        } catch {
            Issue.record("Waited in vain for \(what).", sourceLocation: sourceLocation)
            throw error
        }
    }
}
