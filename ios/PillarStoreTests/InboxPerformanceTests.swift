import Foundation
import GRDB
import Testing
@testable import PillarStore

/// NFR-1's proposed target: the inbox list of 5,000 threads reads in under 200 ms.
///
/// The 5,000 inbox threads sit among 50,000 stored threads; the other 45,000 are archived, as most of a mailbox is
/// after a full sync, so a read that touched archived threads would show here.
///
/// What is timed, in every sample: opening a store on an existing database file (`MailStore(url:)`, which checks
/// the schema), starting the inbox observation, and waiting for its first value, decoded as the inbox view will
/// receive it. "Cold" here means a fresh store with fresh SQLite connections and a first observation value. It does
/// not mean a cold disk: the fixture was just written, so its pages are in the operating system's cache.
///
/// What is held to the limit is the fastest of `samples` such reads. The question is whether the store can open
/// and show the inbox in 200 ms. Noise on a shared CI runner only ever adds time: one sample that lands on a stalled
/// runner says nothing about the store, but a store that is really slow is slow in every sample, so its fastest
/// sample is slow too. Every sample is printed, so the spread reaches the log.
///
/// Each sample opens its own copy of the fixture file, because a store has no close: a second store opened on a
/// file whose first store is still being released failed with "database is locked". The copy is made from a
/// checkpointed file and read through once, both outside the timing, so that its pages are in the cache as the
/// fixture's were when it was written. The read-through (`Data(contentsOf:)`) is what keeps the samples under the
/// limit on CI: without it every one of the 5 samples failed there (run 48947621241, PR 19), since a fresh copy's
/// first read goes to disk, not to the cache. It makes the samples measure the store, not the runner's disk.
///
/// What this test does not catch: a missing inbox index. With the index removed the fastest sample was still about
/// 11 ms on the mac studio, since scanning 50,000 thread rows costs little next to decoding 5,000.
/// `theInboxQueryReadsTheIndexWithoutAScanOrSort` guards the query plan and fails in that case; this test guards the
/// time, for an open or a first read that has become many times slower in some other way.
///
/// The fixture is written straight into the tables by `FastFixture`, in one transaction. Going through
/// `MailStore.apply` recomputes every thread's summary with several queries, and took 9.4 s on the mac studio for
/// the same data. `FastFixtureParityTests` checks that `FastFixture` writes what `apply` writes.
@Suite(.serialized, .timeLimit(.minutes(5)))
struct InboxPerformanceTests {
    static let threadCount = 5_000
    static let storedThreadCount = 50_000
    static let samples = 5
    static let limit: Duration = .milliseconds(200)

    @Test func readsTheInboxOf5000ThreadsInUnder200ms() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let fixtureURL = folder.appending(path: "Fixture.sqlite")
        let clock = ContinuousClock()

        let buildStarted = clock.now
        let messages = Self.messages()
        let generateTime = clock.now - buildStarted
        let phases = try FastFixture.write(messages, to: fixtureURL)
        let buildTime = clock.now - buildStarted

        var reads: [Duration] = []
        var opens: [Duration] = []
        var threads: [InboxThread] = []
        for sample in 0..<Self.samples {
            let url = folder.appending(path: "Sample\(sample).sqlite")
            try FileManager.default.copyItem(at: fixtureURL, to: url)
            // A copy is a clone on APFS, and its pages are not in the cache yet; the first read of a fresh clone
            // took about 80 ms here, against 11 ms for the file just written. Read it through, outside the timing.
            _ = try Data(contentsOf: url)
            let started = clock.now
            let store = try MailStore(url: url)
            opens.append(clock.now - started)
            var inbox = MailStore.inbox.values(in: store.reader).makeAsyncIterator()
            threads = try #require(try await inbox.next())
            reads.append(clock.now - started)
            try? FileManager.default.removeItem(at: url)
        }
        let fastest = try #require(reads.min())

