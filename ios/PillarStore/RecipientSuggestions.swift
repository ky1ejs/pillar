import Foundation
import GRDB

/// A person compose suggests as a recipient: an address from stored mail and the newest non-empty name stored mail
/// gave it, empty when none did. The address is as the recipient index keeps it, folded to lower case.
public struct RecipientSuggestion: Sendable, Hashable {
    public var name: String
    public var address: String

    public init(name: String, address: String) {
        self.name = name
        self.address = address
    }
}

/// Compose's recipient lookup (PILLAR-205, decision 0094): the people in stored mail whose name, address or domain
/// matches what is typed, read from the recipient index (`RecipientIndex`, decision 0093) and nothing else, so it
/// works with no connection.
///
/// A match is a prefix, ignoring case, of the address, of the domain after its `@`, or of a word of a name the
/// address was given; text with an `@` matches addresses only. Text of several words matches a name whose words
/// start with each of them. Each address is one result, with the newest non-empty name stored mail gave it, so two
/// people with one name and two addresses are two results. Results come newest mail first: by the newest stored
/// message that names the address, in any role. PILLAR-206 ranks them by who was emailed instead.
enum RecipientLookup {
    static func suggestions(matching text: String, limit: Int, _ db: Database) throws -> [RecipientSuggestion] {
        let typed = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !typed.isEmpty, limit > 0 else { return [] }
        // Every string that starts with `typed` sorts from `typed` up to `typed` followed by the last code point, so
        // the prefix match is a range over the address and domain indexes.
        var arguments: [String: (any DatabaseValueConvertible)?] = [
            "low": typed, "high": typed + "\u{10FFFF}", "limit": limit,
        ]
        var hits = """
            SELECT address FROM \(RecipientIndex.table) WHERE address >= :low AND address < :high
            UNION SELECT address FROM \(RecipientIndex.table) WHERE domain >= :low AND domain < :high
            """
        // Text with an `@` is the start of an address, so it isn't matched against names: "may@" is May's address,
        // not every May.
        if !typed.contains("@"), let names = namePrefixQuery(typed) {
            hits += """

                UNION SELECT r.address FROM \(RecipientIndex.nameTable) n
                JOIN \(RecipientIndex.table) r ON r.rowid = n.rowid
                WHERE \(RecipientIndex.nameTable) MATCH :names
                """
            arguments["names"] = names
        }
        return try Row.fetchAll(db, sql: """
            WITH hit(address) AS (\(hits))
            SELECT h.address,
              (SELECT x.name FROM \(RecipientIndex.table) x WHERE x.address = h.address AND x.name <> ''
               ORDER BY x.internalDate DESC, x.rowid DESC LIMIT 1) AS name,
              (SELECT max(x.internalDate) FROM \(RecipientIndex.table) x WHERE x.address = h.address) AS latest
            FROM hit h
            ORDER BY latest DESC, h.address
            LIMIT :limit
            """, arguments: StatementArguments(arguments)).map { row in
            RecipientSuggestion(name: row["name"] ?? "", address: row["address"])
        }
    }

    /// An FTS5 query matching names with a word starting with each word of `typed`, or nil when it has no word.
    /// Words are split as the name index's tokenizer splits them, on anything but letters and digits, and each is
    /// quoted, so nothing typed is read as FTS5 syntax.
    static func namePrefixQuery(_ typed: String) -> String? {
        let words = typed.unicodeScalars.split { !CharacterSet.alphanumerics.contains($0) }.map(String.init)
        guard !words.isEmpty else { return nil }
        return words.map { "\"\($0)\"*" }.joined(separator: " ")
    }
}

extension MailStore {
    /// The people in stored mail matching `text`, at most `limit`, newest mail first (`RecipientLookup`). Reads the
    /// local store only, on the store's reader rather than the caller's thread.
    public func recipientSuggestions(matching text: String, limit: Int = 8) async throws -> [RecipientSuggestion] {
        try await reader.read { db in try RecipientLookup.suggestions(matching: text, limit: limit, db) }
    }
}
