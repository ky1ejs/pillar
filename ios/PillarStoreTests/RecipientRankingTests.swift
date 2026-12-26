import Foundation
import Testing
@testable import PillarStore

/// How compose's recipient lookup ranks the people it finds (`RecipientLookup`, decision 0103): the people the
/// account emailed first, by how often and then how lately, then everyone else by their newest mail. Every date is
/// fixed, a whole number of minutes after `Fixtures.start`; every address is on example.com.
@Suite(.timeLimit(.minutes(1)))
struct RecipientRankingTests {
    static let me = Fixtures.me
    static let alias = EmailAddress(name: "Sam at Work", address: "sam.alias@example.com")
    static let pendingAlias = EmailAddress(name: "Sam Pending", address: "sam.pending@example.com")
    static let mara = EmailAddress(name: "Mara Lind", address: "mara@example.com")
    static let mabel = EmailAddress(name: "Mabel Ortiz", address: "mabel@example.com")
    static let milo = EmailAddress(name: "Milo Grant", address: "milo@example.com")
    static let mina = EmailAddress(name: "Mina Holt", address: "mina@example.com")
    static let bruno = Fixtures.bruno

    static func message(
        _ id: String, minutes: Double, from: EmailAddress, to: [EmailAddress] = [me], cc: [EmailAddress] = [],
        replyTo: [EmailAddress] = [], labels: Set<String> = [Label.inboxID]
    ) -> Message {
        Message(
            id: id, threadID: "t-\(id)", internalDate: Fixtures.start.addingTimeInterval(minutes * 60),
            labelIDs: labels, snippet: "",
            headers: MessageHeaders(subject: "Weekend plans", from: from, to: to, cc: cc, replyTo: replyTo))
    }

    /// Mail sent by the account, with Gmail's `SENT` label.
    static func sent(_ id: String, minutes: Double, to: [EmailAddress], cc: [EmailAddress] = []) -> Message {
        message(id, minutes: minutes, from: me, to: to, cc: cc, labels: [Label.sentID])
    }

    /// A store with the account's send-as list: Sam's primary address, an accepted alias and a pending one.
    static func store(_ messages: [Message]) throws -> MailStore {
        let store = try MailStore.inMemory()
        try store.replaceSendAs([
            SendAsAddress(address: me.address, displayName: me.name, isPrimary: true, isDefault: true),
            SendAsAddress(address: alias.address, displayName: alias.name, verificationStatus: "accepted"),
            SendAsAddress(address: pendingAlias.address, displayName: pendingAlias.name, verificationStatus: "pending"),
        ])
        try store.apply(SyncBatch(messages: messages))
        return store
    }

    static func addresses(_ store: MailStore, _ text: String) async throws -> [String] {
        try await store.recipientSuggestions(matching: text).map(\.address)
    }

    // MARK: Every address in stored mail

