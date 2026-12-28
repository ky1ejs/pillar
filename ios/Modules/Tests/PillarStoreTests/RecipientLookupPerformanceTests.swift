import Foundation
import GRDB
import Testing
@testable import PillarStore

/// A recipient lookup returns its first 8 rows in under 50 ms, on the 55,000 messages `InboxPerformanceTests`
/// builds, leaving half of the spec's 100 ms from keystroke to suggestions for the view.
///
/// The fixture's four people would make every lookup trivial, so each message keeps its id, thread, date and labels
/// but gets a cast from `people`, thousands of made-up addresses on example.com and four of its subdomains: every
/// message Sam sent (each fourth) goes to two people and copies one, with Gmail's `SENT` label, and every other
/// message is from one person to Sam, every third copying another. Each lookup is timed on a store that is already
/// open, from the call to its rows, read on the store's reader as compose's lookup reads it. Three texts:
/// - `m`, which about half the addresses match, by a name, the address or the `mail` domain: the worst case, where
///   the most addresses are ranked.
/// - `may`, which a few match: the usual case.
/// - `studio.example.com`, a domain.
///
/// As in `SearchPerformanceTests`, the fastest of `samples` runs is held to the limit, since a shared runner's noise
/// only ever adds time, and every sample is printed and attached, with the device, the message count and the
/// distinct address count. Each answer is checked against the ranking worked out in Swift from the messages.
/// Nested in `InboxPerformanceTests`, which is serialized, so its fixture build doesn't run beside the others'.
extension InboxPerformanceTests {
    @Suite struct RecipientLookupPerformanceTests {
        static let samples = 5
        static let limit: Duration = .milliseconds(50)
        static let rows = 8

        static let firstNames = [
            "Ada", "Bruno", "Cleo", "Dara", "Eli", "Faye", "Gus", "Hana", "Ivo", "Jun", "Kit", "Lena", "Mara",
            "Mabel", "Milo", "Mina", "Max", "May", "Maya", "Mo", "Nell", "Omar", "Pia", "Quin", "Rhea", "Saul",
            "Tess", "Uma", "Vic", "Wren", "Xavi", "Yara", "Zed", "Abe", "Bea", "Cy", "Dot", "Edie", "Finn", "Gail",
        ]
        static let surnames = [
            "Lind", "Ortiz", "Grant", "Holt", "Marsh", "Moss", "Quill", "Fernsby", "Chen", "Patel", "Novak",
            "Reyes", "Okafor", "Silva", "Berg", "Kato", "Mendes", "Dunn", "Ivers", "Tull", "Ames", "Webb", "Yoon",
            "Moreau", "Hale", "Pike", "Rowe", "Sato", "Vance", "Wolfe",
        ]
        static let domains = [
            "example.com", "studio.example.com", "mail.example.com", "lists.example.com", "north.example.com",
        ]

        /// 40 first names by 30 surnames by 5 domains: 6,000 people.
        static let people: [EmailAddress] = domains.flatMap { domain in
            firstNames.flatMap { first in
                surnames.map { last in
                    EmailAddress(name: "\(first) \(last)", address: "\(first.lowercased()).\(last.lowercased())@\(domain)")
                }
            }
        }

        /// `InboxPerformanceTests.messages()` with each message's people taken from `people`.
        static func messages() -> [Message] {
            let count = people.count
            return InboxPerformanceTests.messages().enumerated().map { i, original in
                var message = original
                if original.headers.from == Fixtures.me {
                    message.labelIDs.insert(Label.sentID)
                    message.headers.to = [people[(i * 7) % count], people[(i * 13 + 1) % count]]
                    message.headers.cc = [people[(i * 31 + 2) % count]]
                } else {
                    message.headers.from = people[(i * 17 + 3) % count]
                    message.headers.to = [Fixtures.me]
                    message.headers.cc = i.isMultiple(of: 3) ? [people[(i * 11 + 5) % count]] : []
                }
                return message
            }
        }

