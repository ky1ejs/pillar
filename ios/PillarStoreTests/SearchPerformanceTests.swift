import Foundation
import GRDB
import Testing
@testable import PillarStore

/// A two-word search returns its first 50 rows in under 50 ms, on the store `InboxPerformanceTests` builds: 50,000
/// stored threads, 5,000 of them in the inbox, every message indexed.
///
/// Each search is timed on a store that is already open, from the call to its rows, as the search screen will make
/// it. Two queries, each in both scopes:
/// - `fixture thread`, which every one of the 55,000 messages matches: the worst case, where the most index rows are
///   read and the most threads walked.
/// - `thread 4999`, which a few match: the usual case.
///
/// As in `InboxPerformanceTests`, the fastest of `samples` runs is held to the limit, since a shared runner's noise
/// only ever adds time, and every sample is printed and attached. Nested in `InboxPerformanceTests`, which is
/// serialized, so the two fixture builds and timings don't run at the same time.
extension InboxPerformanceTests {
    @Suite struct SearchPerformanceTests {
        static let samples = 5
        static let limit: Duration = .milliseconds(50)

        @Test func aTwoWordSearchReturnsItsFirst50RowsInUnder50ms() throws {
            let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let url = folder.appending(path: "Fixture.sqlite")
            try FastFixture.write(InboxPerformanceTests.messages(), to: url)
            let store = try MailStore(url: url)
            let clock = ContinuousClock()

            var lines: [String] = []
            var slowest: (query: String, fastest: Duration) = ("", .zero)
            // "4999" is the start of 4999 and of 49990 to 49999; only the multiples of 10 are in the inbox.
            for (text, scope, expectedFirst, expectedCount) in [
                ("fixture thread", SearchScope.inbox, "t49990", 50),
                ("fixture thread", .everythingStored, "t49999", 50),
                ("thread 4999", .inbox, "t49990", 1),
                ("thread 4999", .everythingStored, "t49999", 11),
            ] {
                var times: [Duration] = []
                var rows: [InboxThread] = []
                for _ in 0..<Self.samples {
                    let started = clock.now
                    rows = try store.search(text, scope: scope, limit: 50)
                    times.append(clock.now - started)
                }
                let fastest = try #require(times.min())
                let name = "\"\(text)\" in \(scope)"
                lines.append("\(name): \(rows.count) rows, \(times.map(ms).joined(separator: " ")); fastest \(ms(fastest))")
                if fastest > slowest.fastest { slowest = (name, fastest) }
                #expect(rows.first?.id == expectedFirst, "\(name) began with \(rows.first?.id ?? "nothing")")
                #expect(rows.count == expectedCount, "\(name) found \(rows.count) rows")
            }
            let timing = "PillarStore search, \(InboxPerformanceTests.threadCount) of \(InboxPerformanceTests.storedThreadCount) threads, first 50 rows: "
                + lines.joined(separator: "; ") + "; limit \(ms(Self.limit))"
            print(timing)
            Attachment.record(timing, named: "search-timing.txt")
            #expect(slowest.fastest < Self.limit, "\(slowest.query) took \(slowest.fastest) at its fastest, over the \(Self.limit) limit: \(timing)")
        }
    }
}

private func ms(_ duration: Duration) -> String {
    let (seconds, attoseconds) = duration.components
    return String(format: "%.1f ms", Double(seconds) * 1_000 + Double(attoseconds) / 1e15)
}
