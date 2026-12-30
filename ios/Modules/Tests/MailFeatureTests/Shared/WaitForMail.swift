import Testing

/// Waits for `condition`, for up to 60 seconds (decision 0176). A wait in vain ends the test there, saying what it waited
/// for and what `seen` gives. The app's tests compile every module's `Shared` folder into one module, so each module's
/// wait has a name of its own.
@MainActor
func waitForMail(
    _ what: String, seen: () -> String = { "" }, sourceLocation: SourceLocation = #_sourceLocation,
    until condition: () async throws -> Bool
) async throws {
    let deadline = ContinuousClock.now + .seconds(60)
    while try await !condition() {
        try #require(
            !Task.isCancelled && ContinuousClock.now < deadline, "Waited in vain for \(what). \(seen())",
            sourceLocation: sourceLocation)
        try? await Task.sleep(for: .milliseconds(10))
    }
}
