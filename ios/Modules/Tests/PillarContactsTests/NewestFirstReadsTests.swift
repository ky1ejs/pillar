import Foundation
import Synchronization
import Testing
@testable import PillarContacts

/// The order `LiveContacts` reads photos in, and where.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct NewestFirstReadsTests {
    /// While one read runs, four wait: the newest goes first, and the cancelled one never runs.
    @Test func readsRunNewestFirstAndSkipTheCancelled() async throws {
        let reads = NewestFirstReads(label: "test"), ran = Mutex<[Int]>([]), started = Mutex(false)
        // Polled, since a semaphore signalled from here would have the read's thread wait on one of a lower priority.
        let isOpen = Mutex(false)
        let first = Task {
            await reads.read {
                started.withLock { $0 = true }
                while !isOpen.withLock({ $0 }) { usleep(1_000) }
                return 0
            }
        }
        try await wait("the first read to start") { started.withLock { $0 } }
        var waiting: [Task<Int?, Never>] = []
        for number in 1...4 {
            waiting.append(Task { await reads.read { ran.withLock { $0.append(number) }; return number } })
            try await wait("read \(number) to wait") { reads.waitingCount == number }
        }
        waiting[2].cancel()
        // Answered though the first read still runs.
        #expect(await waiting[2].value == nil)
        isOpen.withLock { $0 = true }
        #expect(await first.value == 0)
        for number in [1, 2, 4] { #expect(await waiting[number - 1].value == number) }
        #expect(ran.withLock { $0 } == [4, 2, 1])

        // Many reads, each on an idle queue: one alone seldom shows a queue that takes the read before it is cancelled.
        let late = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            var found = 0
            for _ in 1...10_000 where await reads.read({ ran.withLock { $0.append(5) }; return 5 }) != nil { found += 1 }
            return found
        }
        #expect(await late.value == 0)
        #expect(ran.withLock { $0 } == [4, 2, 1], "A read of a task cancelled beforehand ran")
    }

    /// A read of Contacts blocks its thread, so it runs on neither the main thread, where the avatars ask, nor one of
    /// Swift's own, of which there are few.
    @Test func everyReadRunsOnItsOwnQueue() async {
        let reads = NewestFirstReads(label: "test.reads")
        for _ in 0..<20 {
            #expect(await reads.read { String(cString: __dispatch_queue_get_label(nil)) } == "test.reads")
        }
    }

    /// Until the test's time limit, which cancels the sleep.
    private func wait(_ what: String, until condition: () -> Bool) async throws {
        while !condition() {
            do {
                try await Task.sleep(for: .milliseconds(10))
            } catch {
                Issue.record("Waited in vain for \(what).")
                throw error
            }
        }
    }
}
