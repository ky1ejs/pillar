import Foundation
import GRDB
import Testing
@testable import PillarStore

/// A two-word search returns its first 50 rows in under 50 ms, on the store `InboxPerformanceTests` builds: 50,000
/// stored threads, 5,000 of them in the inbox, every message indexed.
///
/// Each search is measured on a store that is already open, from the call to its rows, as the search screen makes it.
/// Two queries, each in both scopes:
/// - `fixture thread`, which every one of the 55,000 messages matches: the worst case, where the most index rows are
///   read and the most threads walked.
/// - `thread 4999`, which a few match: the usual case.
///
/// As in `InboxPerformanceTests`, the 50 ms are processor time as the quiet Mac Studio would take it, and each search's
/// work has a limit of about twice what it took on 2026-12-29, when the slowest took 10 ms. Nested in
/// `InboxPerformanceTests`, which is serialized, so the two fixture builds don't run at the same time.
extension InboxPerformanceTests {
    @Suite struct SearchPerformanceTests {
        static let samples = 5
        static let limit = 50.0

        @Test func aTwoWordSearchReturnsItsFirst50RowsInUnder50ms() throws {
            let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let url = folder.appending(path: "Fixture.sqlite")
            try FastFixture.write(InboxPerformanceTests.messages(), to: url)
            let counter = StoreWorkCounter()
            let pool = try counter.open(url)

            // "4999" is the start of 4999 and of 49990 to 49999; only the multiples of 10 are in the inbox.
            for (text, scope, expectedFirst, expectedCount, steps, pages) in [
                ("fixture thread", SearchScope.inbox, "t49990", 50, 700_000, 5_000),
                ("fixture thread", .everythingStored, "t49999", 50, 700_000, 3_200),
                ("thread 4999", .inbox, "t49990", 1, 250_000, 11_000),
                ("thread 4999", .everythingStored, "t49999", 11, 1_500_000, 100_000),
            ] {
                // As `MailStore.search` reads it.
                let search = { try pool.read { db in try SearchIndex.search(text, scope: scope, limit: 50, db) } }
                let (rows, work) = try counter.work(of: search)
                var time = try QuietTime()
                for _ in 0..<Self.samples { _ = try time.measure(search) }

                let name = "\"\(text)\" in \(scope)"
                let limit = StoreWork(statements: 80, steps: steps, pages: pages)
                let cost = "PillarStore search, \(InboxPerformanceTests.threadCount) of \(InboxPerformanceTests.storedThreadCount) threads, first 50 rows of \(name): \(work), limit \(limit); \(time.samples), limit \(Self.limit)"
                print(cost)
                Attachment.record(cost, named: "search-cost.txt")
                #expect(rows.first?.id == expectedFirst, "\(name) began with \(rows.first?.id ?? "nothing")")
                #expect(rows.count == expectedCount, "\(name) found \(rows.count) rows")
                #expect(work.isWithin(limit), "\(name) ran \(work), over \(limit)")
                #expect(time.milliseconds < Self.limit, "\(name) took \(time.samples)")
            }
        }
    }
}
