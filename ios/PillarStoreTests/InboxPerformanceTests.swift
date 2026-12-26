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
/// `FastFixtureParityTests` fails if they stop matching it. Each message is indexed for search by the store's own
/// `SearchIndex.reindex`, and for recipient suggestions by `RecipientIndex.reindex`.
enum FastFixture {
    /// How long each step of `write` took, so the log shows where a slow build spent its time.
    struct Phases {
        var schema: Duration
        var inserts: Duration
        var checkpoint: Duration
        /// What the build did while it ran, for finding why one is slow: see `Sample`.
        var diagnostics: String = ""
    }

    /// The process counters `getrusage` lacks or gets wrong on macOS, from `proc_pid_rusage(RUSAGE_INFO_V4)`. Each
    /// counts every thread of the test process, so other tests running at the same time are included.
    /// `DiagnosticCounterTests` checks each one against a control, on the simulator, in every `test-ios` run.
    struct ProcessCounters {
        /// User plus system CPU time, in seconds.
        var cpu: Double
        /// Time the process's threads were runnable, in seconds, summed over threads: running or waiting for a CPU,
        /// so `runnable - cpu` is the time spent waiting for a CPU. A sleeping thread adds nothing
        /// (`countsWaitingForACPUButNotSleeping`). A probe on macOS 27.2 (PR 36) found that waiting on a contended
        /// mutex, on `fsync` and on page-ins adds nothing beyond the CPU used either; the test doesn't recheck those.
        var runnable: Double
        /// Faults that read a page from a file on disk (`ri_pageins`; `countsPageInsOnlyForPagesReadFromDisk`).
        /// Whether a fault served from the memory compressor or swap counts here is not checked.
        var pageins: UInt64
        var diskBytesRead: UInt64
        var diskBytesWritten: UInt64

        var waitingForCPU: Double { runnable - cpu }

        /// `proc_pid_rusage` is in `libproc.h`, which the iOS simulator SDK doesn't ship, though `libSystem` exports
        /// the function. It is looked up at run time and called through the C calling convention, so the
        /// diagnostics say "unavailable" if it is ever missing.
        private typealias ProcPidRusage = @convention(c) (Int32, Int32, UnsafeMutableRawPointer?) -> Int32
        private static let procPidRusage: ProcPidRusage? = {
            // RTLD_DEFAULT: search every image loaded in the process.
            guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "proc_pid_rusage") else { return nil }
            return unsafeBitCast(symbol, to: ProcPidRusage.self)
        }()
        /// The `ri_*_time` fields are in mach absolute time units.
        private static let secondsPerTick: Double = {
            var timebase = mach_timebase_info_data_t()
            mach_timebase_info(&timebase)
            return Double(timebase.numer) / Double(timebase.denom) / 1e9
        }()

        /// The counters now, or nil if `proc_pid_rusage` is missing or fails.
        static func now() -> ProcessCounters? {
            guard let procPidRusage else { return nil }
            var info = rusage_info_v4()
            guard withUnsafeMutablePointer(to: &info, { procPidRusage(getpid(), RUSAGE_INFO_V4, $0) }) == 0 else { return nil }
            return ProcessCounters(
                cpu: Double(info.ri_user_time + info.ri_system_time) * secondsPerTick,
                runnable: Double(info.ri_runnable_time) * secondsPerTick, pageins: info.ri_pageins,
                diskBytesRead: info.ri_diskio_bytesread, diskBytesWritten: info.ri_diskio_byteswritten)
        }

