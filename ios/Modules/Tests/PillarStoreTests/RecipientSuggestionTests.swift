import Foundation
import Testing
@testable import PillarStore

/// Compose's recipient lookup over stored mail (`RecipientLookup`, decision 0102). Every address is on example.com.
@Suite(.timeLimit(.minutes(10)))
struct RecipientSuggestionTests {
    static let mayaChen = EmailAddress(name: "Maya Chen", address: "maya@example.com")
    static let studioMaya = EmailAddress(name: "Maya Chen", address: "mchen@studio.example.com")
    static let mayPatel = EmailAddress(name: "May Patel", address: "may@example.com")
    static let bruno = EmailAddress(name: "Bruno Quill", address: "bruno@example.com")

    static func message(
        _ id: String, minutes: Double, from: EmailAddress, to: [EmailAddress] = [Fixtures.me]
    ) -> Message {
        Message(
            id: id, threadID: "t-\(id)", internalDate: Fixtures.start.addingTimeInterval(minutes * 60),
            labelIDs: [Label.inboxID], snippet: "",
            headers: MessageHeaders(subject: "Weekend plans", from: from, to: to))
    }

    /// Mail from the two Maya Chens and May Patel, and from Bruno, May Patel's the newest and Maya's the oldest.
    static func store() throws -> MailStore {
        let store = try MailStore.inMemory()
        try store.apply(SyncBatch(messages: [
            message("m1", minutes: 1, from: mayaChen),
            message("m2", minutes: 2, from: studioMaya),
            message("m3", minutes: 3, from: mayPatel),
            message("m4", minutes: 4, from: bruno),
        ]))
        return store
    }

    @Test func aNameMatchesByThePrefixOfAnyOfItsWords() async throws {
        let store = try Self.store()
        #expect(try await store.recipientSuggestions(matching: "chen") == [Self.studioMaya, Self.mayaChen].map(Self.row))
        #expect(try await store.recipientSuggestions(matching: "pat") == [Self.row(Self.mayPatel)])
        #expect(try await store.recipientSuggestions(matching: "maya ch") == [Self.studioMaya, Self.mayaChen].map(Self.row))
    }

    @Test func anAddressMatchesByItsPrefix() async throws {
        let store = try Self.store()
        #expect(try await store.recipientSuggestions(matching: "mchen") == [Self.row(Self.studioMaya)])
        #expect(try await store.recipientSuggestions(matching: "may@") == [Self.row(Self.mayPatel)])
        // Not by text inside it.
        #expect(try await store.recipientSuggestions(matching: "uno").isEmpty)
    }

    @Test func aDomainMatchesByItsPrefix() async throws {
        let store = try Self.store()
        #expect(try await store.recipientSuggestions(matching: "studio") == [Self.row(Self.studioMaya)])
        #expect(try await store.recipientSuggestions(matching: "studio.example.c") == [Self.row(Self.studioMaya)])
    }

    @Test func caseIsIgnored() async throws {
        let store = try Self.store()
        #expect(try await store.recipientSuggestions(matching: "MAYA") == [Self.studioMaya, Self.mayaChen].map(Self.row))
        #expect(try await store.recipientSuggestions(matching: "Studio") == [Self.row(Self.studioMaya)])
        #expect(try await store.recipientSuggestions(matching: "BRUNO@EX") == [Self.row(Self.bruno)])
    }

    /// "may" matches both Maya Chens and May Patel, newest mail first, each once.
    @Test func theTwoMayaChensAreTwoResults() async throws {
        let store = try Self.store()
        #expect(try await store.recipientSuggestions(matching: "may")
            == [Self.mayPatel, Self.studioMaya, Self.mayaChen].map(Self.row))
    }

    /// An address in several messages, roles and cases is one result, with the newest non-empty name, and ordered
    /// by its newest mail.
    @Test func anAddressIsOneResultWithItsNewestName() async throws {
        let store = try Self.store()
        try store.apply(SyncBatch(messages: [
            Self.message("m5", minutes: 5, from: Fixtures.me,
                         to: [EmailAddress(name: "Maya C.", address: "Maya@Example.com")]),
            Self.message("m6", minutes: 6, from: EmailAddress(name: "", address: "MAYA@example.com")),
        ]))
        #expect(try await store.recipientSuggestions(matching: "may") == [
            RecipientSuggestion(name: "Maya C.", address: "maya@example.com"),
            Self.row(Self.mayPatel), Self.row(Self.studioMaya),
        ])
    }

    @Test func aPersonWithNoNameHasAnEmptyName() async throws {
        let store = try MailStore.inMemory()
        try store.apply(SyncBatch(messages: [Self.message("m1", minutes: 1, from: Fixtures.cleo)]))
        #expect(try await store.recipientSuggestions(matching: "cleo")
            == [RecipientSuggestion(name: "", address: "cleo@example.com")])
    }

    @Test func textThatMatchesNothingFindsNoOne() async throws {
        let store = try Self.store()
        #expect(try await store.recipientSuggestions(matching: "zed").isEmpty)
        #expect(try await store.recipientSuggestions(matching: "  ").isEmpty)
        // FTS5 syntax is matched as text, not read.
        #expect(try await store.recipientSuggestions(matching: "\"ma* OR").isEmpty)
    }

    @Test func theLimitKeepsTheNewest() async throws {
        let store = try Self.store()
        #expect(try await store.recipientSuggestions(matching: "may", limit: 2)
            == [Self.mayPatel, Self.studioMaya].map(Self.row))
    }

    static func row(_ address: EmailAddress) -> RecipientSuggestion {
        RecipientSuggestion(name: address.name, address: address.address)
    }
}
