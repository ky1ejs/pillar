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

/// Compose's recipient lookup (PILLAR-205, decision 0102): the people in stored mail whose name, address or domain
/// matches what is typed, read from the recipient index (`RecipientIndex`, decision 0093) and nothing else, so it
/// works with no connection.
///
/// A match is a prefix, ignoring case, of the address, of the domain after its `@`, or of a word of a name the
/// address was given; text with an `@` matches addresses only. Text of several words matches a name whose words
/// start with each of them. Each address is one result, with the newest non-empty name stored mail gave it, so two
/// people with one name and two addresses are two results.
///
/// Results are ranked by who was emailed (PILLAR-206, decision 0103). An address the account emailed, in the To or
/// Cc of a message without Gmail's `DRAFT` label that has the `SENT` label or is from a sendable address (the primary
/// address or an accepted alias, `MailStore.fetchSendableAddresses`'s rule, compared without case), comes before
/// every address it never emailed (`RecipientIndex.sendSQL` is the rule).
/// Among emailed addresses, more sent messages rank higher, and for equal counts the newer send. Among the rest, the
/// newer stored mail naming the address in any role ranks higher. Ties left after that go by address, so the order is
/// the same on every call for the same store. The counts come from the ranking's one row per address, which
/// triggers keep in step with the index, the message's labels and the send-as list (`RecipientIndex`, "Ranking").
/// Until the ranking of rows stored before it is filled after launch, the lookup answers from what is ranked so far.
enum RecipientLookup {
    static func suggestions(matching text: String, limit: Int, _ db: Database) throws -> [RecipientSuggestion] {
        let typed = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !typed.isEmpty, limit > 0 else { return [] }
        // Every string that starts with `typed` sorts from `typed` up to `typed` followed by the last code point, so
        // the prefix match is a range over the address and domain indexes.
        var arguments: [String: (any DatabaseValueConvertible)?] = [
            "low": typed, "high": typed + "\u{10FFFF}", "limit": limit,
        ]
        // The matches and the ranking read the ranking's one row per address (`RecipientIndex.personTable`), not the
        // index's rows, so a text that thousands of addresses match ranks thousands of rows, not every row naming
        // them.
        var hits = """
            SELECT address FROM \(RecipientIndex.personTable) WHERE address >= :low AND address < :high
            UNION SELECT address FROM \(RecipientIndex.personTable) WHERE domain >= :low AND domain < :high
            """
        // Text with an `@` is the start of an address, so it isn't matched against names: "may@" is May's address,
        // not every May.
        if !typed.contains("@"), let names = namePrefixQuery(typed) {
            hits += """

                UNION SELECT n.address FROM \(RecipientIndex.personNameIndex) f
                JOIN \(RecipientIndex.personNameTable) n ON n.id = f.rowid
                WHERE \(RecipientIndex.personNameIndex) MATCH :names
                """
            arguments["names"] = names
        }
        // Only the rows kept look up their name, the newest non-empty one, through the index's rows.
        return try Row.fetchAll(db, sql: """
            WITH hit(address) AS (\(hits)),
            ranked AS (
              SELECT p.address, p.sentCount, p.lastSent, p.lastSeen
              FROM hit h JOIN \(RecipientIndex.personTable) p ON p.address = h.address
              ORDER BY p.sentCount DESC, p.lastSent DESC, p.lastSeen DESC, p.address
              LIMIT :limit
            )
            SELECT k.address,
              (SELECT x.name FROM \(RecipientIndex.table) x WHERE x.address = k.address AND x.name <> ''
               ORDER BY x.internalDate DESC, x.rowid DESC LIMIT 1) AS name
            FROM ranked k
            ORDER BY k.sentCount DESC, k.lastSent DESC, k.lastSeen DESC, k.address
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
    /// The people in stored mail matching `text`, at most `limit`, the people the account emailed first
    /// (`RecipientLookup`). Reads the
    /// local store only, on the store's reader rather than the caller's thread.
    public func recipientSuggestions(matching text: String, limit: Int = 8) async throws -> [RecipientSuggestion] {
        try await reader.read { db in try RecipientLookup.suggestions(matching: text, limit: limit, db) }
    }
}
