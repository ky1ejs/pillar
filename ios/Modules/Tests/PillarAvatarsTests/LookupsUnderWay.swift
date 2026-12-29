import Synchronization
import Testing
@testable import PillarAvatars

extension DomainIcons {
    /// The walks, lookups and reading of the inbox under way. Sign-out cancels these and forgets them at once, though they
    /// may still run: a test takes them before it, and waits for their end before it looks at what they asked.
    func lookupsUnderWay() throws -> [Task<Void, Never>] {
        let mirror = Mirror(reflecting: self)
        let walks = try #require(mirror.descendant("walks") as? [String: Task<Void, Never>])
        let lookups = try #require(mirror.descendant("inboxLookups") as? [String: Task<Void, Never>])
        let read = try #require(mirror.descendant("inboxRead")) as? Task<Void, Never>
        return Array(walks.values) + Array(lookups.values) + (read.map { [$0] } ?? [])
    }

    final class Joins { var count = 0 }

    /// Counts the lookups that wait for a request another made, from now on.
    func countJoins() -> Joins {
        let joins = Joins()
        onJoin = { joins.count += 1 }
        return joins
    }
}

/// How long a wait that says what it saw may take: most of the 10 minutes its suite has, so that it ends first.
let waitLimit = Duration.seconds(540)

/// Waits until `lookups` have ended, as `wait` does. A test that awaited them itself would hang, and not fail, where one
/// never ends: the test's time limit can't end such an await.
@MainActor
func waitForEnd(of lookups: [Task<Void, Never>]) async throws {
    let ended = Mutex(0)
    for lookup in lookups {
        Task {
            await lookup.value
            ended.withLock { $0 += 1 }
        }
    }
    try await wait("the lookups from before the sign-out to end") { ended.withLock { $0 } == lookups.count }
}