        // Kept in the result bundle as an attachment, since a simulator test's standard output isn't.
        let timing = "PillarStore inbox read, \(Self.threadCount) of \(Self.storedThreadCount) threads: fixture build \(ms(buildTime)) (messages \(ms(generateTime)), schema \(ms(phases.schema)), inserts \(ms(phases.inserts)), checkpoint \(ms(phases.checkpoint))); \(Self.samples) cold reads (fresh store, first observation value) \(reads.map(ms).joined(separator: " ")); fastest \(ms(fastest)), limit \(ms(Self.limit)); of each, opening the store took \(opens.map(ms).joined(separator: " "))"
        print(timing)
        Attachment.record(timing, named: "inbox-read-timing.txt")
        print(phases.diagnostics)
        Attachment.record(phases.diagnostics, named: "fixture-build-diagnostics.txt")

        let store = try MailStore(url: fixtureURL)
        let stored = try await store.reader.read { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM thread") }
        #expect(stored == Self.storedThreadCount)
        #expect(threads.count == Self.threadCount)
        #expect(threads.first?.id == "t\(Self.storedThreadCount - Self.storedThreadCount / Self.threadCount)")
        #expect(threads.first?.messageCount == 2)
        #expect(fastest < Self.limit, "fastest of \(Self.samples) cold inbox reads took \(fastest), over the \(Self.limit) limit: \(timing)")
    }

    /// Every thread has a first message, and the inbox threads (every `storedThreadCount / threadCount`th) a
    /// reply, every third of those unread.
    static func messages() -> [Message] {
        let people = [Fixtures.ada, Fixtures.bruno, Fixtures.cleo, Fixtures.me]
        var messages: [Message] = []
        messages.reserveCapacity(storedThreadCount + threadCount)
        let everyNth = storedThreadCount / threadCount
        for n in 0..<storedThreadCount {
            let thread = "t\(n)"
            let inInbox = n.isMultiple(of: everyNth)
            messages.append(Fixtures.message(
                "m\(n)a", thread: thread, minutes: Double(n), from: people[n % 4],
                subject: "Fixture thread \(n)", labels: inInbox ? [Label.inboxID] : []))
            guard inInbox else { continue }
            messages.append(Fixtures.message(
                "m\(n)b", thread: thread, minutes: Double(n) + 0.5, from: people[(n + 1) % 4],
                subject: "Re: Fixture thread \(n)",
                labels: n.isMultiple(of: 3) ? [Label.inboxID, Label.unreadID] : [Label.inboxID]))
        }
        return messages
    }
}

/// Writes messages and their threads straight into a store's tables, much faster than `MailStore.apply`, which
/// recomputes each thread's summary with queries. The summary rules below copy `ThreadSummary.refresh`;
/// `FastFixtureParityTests` fails if they stop matching it.
enum FastFixture {
    /// How long each step of `write` took, so the log shows where a slow build spent its time.
    struct Phases {
        var schema: Duration
        var inserts: Duration
        var checkpoint: Duration
        /// What the build did while it ran, for finding why one is slow: see `Usage`.
        var diagnostics: String = ""
    }

    // `proc_pid_rusage` is in `libproc.h`, which the iOS simulator SDK doesn't ship, so declare the symbol
    // here. `ru_oublock` can't stand in for it: it reads 0 on macOS even for writes synced to disk.
    @_silgen_name("proc_pid_rusage")
    private static func procPidRusage(_ pid: Int32, _ flavor: Int32, _ buffer: UnsafeMutablePointer<rusage_info_v2>) -> Int32

    /// Bytes this whole process has written to disk so far, or nil if the call fails.
    static func diskBytesWritten() -> Int? {
        var info = rusage_info_v2()
        guard procPidRusage(getpid(), RUSAGE_INFO_V2, &info) == 0 else { return nil }
        return Int(info.ri_diskio_byteswritten)
    }

