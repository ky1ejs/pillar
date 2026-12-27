import Foundation
import Synchronization

/// Runs reads that block their thread one at a time, off the caller's, the newest first: an inbox asks for a screenful
/// at once, and the rows that came into view last are the ones on screen. A read whose task is cancelled before its turn
/// never runs.
final class NewestFirstReads: Sendable {
    private struct Waiting {
        let id: UUID
        /// Ends the wait: with what the read finds, or with nil if it isn't to run.
        let end: @Sendable (_ runs: Bool) -> Void
    }

    private let waiting = Mutex<[Waiting]>([])
    private let queue: DispatchQueue

    init(label: String) {
        queue = DispatchQueue(label: label, qos: .userInitiated)
    }

    /// What `read` finds; nil if the task is cancelled first.
    func read<Found: Sendable>(_ read: @escaping @Sendable () -> Found?) async -> Found? {
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let waits = waiting.withLock {
                    // Checked under the lock `cancel` takes: a task cancelled earlier never joins the list, and one
                    // cancelled later is in it for `onCancel` to find.
                    guard !Task.isCancelled else { return false }
                    $0.append(Waiting(id: id) { runs in continuation.resume(returning: runs ? read() : nil) })
                    return true
                }
                guard waits else { return continuation.resume(returning: nil) }
                // One turn for each read that waits, but not its own: the newest takes the first, and a cancelled one's
                // stays unused.
                queue.async { self.waiting.withLock { $0.popLast() }?.end(true) }
            }
        } onCancel: {
            cancel(id)
        }
    }

    #if DEBUG
    /// How many reads wait for their turn, for the tests.
    var waitingCount: Int { waiting.withLock { $0.count } }
    #endif

    private func cancel(_ id: UUID) {
        waiting.withLock { waiting in
            waiting.firstIndex { $0.id == id }.map { waiting.remove(at: $0) }
        }?.end(false)
    }
}
