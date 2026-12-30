import Foundation
import GRDB
import SQLite3
import Synchronization
@testable import PillarStore

/// What a piece of SQL cost, counted and not timed, so a busy machine gives the same numbers as a quiet one. SQLite
/// counts each of them itself.
struct StoreWork: Sendable, CustomStringConvertible {
    /// Statements run to their end, the full-text index's own among them.
    var statements = 0
    /// Steps of SQLite's virtual machine: a few for each row a statement reads, tests, sorts or writes.
    var steps = 0
    /// Pages looked up, in the connection's cache or in the file. A row of a long mail takes several.
    var pages = 0

    static func - (after: StoreWork, before: StoreWork) -> StoreWork {
        StoreWork(statements: after.statements - before.statements, steps: after.steps - before.steps,
                  pages: after.pages - before.pages)
    }

    func isWithin(_ limit: StoreWork) -> Bool {
        statements <= limit.statements && steps <= limit.steps && pages <= limit.pages
    }

    var description: String { "\(statements) statements, \(steps) steps, \(pages) pages" }
}

/// Counts the work of every connection it is attached to, as each statement ends.
final class StoreWorkCounter: Sendable {
    private let done = Mutex<(statements: Int, steps: Int, pages: [OpaquePointer: Int])>((0, 0, [:]))

    var work: StoreWork {
        done.withLock { StoreWork(statements: $0.statements, steps: $0.steps, pages: $0.pages.values.reduce(0, +)) }
    }

    /// Opens the store file at `url` as `MailStore(url:)` does, migrations and all, and counts the work of each of its
    /// connections from the first statement. A `MailStore` lets no test at its connections before it has migrated.
    func open(_ url: URL) throws -> DatabasePool {
        var configuration = Configuration()
        configuration.prepareDatabase { [self] db in attach(to: db) }
        let pool = try DatabasePool(path: url.path(percentEncoded: false), configuration: configuration)
        try Schema.migrate(pool)
        return pool
    }

    /// The work `body` does, with nothing else at work on the counted connections.
    func work<Value>(of body: () throws -> Value) rethrows -> (value: Value, work: StoreWork) {
        let before = work
        let value = try body()
        return (value, work - before)
    }

    /// The pool's configuration keeps the counter, so it outlives the connection.
    private func attach(to db: Database) {
        sqlite3_trace_v2(db.sqliteConnection, UInt32(SQLITE_TRACE_PROFILE), { _, context, statement, _ in
            guard let context, let statement = statement.map(OpaquePointer.init) else { return 0 }
            Unmanaged<StoreWorkCounter>.fromOpaque(context).takeUnretainedValue().ended(statement)
            return 0
        }, Unmanaged.passUnretained(self).toOpaque())
    }

    private func ended(_ statement: OpaquePointer) {
        guard let connection = sqlite3_db_handle(statement) else { return }
        let steps = Int(sqlite3_stmt_status(statement, SQLITE_STMTSTATUS_VM_STEP, 1))
        let pages = [SQLITE_DBSTATUS_CACHE_HIT, SQLITE_DBSTATUS_CACHE_MISS].map { counter in
            var now: Int32 = 0, highest: Int32 = 0
            sqlite3_db_status(connection, counter, &now, &highest, 0)
            return Int(now)
        }
        done.withLock {
            $0.statements += 1
            $0.steps += steps
            $0.pages[connection] = pages.reduce(0, +)
        }
    }
}
