import Foundation
import GRDB
import Testing
@testable import PillarStore

/// NFR-1's proposed target: the inbox list of 5,000 threads reads in under 200 ms.
///
/// The 5,000 inbox threads sit among 50,000 stored threads; the other 45,000 are archived, as most of a mailbox is
/// after a full sync, so a read that touched archived threads would show here.
///
/// The store is a database file, as in the app, filled and then opened afresh so the first read starts with cold
/// SQLite connections. A timed read is the inbox observation itself, from start to its first value, so it covers
/// the same query and decoding the inbox view will wait on.
///
/// What is held to the limit is the fastest of `samples` reads (the first cold, the rest warm). The question is
/// whether the store can read the inbox in 200 ms, and noise on a shared CI runner only ever adds time: one read
/// that lands on a stalled runner says nothing about the store, but a store that is really slow is slow on every
/// read, so its fastest read is slow too.
///
/// On the mac studio the fastest read is about 11 ms. With the inbox index removed it was still about 11 ms,
/// because scanning 50,000 thread rows costs little next to decoding 5,000, so this test cannot see a missing
/// index. `theInboxQueryReadsTheIndexWithoutAScanOrSort` guards the query plan and fails in that case; this test
/// guards the time, for a read that has become many times slower in some other way.
///
/// The fixture is written with prepared statements in one transaction, straight into the tables, with the
/// summary columns `ThreadSummary` would compute. Going through `MailStore.apply` instead recomputes every
/// thread's summary with several queries, and took 9.4 s on the mac studio for the same data.
@Suite(.serialized, .timeLimit(.minutes(5)))
struct InboxPerformanceTests {
    static let threadCount = 5_000
    static let storedThreadCount = 50_000
    static let samples = 7
    static let limit: Duration = .milliseconds(200)

    @Test func readsTheInboxOf5000ThreadsInUnder200ms() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "Mail.sqlite")
        let clock = ContinuousClock()

        let buildStarted = clock.now
        try Self.buildFixture(at: url)
        let buildTime = clock.now - buildStarted

        // The first read is the cold one: a store opened afresh, read through the inbox observation. The rest are
        // plain reads of the same query on that store.
        let store = try MailStore(url: url)
        var reads: [Duration] = []
        var inbox = MailStore.inbox.values(in: store.reader).makeAsyncIterator()
        var started = clock.now
        let threads = try #require(try await inbox.next())
        reads.append(clock.now - started)
        for _ in 1..<Self.samples {
            started = clock.now
            _ = try await store.reader.read(InboxThread.fetchInbox)
            reads.append(clock.now - started)
        }
        let fastest = try #require(reads.min())

        // Kept in the result bundle as an attachment, since a simulator test's standard output isn't.
        let timing = "PillarStore inbox read, \(Self.threadCount) of \(Self.storedThreadCount) threads: fixture build \(ms(buildTime)); \(Self.samples) reads (the first cold) \(reads.map(ms).joined(separator: " ")); fastest \(ms(fastest)), limit \(ms(Self.limit))"
        print(timing)
        Attachment.record(timing, named: "inbox-read-timing.txt")

        let stored = try await store.reader.read { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM thread") }
        #expect(stored == Self.storedThreadCount)
        #expect(threads.count == Self.threadCount)
        #expect(threads.first?.id == "t\(Self.storedThreadCount - Self.storedThreadCount / Self.threadCount)")
        #expect(threads.first?.messageCount == 2)
        #expect(fastest < Self.limit, "fastest of \(Self.samples) inbox reads took \(fastest), over the \(Self.limit) limit")
    }

    /// Creates the database file and fills it: every thread has a first message, and the inbox threads (every
    /// `storedThreadCount / threadCount`th) a reply, every third of those unread.
    static func buildFixture(at url: URL) throws {
        // Opening the store migrates the file; the fixture is then written through a second pool.
        do { _ = try MailStore(url: url) }
        let people = [Fixtures.ada, Fixtures.bruno, Fixtures.cleo, Fixtures.me]
        let everyNth = storedThreadCount / threadCount
        var configuration = Configuration()
        configuration.busyMode = .timeout(30)
        let pool = try DatabasePool(path: url.path(percentEncoded: false), configuration: configuration)
        try pool.write { db in
            let insertThread = try db.makeStatement(sql: """
                INSERT INTO thread (id, subject, snippet, senderNames, lastMessageDate, messageCount, isUnread, isInInbox)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                """)
            let insertMessage = try db.makeStatement(sql: """
                INSERT INTO message (id, threadId, internalDate, snippet, subject, fromName, fromAddress,
                                     toAddresses, ccAddresses, replyToAddresses, rfc822MessageId)
                VALUES (?, ?, ?, ?, ?, ?, ?, '[]', '[]', '[]', ?)
                """)
            let insertLabel = try db.makeStatement(sql: "INSERT INTO messageLabel (messageId, labelId) VALUES (?, ?)")

            func addMessage(_ id: String, thread: String, minutes: Double, from: EmailAddress, subject: String, labels: [String]) throws {
                let date = Fixtures.start.addingTimeInterval(minutes * 60)
                try insertMessage.execute(arguments: [
                    id, thread, Int64(date.timeIntervalSince1970 * 1000), "Snippet of \(id)", subject,
                    from.name, from.address, "<\(id)@mail.example.com>",
                ])
                for label in labels { try insertLabel.execute(arguments: [id, label]) }
            }

            for n in 0..<storedThreadCount {
                let thread = "t\(n)"
                let inInbox = n.isMultiple(of: everyNth)
                let first = people[n % 4]
                let last = people[(n + 1) % 4]
                try insertThread.execute(arguments: [
                    thread, "Fixture thread \(n)", inInbox ? "Snippet of m\(n)b" : "Snippet of m\(n)a",
                    ThreadSummary.joinSenderNames(inInbox ? [first.displayName, last.displayName] : [first.displayName]),
                    Int64(Fixtures.start.addingTimeInterval((Double(n) + (inInbox ? 0.5 : 0)) * 60).timeIntervalSince1970 * 1000),
                    inInbox ? 2 : 1, inInbox && n.isMultiple(of: 3), inInbox,
                ])
                try addMessage("m\(n)a", thread: thread, minutes: Double(n), from: first,
                               subject: "Fixture thread \(n)", labels: inInbox ? [Label.inboxID] : [])
                guard inInbox else { continue }
                try addMessage("m\(n)b", thread: thread, minutes: Double(n) + 0.5, from: last,
                               subject: "Re: Fixture thread \(n)",
                               labels: n.isMultiple(of: 3) ? [Label.inboxID, Label.unreadID] : [Label.inboxID])
            }
        }
        try pool.close()
    }
}

private func ms(_ duration: Duration) -> String {
    let (seconds, attoseconds) = duration.components
    let milliseconds = Double(seconds) * 1_000 + Double(attoseconds) / 1e15
    return String(format: "%.1f ms", milliseconds)
}