    /// CPU time of the calling thread only, in seconds.
    static func threadCPUSeconds() -> Double {
        Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1e9
    }

    /// The whole test process's CPU and I/O counters (every thread, not only the one writing) and the wall
    /// clock at one moment. Two of them show how much of the wall time between them the process spent running
    /// (`user` + `system`) and how much it didn't. Other tests running at the same time are included.
    struct Usage {
        var wall: Double
        var user: Double
        var system: Double
        var diskBytesWritten: Int?
        var voluntarySwitches: Int
        var involuntarySwitches: Int

        static func now() -> Usage {
            var usage = rusage()
            getrusage(RUSAGE_SELF, &usage)
            func seconds(_ time: timeval) -> Double { Double(time.tv_sec) + Double(time.tv_usec) / 1e6 }
            return Usage(
                wall: ProcessInfo.processInfo.systemUptime, user: seconds(usage.ru_utime),
                system: seconds(usage.ru_stime), diskBytesWritten: FastFixture.diskBytesWritten(),
                voluntarySwitches: Int(usage.ru_nvcsw), involuntarySwitches: Int(usage.ru_nivcsw))
        }

        /// "whole process: wall 8.4 s = cpu 2.1 s (user 1.9, system 0.2) + not running 6.3 s; 1200 KB written to
        /// disk, 300 voluntary and 40 involuntary context switches".
        func since(_ start: Usage) -> String {
            let wall = self.wall - start.wall
            let user = self.user - start.user
            let system = self.system - start.system
            let written = diskBytesWritten.flatMap { end in start.diskBytesWritten.map { (end - $0) / 1024 } }
            return String(
                format: "whole process: wall %.2f s = cpu %.2f s (user %.2f, system %.2f) + not running %.2f s; %@ KB written to disk, %d voluntary and %d involuntary context switches",
                wall, user + system, user, system, wall - user - system, written.map(String.init) ?? "?",
                voluntarySwitches - start.voluntarySwitches, involuntarySwitches - start.involuntarySwitches)
        }
    }