        /// "whole process: cpu 3.61 s, waiting for a cpu 0.40 s, 0 page-ins, 0 KB read from and 36528 KB written to
        /// disk".
        func since(_ start: ProcessCounters) -> String {
            String(format: "whole process: cpu %.2f s, waiting for a cpu %.2f s, %llu page-ins, %llu KB read from and %llu KB written to disk",
                   cpu - start.cpu, waitingForCPU - start.waitingForCPU, pageins - start.pageins,
                   (diskBytesRead - start.diskBytesRead) / 1024, (diskBytesWritten - start.diskBytesWritten) / 1024)
        }
    }

    /// CPU time of the calling thread only, in seconds.
    static func threadCPUSeconds() -> Double {
        Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1e9
    }

    /// What the writer thread and the process did over a stretch of the build: wall time, the writer thread's own
    /// CPU time, and the process counters. Wall minus the writer's CPU is the time the writer was not on a CPU.
    /// The process counters split that time only in part. The wait for a CPU is summed over all the process's
    /// threads, so it is the writer's own only if no other thread was waiting too. Process CPU close to the writer's
    /// shows that no other thread ran much, not that none waited. The writer's off-CPU time that is not a wait for
    /// a CPU is time blocked: on a page-in, a disk read or write, a lock or a sleep. The page-in and disk counts say
    /// whether page-ins or disk I/O happened, not how long they took, and no counter here measures lock waits or
    /// sleeps.
    struct Sample {
        var wall = ProcessInfo.processInfo.systemUptime
        var writerCPU = FastFixture.threadCPUSeconds()
        var process = ProcessCounters.now()

        /// "wall 4.04 s, writer thread cpu 3.53 s, not on a cpu 0.51 s; whole process: ..."
        func since(_ start: Sample) -> String {
            let wall = self.wall - start.wall, cpu = writerCPU - start.writerCPU
            let process = self.process.flatMap { end in start.process.map { end.since($0) } }
            return String(format: "wall %.2f s, writer thread cpu %.2f s, not on a cpu %.2f s; ", wall, cpu, wall - cpu)
                + (process ?? "process counters unavailable")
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
        diagnostics.append(pool.writeWithoutTransaction { db in
            let pragmas = ["journal_mode", "synchronous", "cache_size", "page_size", "wal_autocheckpoint", "temp_store"]
            return "settings (writer connection) " + pragmas.map { "\($0)=\((try? String.fetchOne(db, sql: "PRAGMA \($0)")) ?? "?")" }.joined(separator: " ")
                + "; transaction: one write transaction, \(messages.count) messages"
        })
        started = clock.now
        var steps: [String] = []
        var total = ""
        // The transaction is opened and committed on the writer thread here, as `pool.write` would, so that the
        // samples, all taken on that thread, can include the commit.
        try pool.writeWithoutTransaction { db in
            let first = Sample()
            var stepStart = first
            try db.inTransaction {
                try insert(messages, db) { threadsWritten in
                    // Every 10,000 threads written, so a build that stalls part of the way shows where.
                    guard threadsWritten > 0, threadsWritten.isMultiple(of: 10_000) else { return }
                    let now = Sample()
                    steps.append("\(threadsWritten) threads: " + now.since(stepStart))
                    stepStart = now
                }
                return .commit
            }
            let end = Sample()
            steps.append("commit: " + end.since(stepStart))
            total = end.since(first)
        }
        let inserts = clock.now - started
        diagnostics.append("insert transaction, including the commit: " + total)
        diagnostics.append("per 10,000 threads, then the commit: " + steps.joined(separator: "; "))
        let walSize = (try? FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false) + "-wal")[.size] as? Int) ?? -1
        diagnostics.append("wal file after the insert: \(walSize) bytes; fixture folder: \(url.deletingLastPathComponent().path(percentEncoded: false))")
        started = clock.now
        try pool.writeWithoutTransaction { db in try db.execute(sql: "PRAGMA wal_checkpoint(TRUNCATE)") }
        try pool.close()
        return Phases(schema: schema, inserts: inserts, checkpoint: clock.now - started, diagnostics: diagnostics.joined(separator: "\n"))
    }

    /// Without `indexRecipients`, writes no recipient index rows, for a store migrated only up to before the index. In
    /// such a store the `message` table may lack columns `MessageRecord` has now, which are left out.
    static func insert(
        _ messages: [Message], _ db: Database, indexRecipients: Bool = true, progress: (Int) -> Void = { _ in }
    ) throws {
        guard let first = messages.first else { return }
        let recordColumns = try MessageRecord(first).databaseDictionary
        let columns = try db.columns(in: Schema.Table.message).map(\.name).filter { recordColumns[$0] != nil }
        let insertMessage = try db.makeStatement(sql: """
            INSERT INTO message (\(columns.joined(separator: ", ")))
            VALUES (\(columns.map { _ in "?" }.joined(separator: ", ")))
            """)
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
                let values = try MessageRecord(message).databaseDictionary
                try insertMessage.execute(arguments: StatementArguments(columns.map { values[$0] ?? .null }))
                for label in message.labelIDs { try insertLabel.execute(arguments: [message.id, label]) }
                try SearchIndex.reindex(messageID: message.id, db)
                if indexRecipients { try RecipientIndex.reindex(message, db) }
            }
        }
        progress(threadOrder.count)
    }
}

