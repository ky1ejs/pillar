import Foundation

/// Tells the avatars on screen to look at a source of pictures again. They can't hear of it from the id of a `.task(id:)`:
/// SwiftUI starts the task again for only the first few changes of the id in a frame, and more can come in one. They don't
/// observe the source either: `withObservationTracking` can't be cancelled, so an avatar that went would leave its closure.
@MainActor
final class AvatarChanges {
    /// The avatars on screen. Each leaves when its task is cancelled.
    private var avatars: [UUID: AsyncStream<Void>.Continuation] = [:]

    func send() {
        for avatar in avatars.values { avatar.yield() }
    }

    /// Runs `look` now, and again after each change, until the task is cancelled. Changes that come while it runs lead to one
    /// more run.
    func look(_ look: () async -> Void) async {
        let id = UUID()
        let (changes, avatar) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        avatars[id] = avatar
        defer { avatars[id] = nil }
        avatar.yield()
        for await _ in changes {
            // A change that came before the cancellation is still in the stream.
            guard !Task.isCancelled else { return }
            await look()
        }
    }
}
