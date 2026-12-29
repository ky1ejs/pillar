import Testing
@testable import PillarAvatars

/// When an avatar looks at its pictures' source again. The app's `AvatarSourcesTests` have it on screen.
@MainActor
@Suite(.timeLimit(.minutes(10)))
struct AvatarChangesTests {
    /// Three changes during a look lead to one more. One that comes before the avatar goes leads to none.
    @Test func changesDuringALookLeadToOneMoreUnlessTheAvatarGoes() async throws {
        let changes = AvatarChanges()
        let (gate, open) = AsyncStream<Void>.makeStream()
        var looks = 0
        let avatar = Task {
            await changes.look {
                looks += 1
                // Goes on once cancelled, as a read under way does.
                await Task { for await _ in gate { break } }.value
            }
        }
        try await wait("the first look") { looks == 1 }
        for _ in 0..<3 { changes.send() }
        open.yield()
        try await wait("the second look") { looks == 2 }
        open.yield()
        // Long enough for a third look to have started.
        try await Task.sleep(for: .milliseconds(100))
        #expect(looks == 2)

        changes.send()
        try await wait("the look after a later change") { looks == 3 }
        changes.send()
        avatar.cancel()
        open.yield()
        await avatar.value
        #expect(looks == 3, "Looked again for an avatar that has gone")
    }
}