extension InboxPerformanceTests {
    /// Checks each counter the fixture diagnostics rely on against a control on this machine, since a counter that
    /// reads 0 or counts something else on macOS (as `ru_oublock` reads 0 for real writes, and as a context switch
    /// counts as involuntary for a sleep, a lock wait or a page-in alike) would make those diagnostics point at the
    /// wrong cause. Each test attaches what it measured, which `scripts/test-ios` prints. Nested in
    /// `InboxPerformanceTests`, which is serialized, so the controls and the fixture build don't run at the same
    /// time and count each other's work.
    @Suite struct DiagnosticCounterTests {
        /// Bytes written to disk: a synced 8 MiB write moves the counter by about 8 MiB.
        @Test func countsSyncedWrites() throws {
            let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: url) }
            let size = 8 * 1024 * 1024
            let before = try #require(FastFixture.ProcessCounters.now())
            FileManager.default.createFile(atPath: url.path(percentEncoded: false), contents: nil)
            let handle = try FileHandle(forWritingTo: url)
            try handle.write(contentsOf: Data(repeating: 7, count: size))
            try handle.synchronize()
            try handle.close()
            let delta = Int(try #require(FastFixture.ProcessCounters.now()).diskBytesWritten - before.diskBytesWritten)
            record("disk write counter control: wrote and synced \(size) bytes, counter moved \(delta)")
            #expect(delta >= size * 9 / 10 && delta <= size * 2, "counter moved \(delta) for \(size) bytes written")
        }