        @Test func aLookupReturnsItsFirst8RowsInUnder50ms() throws {
            let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let url = folder.appending(path: "Fixture.sqlite")
            let messages = Self.messages()
            try FastFixture.write(messages, to: url)
            let store = try MailStore(url: url)
            try store.replaceSendAs([SendAsAddress(
                address: Fixtures.me.address, displayName: Fixtures.me.name, isPrimary: true, isDefault: true)])
            let expected = ExpectedRanking(messages, own: Fixtures.me.address)
            let clock = ContinuousClock()

            var lines: [String] = []
            var slowest: (text: String, fastest: Duration) = ("", .zero)
            for text in ["m", "may", "studio.example.com"] {
                var times: [Duration] = []
                var found: [RecipientSuggestion] = []
                for _ in 0..<Self.samples {
                    let started = clock.now
                    found = try store.reader.read { db in
                        try RecipientLookup.suggestions(matching: text, limit: Self.rows, db)
                    }
                    times.append(clock.now - started)
                }
                let fastest = try #require(times.min())
                let matching = expected.matching(text)
                lines.append("\"\(text)\" (\(matching.count) addresses match): \(found.count) rows, "
                    + "\(times.map(ms).joined(separator: " ")); fastest \(ms(fastest))")
                if fastest > slowest.fastest { slowest = (text, fastest) }
                #expect(found.map(\.address) == Array(matching.prefix(Self.rows)), "\"\(text)\" ranked differently")
                #expect(found.count == Self.rows)
            }
            // How long ranking a store's rows from scratch takes, as the fill after launch does once for a store
            // indexed before the ranking (`RecipientIndex.rebuildNextRankingBatch`), in all and in its longest
            // batch, which is how long it holds the writer at once; the answers stay the same. The store is left
            // as one indexed before the ranking has it, every row's `isSend` 0 and no person or name, so each
            // batch does its full work; rows already ranked would understate it.
            let pool = try DatabasePool(path: url.path(percentEncoded: false))
            try pool.write { db in
                try db.execute(sql: """
                    UPDATE recipientAddress SET isSend = 0;
                    DELETE FROM recipientPersonName;
                    DELETE FROM recipientPerson;
                    INSERT INTO \(RecipientIndex.rankingFillTable) (id) VALUES (1);
                    """)
            }
            var batches: [Duration] = []
            while true {
                let started = clock.now
                let done = try pool.write { db in
                    try RecipientIndex.rebuildNextRankingBatch(limit: MailStore.recipientRankingBatchSize, db)
                }
                batches.append(clock.now - started)
                if done { break }
            }
            try pool.close()
            let rebuild = batches.reduce(.zero, +)
            let longest = try #require(batches.max())
            #expect(try store.reader.read { try RecipientLookup.suggestions(matching: "m", limit: Self.rows, $0) }
                .map(\.address)
                == Array(expected.matching("m").prefix(Self.rows)))
            lines.append("ranking every row afresh \(ms(rebuild)) in \(batches.count) batches of "
                + "\(MailStore.recipientRankingBatchSize) rows, the longest \(ms(longest))")
            let device = ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] ?? "not a simulator"
            let timing = "PillarStore recipient lookup on \(device), \(messages.count) messages, "
                + "\(expected.addressCount) distinct addresses, first \(Self.rows) rows: "
                + lines.joined(separator: "; ") + "; limit \(ms(Self.limit))"
            print(timing)
            Attachment.record(timing, named: "recipient-lookup-timing.txt")
            #expect(slowest.fastest < Self.limit, "\"\(slowest.text)\" took \(slowest.fastest) at its fastest, over the \(Self.limit) limit: \(timing)")
        }
    }
}

/// The lookup's matching and ranking (decision 0103) worked out in Swift from the messages, for a fixture whose
/// addresses are all lower case and whose names are plain words.
private struct ExpectedRanking {
    struct Entry {
        var names: Set<String> = []
        var sent: Set<String> = []
        var lastSent: Date?
        var lastSeen: Date = .distantPast
    }

    private var entries: [String: Entry] = [:]

    init(_ messages: [Message], own: String) {
        for message in messages {
            let isSent = !message.labelIDs.contains(Label.draftID)
                && (message.labelIDs.contains(Label.sentID) || message.headers.from.address.lowercased() == own)
            for (role, addresses) in [
                ("from", [message.headers.from]), ("to", message.headers.to), ("cc", message.headers.cc),
                ("replyTo", message.headers.replyTo),
            ] {
                for address in addresses {
                    var entry = entries[address.address, default: Entry()]
                    if !address.name.isEmpty { entry.names.insert(address.name.lowercased()) }
                    entry.lastSeen = max(entry.lastSeen, message.internalDate)
                    if isSent, role == "to" || role == "cc" {
                        entry.sent.insert(message.id)
                        entry.lastSent = max(entry.lastSent ?? .distantPast, message.internalDate)
                    }
                    entries[address.address] = entry
                }
            }
        }
    }

    var addressCount: Int { entries.count }

    /// Every address `text` matches, best ranked first.
    func matching(_ text: String) -> [String] {
        let typed = text.lowercased()
        return entries.filter { address, entry in
            address.hasPrefix(typed) || address.split(separator: "@").last?.hasPrefix(typed) == true
                || (!typed.contains("@") && entry.names.contains { name in
                    name.split(separator: " ").contains { $0.hasPrefix(typed) }
                })
        }.sorted { a, b in
            let (x, y) = (a.value, b.value)
            if x.sent.count != y.sent.count { return x.sent.count > y.sent.count }
            if x.lastSent != y.lastSent { return (x.lastSent ?? .distantPast) > (y.lastSent ?? .distantPast) }
            if x.lastSeen != y.lastSeen { return x.lastSeen > y.lastSeen }
            return a.key < b.key
        }.map(\.key)
    }
}

private func ms(_ duration: Duration) -> String {
    let (seconds, attoseconds) = duration.components
    return String(format: "%.1f ms", Double(seconds) * 1_000 + Double(attoseconds) / 1e15)
}