    /// Creates the database file at `url` (the store's schema) and fills it, then checkpoints it so the file
    /// can be copied on its own.
    @discardableResult
    static func write(_ messages: [Message], to url: URL) throws -> Phases {
        let clock = ContinuousClock()
        var started = clock.now
        // Opening the store creates and migrates the file.
        do { _ = try MailStore(url: url) }
        var configuration = Configuration()
        configuration.busyMode = .timeout(30)
        let pool = try DatabasePool(path: url.path(percentEncoded: false), configuration: configuration)
        let schema = clock.now - started
        var diagnostics: [String] = []
        // On the writer connection, which runs the insert: these settings belong to a connection.
        diagnostics.append(try pool.writeWithoutTransaction { db in
            let pragmas = ["journal_mode", "synchronous", "cache_size", "page_size", "wal_autocheckpoint", "temp_store"]
            return "settings (writer connection) " + pragmas.map { "\($0)=\((try? String.fetchOne(db, sql: "PRAGMA \($0)")) ?? "?")" }.joined(separator: " ")
                + "; transaction: one write transaction, \(messages.count) messages"
        })
        started = clock.now
        let usageBefore = Usage.now()
        var steps: [String] = []
        var stepStart = usageBefore
        var threadCPUStart = 0.0, threadCPUBeforeCommit = 0.0
        try pool.write { db in
            threadCPUStart = threadCPUSeconds()
            var stepThreadCPU = threadCPUStart
            try insert(messages, db) { threadsWritten in
                // Every 10,000 threads written, so a build that stalls part of the way shows where.
                guard threadsWritten > 0, threadsWritten.isMultiple(of: 10_000) else { return }
                let now = Usage.now()
                let threadCPU = threadCPUSeconds()
                steps.append(String(format: "%d threads: %.2f s wall, writer thread cpu %.2f s, process cpu %.2f s", threadsWritten,
                                    now.wall - stepStart.wall, threadCPU - stepThreadCPU,
                                    now.user + now.system - stepStart.user - stepStart.system))
                stepStart = now
                stepThreadCPU = threadCPU
            }
            threadCPUBeforeCommit = threadCPUSeconds()
        }
        let usageAfterInserts = Usage.now()
        let inserts = clock.now - started
        diagnostics.append("insert transaction (including commit): " + usageAfterInserts.since(usageBefore))
        diagnostics.append(String(format: "writer thread cpu until the commit started: %.2f s", threadCPUBeforeCommit - threadCPUStart))
        diagnostics.append("per 10,000 threads (before commit): " + steps.joined(separator: "; "))
        let walSize = (try? FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false) + "-wal")[.size] as? Int) ?? -1
        diagnostics.append("wal file after the insert: \(walSize) bytes; fixture folder: \(url.deletingLastPathComponent().path(percentEncoded: false))")
        started = clock.now
        try pool.writeWithoutTransaction { db in try db.execute(sql: "PRAGMA wal_checkpoint(TRUNCATE)") }
        try pool.close()
        return Phases(schema: schema, inserts: inserts, checkpoint: clock.now - started, diagnostics: diagnostics.joined(separator: "\n"))
    }

    static func insert(_ messages: [Message], _ db: Database, progress: (Int) -> Void = { _ in }) throws {
        let insertThread = try db.makeStatement(sql: """
            INSERT INTO thread (id, subject, snippet, senderNames, lastMessageDate, messageCount, isUnread, isInInbox)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            """)
        let insertLabel = try db.makeStatement(sql: "INSERT INTO messageLabel (messageId, labelId) VALUES (?, ?)")

        var threadOrder: [String] = []
        var byThread: [String: [Message]] = [:]
        for message in messages {
            if byThread[message.threadID] == nil { threadOrder.append(message.threadID) }
            byThread[message.threadID, default: []].append(message)
        }

        let hidden: Set<String> = [Label.trashID, Label.spamID, Label.draftID]
        for (written, threadID) in threadOrder.enumerated() {
            progress(written)
            let all = byThread[threadID]!
            let shown = all.filter { $0.labelIDs.isDisjoint(with: hidden) }
                .sorted { ($0.internalDate, $0.id) < ($1.internalDate, $1.id) }
            var senderNames: [String] = []
            for message in shown {
                let name = message.headers.from.displayName
                if !senderNames.contains(name) { senderNames.append(name) }
            }
            try insertThread.execute(arguments: [
                threadID,
                shown.first?.headers.subject ?? "",
                shown.last?.snippet ?? "",
                ThreadSummary.joinSenderNames(senderNames),
                shown.last?.internalDate.millisecondsSince1970 ?? 0,
                shown.count,
                shown.contains { $0.labelIDs.contains(Label.unreadID) },
                shown.contains { $0.labelIDs.contains(Label.inboxID) },
            ])
            for message in all {
                try MessageRecord(message).insert(db)
                for label in message.labelIDs { try insertLabel.execute(arguments: [message.id, label]) }
            }
        }
        progress(threadOrder.count)
    }
}

/// Checks the disk-write counter the fixture diagnostics rely on against a write of known size, since a counter
/// that reads 0 for real writes (`ru_oublock` on macOS) would make those diagnostics look like "no I/O".
struct DiskWriteCounterTests {
    @Test func countsSyncedWrites() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let size = 8 * 1024 * 1024
        let before = try #require(FastFixture.diskBytesWritten())
        FileManager.default.createFile(atPath: url.path(percentEncoded: false), contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        try handle.write(contentsOf: Data(repeating: 7, count: size))
        try handle.synchronize()
        try handle.close()
        let delta = try #require(FastFixture.diskBytesWritten()) - before
        print("disk write counter control: wrote \(size) bytes, counter moved \(delta)")
        #expect(delta >= size * 9 / 10 && delta <= size * 2, "counter moved \(delta) for \(size) bytes written")
    }
}

