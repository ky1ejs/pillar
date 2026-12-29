import Foundation
import GRDB
import Testing
@testable import PillarStore

/// The send-as addresses the From picker reads (FR-21). Every address is made up, on example.com.
@Suite(.timeLimit(.minutes(10)))
struct SendAsTests {
    static let primary = SendAsAddress(
        address: "sam@example.com", displayName: "Sam Tester", isPrimary: true, isDefault: true)
    static let accepted = SendAsAddress(
        address: "sam.alias@example.com", displayName: "Sam at Work", verificationStatus: "accepted")
    static let pending = SendAsAddress(
        address: "sam.pending@example.com", displayName: "Sam Pending", verificationStatus: "pending")

    @Test func anEmptyCustomNameInheritsOnlyTheCurrentPrimaryName() throws {
        let store = try MailStore.inMemory()
        var alias = Self.accepted
        alias.displayName = ""
        try store.replaceSendAs([alias, Self.primary, Self.pending])
        #expect(try store.sendableAddresses().first?.displayName == "Sam Tester")
        var primary = Self.primary
        primary.displayName = "Sam Updated"
        try store.replaceSendAs([alias, primary])
        #expect(try store.sendableAddresses().first?.displayName == "Sam Updated")
        // No previous account's identity survives a replacement, and no name is invented.
        try store.replaceSendAs([alias])
        #expect(try store.sendableAddresses() == [alias])
        primary.displayName = ""
        try store.replaceSendAs([alias, primary])
        #expect(try store.sendableAddresses() == [alias, primary])
        try store.replaceSendAs([Self.accepted, Self.primary])
        #expect(try store.sendableAddresses() == [Self.accepted, Self.primary])
    }

    /// FR-21
    @Test func theStoreOffersThePrimaryAndAcceptedAddressesAndNeverAPendingOne() throws {
        let store = try MailStore.inMemory()
        try store.replaceSendAs([Self.primary, Self.accepted, Self.pending])

        let offered = try store.sendableAddresses()
        #expect(offered == [Self.primary, Self.accepted])
        #expect(!offered.contains(Self.pending))
        #expect(offered.filter(\.isDefault) == [Self.primary])
    }

    /// FR-21
    @Test func anAliasWithNoStatusOrAnUnknownOneIsNotOffered() throws {
        let store = try MailStore.inMemory()
        try store.replaceSendAs([
            Self.primary,
            SendAsAddress(address: "none@example.com"),
            SendAsAddress(address: "odd@example.com", verificationStatus: "verificationStatusUnspecified"),
        ])
        #expect(try store.sendableAddresses() == [Self.primary])
    }

    /// FR-21
    @Test func theDefaultMayBeAnAlias() throws {
        let store = try MailStore.inMemory()
        var alias = Self.accepted
        alias.isDefault = true
        var primary = Self.primary
        primary.isDefault = false
        try store.replaceSendAs([primary, alias])
        #expect(try store.sendableAddresses().filter(\.isDefault) == [alias])
    }

    @Test func aReplacementDropsWhatGmailNoLongerLists() throws {
        let store = try MailStore.inMemory()
        try store.replaceSendAs([Self.primary, Self.accepted])
        try store.replaceSendAs([Self.primary, Self.pending])
        #expect(try store.sendableAddresses() == [Self.primary])
        try store.replaceSendAs([])
        #expect(try store.sendableAddresses().isEmpty)
    }

    @Test func aReplacementThatFailsLeavesTheOldRows() throws {
        let store = try MailStore.inMemory()
        try store.replaceSendAs([Self.primary, Self.accepted])
        // An empty address breaks the table's check, which rolls the whole replacement back.
        #expect(throws: (any Error).self) {
            try store.replaceSendAs([Self.primary, SendAsAddress(address: "")])
        }
        #expect(try store.sendableAddresses() == [Self.primary, Self.accepted])
    }

    @Test func eraseAllDropsTheAddresses() throws {
        let store = try MailStore.inMemory()
        try store.replaceSendAs([Self.primary])
        try store.eraseAll()
        #expect(try store.sendableAddresses().isEmpty)
    }

    /// FR-21: a database written before the table existed opens with its data and an empty list.
    @Test func aV3DatabaseGainsTheSendAsTableAndKeepsItsData() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "Mail.sqlite")

        do {
            let queue = try DatabaseQueue(path: url.path(percentEncoded: false))
            try Schema.migrator.migrate(queue, upTo: Schema.v3)
            try queue.write { db in
                try db.execute(sql: "INSERT INTO syncState (id, historyId) VALUES (1, '42')")
                #expect(try !db.tableExists(Schema.Table.sendAs))
            }
            try queue.close()
        }
        let store = try MailStore(url: url)
        #expect(try store.historyID() == nil && store.hasSynced())  // v8 owes a full sync (decision 0064)
        #expect(try store.sendableAddresses().isEmpty)
        try store.replaceSendAs([Self.primary, Self.accepted, Self.pending])
        #expect(try store.sendableAddresses() == [Self.primary, Self.accepted])
    }
}
