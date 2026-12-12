import Foundation
import GRDB
import Testing
@testable import PillarStore

/// NFR-1's proposed target: the inbox list of 5,000 threads reads in under 200 ms.
///
/// The 5,000 inbox threads sit among 50,000 stored threads; the other 45,000 are archived, as most of a mailbox is
/// after a full sync, so a read that touched archived threads would show here.
///
/// The store is a database file, as in the app, filled and then opened afresh so the read starts with cold
/// SQLite connections. The timed read is the inbox observation itself, from start to its first value, so it
/// covers the same query and decoding the inbox view will wait on.
@Suite(.serialized, .timeLimit(.minutes(5)))
struct InboxPerformanceTests {
    static let threadCount = 5_000
    static let storedThreadCount = 50_000
    static let limit: Duration = .milliseconds(200)

    @Test func readsTheInboxOf5000ThreadsInUnder200ms() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "Mail.sqlite")

        do {
            let people = [Fixtures.ada, Fixtures.bruno, Fixtures.cleo, Fixtures.me]
            var messages: [Message] = []
            messages.reserveCapacity(Self.storedThreadCount + Self.threadCount)
            let everyNth = Self.storedThreadCount / Self.threadCount
            for n in 0..<Self.storedThreadCount {
                let thread = "t\(n)"
                let inInbox = n.isMultiple(of: everyNth)
                messages.append(Fixtures.message(
                    "m\(n)a", thread: thread, minutes: Double(n), from: people[n % 4],
                    subject: "Fixture thread \(n)", labels: inInbox ? [Label.inboxID] : []))
                // Inbox threads get a reply; archived ones keep one message.
                guard inInbox else { continue }
                messages.append(Fixtures.message(
                    "m\(n)b", thread: thread, minutes: Double(n) + 0.5, from: people[(n + 1) % 4],
                    subject: "Re: Fixture thread \(n)",
                    labels: n.isMultiple(of: 3) ? [Label.inboxID, Label.unreadID] : [Label.inboxID]))
            }
            try MailStore(url: url).apply(SyncBatch(messages: messages, historyID: "1"))
        }

        let store = try MailStore(url: url)
        let clock = ContinuousClock()
        let started = clock.now
        var inbox = MailStore.inbox.values(in: store.reader).makeAsyncIterator()
        let threads = try #require(try await inbox.next())
        let elapsed = clock.now - started

        // Warm reads of the same query, for the log: the cold read above is the one held to the limit.
        var warm: [Duration] = []
        for _ in 0..<5 {
            let warmStart = clock.now
            _ = try await store.reader.read(InboxThread.fetchInbox)
            warm.append(clock.now - warmStart)
        }
        // Kept in the result bundle as an attachment, since a simulator test's standard output isn't.
        let timing = "PillarStore inbox read, \(Self.threadCount) of \(Self.storedThreadCount) threads: cold \(ms(elapsed)), warm \(warm.map(ms).joined(separator: " "))"
        print(timing)
        Attachment.record(timing, named: "inbox-read-timing.txt")

        let stored = try await store.reader.read { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM thread") }
        #expect(stored == Self.storedThreadCount)
        #expect(threads.count == Self.threadCount)
        #expect(threads.first?.id == "t\(Self.storedThreadCount - Self.storedThreadCount / Self.threadCount)")
        #expect(threads.first?.messageCount == 2)
        #expect(elapsed < Self.limit, "inbox read took \(elapsed), over the \(Self.limit) limit")
    }
}

private func ms(_ duration: Duration) -> String {
    let (seconds, attoseconds) = duration.components
    let milliseconds = Double(seconds) * 1_000 + Double(attoseconds) / 1e15
    return String(format: "%.1f ms", milliseconds)
}