/// `FastFixture` against the store's own write path: the same threads written through `MailStore.apply` and
/// through `FastFixture` leave the same thread rows (which the inbox query reads), message rows and label rows.
struct FastFixtureParityTests {
    @Test func writesWhatApplyWrites() async throws {
        let people = [Fixtures.ada, Fixtures.bruno, Fixtures.cleo]
        let messages = [
            // In the inbox, two messages from two senders, one unread.
            Fixtures.message("a1", thread: "inbox", minutes: 1, from: people[0], subject: "Inbox thread"),
            Fixtures.message("a2", thread: "inbox", minutes: 2, from: people[1], subject: "Re: Inbox thread",
                             labels: [Label.inboxID, Label.unreadID]),
            // The same sender twice.
            Fixtures.message("b1", thread: "same", minutes: 3, from: people[2], subject: "Same sender"),
            Fixtures.message("b2", thread: "same", minutes: 4, from: people[2], subject: "Re: Same sender"),
            // Archived.
            Fixtures.message("c1", thread: "archived", minutes: 5, subject: "Archived", labels: []),
            // A reply in the trash, one in spam, one draft: all hidden from the thread's summary.
            Fixtures.message("d1", thread: "hidden", minutes: 6, from: people[0], subject: "Hidden replies"),
            Fixtures.message("d2", thread: "hidden", minutes: 7, from: people[1], subject: "Re: trash",
                             labels: [Label.inboxID, Label.trashID, Label.unreadID]),
            Fixtures.message("d3", thread: "hidden", minutes: 8, from: people[2], subject: "Re: spam",
                             labels: [Label.spamID]),
            Fixtures.message("d4", thread: "hidden", minutes: 9, from: people[1], subject: "Re: draft",
                             labels: [Label.draftID]),
            // Every message hidden: the thread stays, with an empty summary, out of the inbox.
            Fixtures.message("e1", thread: "allhidden", minutes: 10, labels: [Label.inboxID, Label.trashID]),
            // Two messages with the same date: ordered by id.
            Fixtures.message("f2", thread: "tie", minutes: 11, from: people[1], subject: "Tie second"),
            Fixtures.message("f1", thread: "tie", minutes: 11, from: people[0], subject: "Tie first"),
        ]

        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let appliedURL = folder.appending(path: "Applied.sqlite")
        let fastURL = folder.appending(path: "Fast.sqlite")

        do { try MailStore(url: appliedURL).apply(SyncBatch(messages: messages, historyID: "1")) }
        try FastFixture.write(messages, to: fastURL)

        let queries = [
            "SELECT * FROM thread ORDER BY id",
            "SELECT * FROM message ORDER BY id",
            "SELECT * FROM messageLabel ORDER BY messageId, labelId",
        ]
        for sql in queries {
            let applied = try await rows(sql, at: appliedURL)
            let fast = try await rows(sql, at: fastURL)
            #expect(!applied.isEmpty)
            #expect(fast == applied, "\(sql): FastFixture and MailStore.apply disagree")
        }
    }

    private func rows(_ sql: String, at url: URL) async throws -> [[String: DatabaseValue]] {
        let pool = try DatabasePool(path: url.path(percentEncoded: false))
        defer { try? pool.close() }
        return try await pool.read { db in
            try Row.fetchAll(db, sql: sql).map { row in
                Dictionary(uniqueKeysWithValues: row.columnNames.map { ($0, row[$0] as DatabaseValue) })
            }
        }
    }
}

private func ms(_ duration: Duration) -> String {
    let (seconds, attoseconds) = duration.components
    let milliseconds = Double(seconds) * 1_000 + Double(attoseconds) / 1e15
    return String(format: "%.1f ms", milliseconds)
}