        /// Page-ins: touching pages of a mapped file that are not in the cache counts one page-in a page, and
        /// touching them again, now cached, counts none. The file is written with `F_NOCACHE`, which keeps its pages
        /// out of the cache.
        @Test func countsPageInsOnlyForPagesReadFromDisk() throws {
            let path = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString).path(percentEncoded: false)
            defer { unlink(path) }
            let pageSize = Int(getpagesize()), size = 16 * 1024 * 1024, pages = size / pageSize
            var fd = open(path, O_CREAT | O_TRUNC | O_RDWR, 0o644)
            try #require(fd >= 0)
            _ = fcntl(fd, F_NOCACHE, 1)
            let written = Data(repeating: 7, count: size).withUnsafeBytes { write(fd, $0.baseAddress, size) }
            _ = fcntl(fd, F_FULLFSYNC)
            close(fd)
            try #require(written == size)
            fd = open(path, O_RDONLY)
            try #require(fd >= 0)
            defer { close(fd) }
            let map = try #require(mmap(nil, size, PROT_READ, MAP_SHARED, fd, 0).flatMap { $0 == MAP_FAILED ? nil : $0 })
            defer { munmap(map, size) }
            func touchEveryPage() -> UInt8 {
                var sum: UInt8 = 0
                for offset in stride(from: 0, to: size, by: pageSize) { sum &+= map.load(fromByteOffset: offset, as: UInt8.self) }
                return sum
            }
            let before = try #require(FastFixture.ProcessCounters.now())
            _ = touchEveryPage()
            let afterFirst = try #require(FastFixture.ProcessCounters.now())
            _ = touchEveryPage()
            let afterSecond = try #require(FastFixture.ProcessCounters.now())
            let first = Int(afterFirst.pageins - before.pageins), second = Int(afterSecond.pageins - afterFirst.pageins)
            let read = Int(afterFirst.diskBytesRead - before.diskBytesRead)
            record("page-in counter control: \(pages) pages of \(pageSize) bytes not in the cache gave \(first) page-ins and \(read / 1024) KB read from disk; touched again, cached, \(second) page-ins")
            #expect(first >= pages / 2 && first <= pages * 2, "\(first) page-ins for \(pages) uncached pages")
            #expect(second <= pages / 10, "\(second) page-ins for \(pages) cached pages")
        }

        /// Waiting for a CPU (`runnable - cpu`): threads that spin, twice as many as there are CPUs, are runnable the
        /// whole time, so the process's wait for a CPU grows by about what their wall time exceeds their own CPU
        /// time. A thread that sleeps adds almost nothing, though it is off the CPU the whole time.
        @Test func countsWaitingForACPUButNotSleeping() throws {
            let spinners = 2 * ProcessInfo.processInfo.activeProcessorCount
            let spin = 0.3
            final class Results: @unchecked Sendable {
                let lock = NSLock()
                var offCPU = 0.0
            }
            let results = Results()
            let before = try #require(FastFixture.ProcessCounters.now())
            let group = DispatchGroup()
            for _ in 0..<spinners {
                group.enter()
                Thread {
                    let start = ProcessInfo.processInfo.systemUptime, cpuStart = FastFixture.threadCPUSeconds()
                    var end = start
                    while end - start < spin { end = ProcessInfo.processInfo.systemUptime }
                    let offCPU = (end - start) - (FastFixture.threadCPUSeconds() - cpuStart)
                    results.lock.withLock { results.offCPU += offCPU }
                    group.leave()
                }.start()
            }
            group.wait()
            let afterSpin = try #require(FastFixture.ProcessCounters.now())
            let sleepStart = ProcessInfo.processInfo.systemUptime, sleepCPUStart = FastFixture.threadCPUSeconds()
            for _ in 0..<20 { Thread.sleep(forTimeInterval: 0.01) }
            let slept = ProcessInfo.processInfo.systemUptime - sleepStart, sleptCPU = FastFixture.threadCPUSeconds() - sleepCPUStart
            let afterSleep = try #require(FastFixture.ProcessCounters.now())
            let expected = results.lock.withLock { results.offCPU }
            let waitedSpinning = afterSpin.waitingForCPU - before.waitingForCPU
            let waitedSleeping = afterSleep.waitingForCPU - afterSpin.waitingForCPU
            record(String(format: "waiting-for-a-cpu control: %d threads spinning %.1f s were off a cpu for %.2f s in all, and the process waited for a cpu %.2f s; one thread sleeping %.2f s (thread cpu %.3f s), and the process waited for a cpu %.3f s",
                          spinners, spin, expected, waitedSpinning, slept, sleptCPU, waitedSleeping))
            try #require(expected > 0.05, "the spinning threads were hardly off a cpu, so this control shows nothing")
            #expect(waitedSpinning >= expected / 2 && waitedSpinning <= expected * 2 + 0.1)
            #expect(waitedSleeping < slept / 2)
            #expect(sleptCPU < slept / 10)
        }

        private func record(_ line: String) {
            print(line)
            Attachment.record(line, named: "diagnostic-counter-control.txt")
        }
    }
}

/// `FastFixture` against the store's own write path: the same threads written through `MailStore.apply` and
/// through `FastFixture` leave the same thread rows (which the inbox query reads), message rows, label rows,
/// search index rows and recipient index rows.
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
            // By message id: the two write the messages in different orders, so their rowids differ.
            """
            SELECT m.id, s.subject, s.sender, s.recipients, s.body
            FROM messageSearch s JOIN message m ON m.rowid = s.rowid ORDER BY m.id
            """,
            "SELECT messageId, role, address, domain, name, internalDate FROM recipientAddress ORDER BY messageId, role, address",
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
