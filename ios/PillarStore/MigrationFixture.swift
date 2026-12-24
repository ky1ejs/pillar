#if DEBUG
import Foundation
import GRDB

extension MailStore {
    /// Builds the empty, synced v2 store an app-model test opens after an update. Uses the shipped migrations,
    /// so later schema additions cannot change the fixture. Excluded from the shipping store API.
    public static func makeEmptySyncedV2Fixture(at url: URL) throws {
        let queue = try DatabaseQueue(path: url.path(percentEncoded: false))
        try Schema.migrator.migrate(queue, upTo: Schema.v2)
        try queue.write { db in
            try db.execute(sql: "INSERT INTO syncState (id, historyId) VALUES (1, '42')")
        }
        try queue.close()
    }
}
#endif
