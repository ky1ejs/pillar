import Foundation
import GRDB

/// Holds work to a promise in milliseconds on a machine of any speed, however busy: what it takes on the quiet Mac Studio.
///
/// Each sample times a fixed piece of SQL, the yardstick, and then the work, both in processor time of the thread that
/// runs them, so waiting for a processor or the disk counts for neither. A slow processor slows both. The fastest of
/// each is taken, since what other work does to the processor's caches only ever adds time.
///
/// The work must run on the thread that calls `measure`, as GRDB's synchronous reads and writes do.
struct QuietTime {
    /// About the least processor time the yardstick took on the Mac Studio (Apple M5 Max) in some 700 runs on
    /// 2026-12-29, in milliseconds.
    private static let yardstick = 6.0

    private let database: DatabaseQueue
    private var yardsticks: [Double] = []
    private var works: [Double] = []

    init() throws { database = try DatabaseQueue() }

    mutating func measure<Value>(_ work: () throws -> Value) throws -> Value {
        yardsticks.append(try Self.processorTime {
            _ = try database.read { db in
                try Int.fetchOne(db, sql: """
                    WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 60000)
                    SELECT SUM(length(printf('%d', i))) FROM n
                    """)
            }
        }.milliseconds)
        let (value, milliseconds) = try Self.processorTime(work)
        works.append(milliseconds)
        return value
    }

    /// The work's time in milliseconds, as the quiet Mac Studio would take it.
    var milliseconds: Double {
        guard let work = works.min(), let yardstick = yardsticks.min() else { return .infinity }
        return work / yardstick * Self.yardstick
    }

    /// For the log.
    var samples: String {
        let list = { (times: [Double]) in times.map { String(format: "%.1f", $0) }.joined(separator: " ") }
        return String(format: "%.1f ms", milliseconds)
            + " (processor time in ms: \(list(works)); the yardstick's, \(Self.yardstick) when quiet: \(list(yardsticks)))"
    }

    private static func processorTime<Value>(_ work: () throws -> Value) rethrows -> (value: Value, milliseconds: Double) {
        let started = FastFixture.threadCPUSeconds()
        let value = try work()
        return (value, (FastFixture.threadCPUSeconds() - started) * 1_000)
    }
}