    /// An address that is only ever in a message's To or Cc, never a sender, is found, by its address, its domain
    /// and its name.
    @Test func anAddressOnlyInToOrCcIsFound() async throws {
        let store = try Self.store([
            Self.message("m1", minutes: 1, from: Self.bruno, to: [Self.me, Self.mara], cc: [Self.milo]),
        ])
        #expect(try await Self.addresses(store, "mara") == ["mara@example.com"])
        #expect(try await Self.addresses(store, "grant") == ["milo@example.com"])
        #expect(try await store.recipientSuggestions(matching: "milo@") == [
            RecipientSuggestion(name: "Milo Grant", address: "milo@example.com"),
        ])
        #expect(try await Self.addresses(store, "example.com")
            == ["mara@example.com", "milo@example.com", "bruno@example.com", "sam@example.com"].sorted())
    }

    /// So is an address only ever in a Reply-To.
    @Test func anAddressOnlyInReplyToIsFound() async throws {
        let store = try Self.store([Self.message("m1", minutes: 1, from: Self.bruno, replyTo: [Self.mina])])
        #expect(try await Self.addresses(store, "mina") == ["mina@example.com"])
    }

    // MARK: The emailed first

    /// Mara, emailed once long ago, comes before Mabel and Milo, who wrote since and were never emailed.
    @Test func anEmailedAddressComesBeforeEveryOneNeverEmailed() async throws {
        let store = try Self.store([
            Self.sent("s1", minutes: 1, to: [Self.mara]),
            Self.message("m2", minutes: 20, from: Self.mabel),
            Self.message("m3", minutes: 30, from: Self.milo),
        ])
        #expect(try await Self.addresses(store, "m")
            == ["mara@example.com", "milo@example.com", "mabel@example.com"])
    }

    /// Cc counts as emailed, as To does.
    @Test func ccOfSentMailCountsAsEmailed() async throws {
        let store = try Self.store([
            Self.sent("s1", minutes: 1, to: [Self.bruno], cc: [Self.mara]),
            Self.message("m2", minutes: 20, from: Self.mabel),
        ])
        #expect(try await Self.addresses(store, "ma") == ["mara@example.com", "mabel@example.com"])
    }

    /// Mail from a sendable address counts as sent with no `SENT` label: the primary address and the accepted
    /// alias, in any case; mail from the pending alias doesn't.
    @Test func mailFromASendableAddressCountsAsSent() async throws {
        let store = try Self.store([
            Self.message("a1", minutes: 1, from: Self.me, to: [Self.mara]),
            Self.message("a2", minutes: 2, from: EmailAddress(name: "", address: "SAM.ALIAS@example.com"),
                         to: [Self.milo]),
            Self.message("a3", minutes: 3, from: Self.pendingAlias, to: [Self.mina]),
            Self.message("m4", minutes: 40, from: Self.mabel),
        ])
        #expect(try await Self.addresses(store, "m")
            == ["milo@example.com", "mara@example.com", "mabel@example.com", "mina@example.com"])
    }

    /// Being the sender or the Reply-To of sent mail isn't being emailed, and nor is being in the To of mail
    /// received.
    @Test func onlyToAndCcOfSentMailCount() async throws {
        let store = try Self.store([
            Self.message("s1", minutes: 1, from: Self.mara, to: [Self.bruno], replyTo: [Self.milo],
                         labels: [Label.sentID]),
            Self.message("m2", minutes: 2, from: Self.bruno, to: [Self.mabel]),
            Self.message("m3", minutes: 3, from: Self.mina),
        ])
        // Only Bruno was emailed; the rest by their newest mail: Mina and Sam (in m3's To) at 3, then by address.
        #expect(try await Self.addresses(store, "example")
            == ["bruno@example.com", "mina@example.com", "sam@example.com", "mabel@example.com",
                "mara@example.com", "milo@example.com"])
    }

    // MARK: Among the emailed

    /// Milo, emailed three times, comes before Mara, emailed twice, though Mara's last send is the newer.
    @Test func moreSendsRankHigher() async throws {
        let store = try Self.store([
            Self.sent("s1", minutes: 1, to: [Self.milo]),
            Self.sent("s2", minutes: 2, to: [Self.milo]),
            Self.sent("s3", minutes: 3, to: [Self.milo]),
            Self.sent("s4", minutes: 10, to: [Self.mara]),
            Self.sent("s5", minutes: 11, to: [Self.mara]),
        ])
        #expect(try await Self.addresses(store, "m") == ["milo@example.com", "mara@example.com"])
    }

    /// An address in both the To and the Cc of one sent message was emailed once.
    @Test func oneMessageIsOneSendWhateverItsRoles() async throws {
        let store = try Self.store([
            Self.sent("s1", minutes: 1, to: [Self.mara], cc: [Self.mara]),
            Self.sent("s2", minutes: 2, to: [Self.milo]),
        ])
        // One send each: the newer send, Milo's, first.
        #expect(try await Self.addresses(store, "m") == ["milo@example.com", "mara@example.com"])
    }

    /// For equal counts the newer send ranks higher, whatever mail came from either since.
    @Test func forEqualCountsTheNewerSendRanksHigher() async throws {
        let store = try Self.store([
            Self.sent("s1", minutes: 1, to: [Self.milo]),
            Self.sent("s2", minutes: 5, to: [Self.mara]),
            Self.sent("s3", minutes: 6, to: [Self.milo]),
            Self.sent("s4", minutes: 7, to: [Self.mara]),
            // Milo wrote last, which doesn't move him above Mara's newer send.
            Self.message("m5", minutes: 50, from: Self.milo),
        ])
        #expect(try await Self.addresses(store, "m") == ["mara@example.com", "milo@example.com"])
    }

    // MARK: Among the rest

    @Test func amongTheRestTheNewerMailRanksHigher() async throws {
        let store = try Self.store([
            Self.message("m1", minutes: 1, from: Self.milo),
            Self.message("m2", minutes: 2, from: Self.bruno, to: [Self.mara]),
            Self.message("m3", minutes: 3, from: Self.mabel),
            Self.message("m4", minutes: 4, from: Self.bruno, cc: [Self.milo]),
        ])
        #expect(try await Self.addresses(store, "m")
            == ["milo@example.com", "mabel@example.com", "mara@example.com"])
    }

    /// Addresses the rules can't tell apart come in address order, the same on every call.
    @Test func theOrderIsTheSameOnEveryCall() async throws {
        let store = try Self.store([
            Self.message("m1", minutes: 1, from: Self.bruno, to: [Self.milo, Self.mina, Self.mara, Self.mabel]),
            Self.sent("s2", minutes: 2, to: [Self.milo, Self.mara]),
        ])
        let first = try await Self.addresses(store, "m")
        #expect(first == ["mara@example.com", "milo@example.com", "mabel@example.com", "mina@example.com"])
        for _ in 0..<5 {
            #expect(try await Self.addresses(store, "m") == first)
        }
    }

    /// The limit keeps the highest ranked, so an emailed address is listed though eight newer senders match.
    @Test func theLimitKeepsTheHighestRanked() async throws {
        var messages = (1...10).map {
            Self.message("m\($0)", minutes: Double(100 + $0),
                         from: EmailAddress(name: "Mo \($0)", address: "mo\($0)@example.com"))
        }
        messages.append(Self.sent("s1", minutes: 1, to: [Self.mara]))
        let store = try Self.store(messages)
        let found = try await Self.addresses(store, "m")
        #expect(found.count == 8)
        #expect(found.first == "mara@example.com")
        #expect(Array(found.dropFirst()) == (4...10).reversed().map { "mo\($0)@example.com" })
    }

    // MARK: Following the store

    /// Whether mail was sent is read as the lookup runs: a `SENT` label added later makes its To emailed, and
    /// taking it off undoes that.
    @Test func aRelabelMovesAnAddress() async throws {
        let store = try Self.store([
            Self.message("m1", minutes: 1, from: Self.bruno, to: [Self.mara]),
            Self.message("m2", minutes: 2, from: Self.milo),
        ])
        #expect(try await Self.addresses(store, "m") == ["milo@example.com", "mara@example.com"])
        try store.apply(SyncBatch(labelChanges: [LabelChange(messageID: "m1", added: [Label.sentID])]))
        #expect(try await Self.addresses(store, "m") == ["mara@example.com", "milo@example.com"])
        try store.apply(SyncBatch(labelChanges: [LabelChange(messageID: "m1", removed: [Label.sentID])]))
        #expect(try await Self.addresses(store, "m") == ["milo@example.com", "mara@example.com"])
    }

    /// A deleted message's addresses are gone from the next lookup, and its sends no longer count.
    @Test func aDeletedMessagesAddressesAreGone() async throws {
        let store = try Self.store([
            Self.sent("s1", minutes: 1, to: [Self.mara]),
            Self.message("m2", minutes: 2, from: Self.milo, cc: [Self.mina]),
            Self.message("m3", minutes: 3, from: Self.mabel),
        ])
        #expect(try await Self.addresses(store, "m")
            == ["mara@example.com", "mabel@example.com", "milo@example.com", "mina@example.com"])
        try store.apply(SyncBatch(deletedMessageIDs: ["m2", "s1"]))
        #expect(try await Self.addresses(store, "m") == ["mabel@example.com"])
        #expect(try await Self.addresses(store, "mina").isEmpty)
    }

    /// A store emptied at sign-out suggests no one.
    @Test func anEmptiedStoreSuggestsNoOne() async throws {
        let store = try Self.store([
            Self.sent("s1", minutes: 1, to: [Self.mara]),
            Self.message("m2", minutes: 2, from: Self.milo),
        ])
        #expect(try await !Self.addresses(store, "m").isEmpty)
        try store.eraseAll()
        #expect(try await Self.addresses(store, "m").isEmpty)
        #expect(try await Self.addresses(store, "example").isEmpty)
    }
}
