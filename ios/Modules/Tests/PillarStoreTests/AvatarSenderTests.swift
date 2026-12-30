import Foundation
import GRDB
import Testing
@testable import PillarStore

/// Whose avatar stands for a thread (decision 0098). Each rule is checked on the three reads of a stored thread
/// (the inbox, the offline search and `threadRows`) and on the row made from messages the store doesn't hold.
@Suite(.timeLimit(.minutes(10)))
struct AvatarSenderTests {
    private static let own = [
        SendAsAddress(address: "sam@example.com", displayName: "Sam Tester", isPrimary: true, isDefault: true),
        SendAsAddress(address: "sam.alias@example.com", verificationStatus: SendAsAddress.acceptedStatus),
        SendAsAddress(address: "sam.pending@example.com", verificationStatus: "pending"),
    ]

    /// A thread, and the sender its avatar stands for.
    struct Case: Sendable, CustomTestStringConvertible {
        let testDescription: String
        let messages: [Message]
        let sender: EmailAddress
    }

    private static func message(
        _ id: String, _ minutes: Double, _ from: EmailAddress, _ labels: Set<String> = [Label.inboxID]
    ) -> Message {
        Fixtures.message(id, thread: "t1", minutes: minutes, from: from, labels: labels)
    }

    static let cases = [
        Case(testDescription: "one message", messages: [message("m1", 0, Fixtures.ada)], sender: Fixtures.ada),
        Case(testDescription: "the newest of several senders", messages: [
            message("m1", 0, Fixtures.ada), message("m2", 5, Fixtures.bruno),
        ], sender: Fixtures.bruno),
        Case(testDescription: "stored newest first", messages: [
            message("m1", 5, Fixtures.bruno), message("m2", 0, Fixtures.ada),
        ], sender: Fixtures.bruno),
        Case(testDescription: "a sender with no name", messages: [message("m1", 0, Fixtures.cleo)], sender: Fixtures.cleo),
        Case(testDescription: "the same moment: the later id, as the summary orders them", messages: [
            message("m2", 0, Fixtures.bruno), message("m1", 0, Fixtures.ada),
        ], sender: Fixtures.bruno),
        Case(testDescription: "the account's reply arrives last", messages: [
            message("m1", 0, Fixtures.ada), message("m2", 5, Fixtures.me, [Label.sentID]),
        ], sender: Fixtures.ada),
        Case(testDescription: "sent mail by its label alone", messages: [
            message("m1", 0, Fixtures.ada),
            message("m2", 5, EmailAddress(name: "Sam", address: "sam.old@example.com"), [Label.sentID]),
        ], sender: Fixtures.ada),
        Case(testDescription: "sent mail by its address alone, in another case", messages: [
            message("m1", 0, Fixtures.ada), message("m2", 5, EmailAddress(address: "Sam@Example.com")),
        ], sender: Fixtures.ada),
        Case(testDescription: "sent from an accepted alias", messages: [
            message("m1", 0, Fixtures.ada), message("m2", 5, EmailAddress(address: "sam.alias@example.com")),
        ], sender: Fixtures.ada),
        Case(testDescription: "an unverified alias isn't the account's", messages: [
            message("m1", 0, Fixtures.ada), message("m2", 5, EmailAddress(address: "sam.pending@example.com")),
        ], sender: EmailAddress(address: "sam.pending@example.com")),
        Case(testDescription: "every message is the account's: the newest", messages: [
            message("m1", 0, Fixtures.me),
            message("m2", 5, EmailAddress(name: "Sam at Work", address: "sam.alias@example.com"), [Label.inboxID, Label.sentID]),
        ], sender: EmailAddress(name: "Sam at Work", address: "sam.alias@example.com")),
        Case(testDescription: "the newest other sender's message is in Trash", messages: [
            message("m1", 0, Fixtures.ada), message("m2", 5, Fixtures.bruno, [Label.inboxID, Label.trashID]),
            message("m3", 9, Fixtures.me, [Label.sentID]),
        ], sender: Fixtures.ada),
        Case(testDescription: "spam and drafts don't count", messages: [
            message("m1", 0, Fixtures.ada), message("m2", 5, Fixtures.bruno, [Label.spamID]),
            message("m3", 6, Fixtures.cleo, [Label.draftID]),
        ], sender: Fixtures.ada),
    ]

    @Test(arguments: cases)
    func aStoredThreadNamesItsAvatarSender(_ item: Case) throws {
        let store = try MailStore.inMemory()
        try store.replaceSendAs(Self.own)
        try store.apply(SyncBatch(messages: item.messages))

        #expect(try inboxSender(store) == item.sender)
        #expect(try store.search("lunch").first?.avatarSender == item.sender)
        #expect(try store.search("lunch", scope: .everythingStored).first?.avatarSender == item.sender)
        #expect(try store.threadRows(ids: ["t1"]).first?.avatarSender == item.sender)
    }

    @Test(arguments: cases)
    func aThreadTheStoreLacksNamesTheSameSender(_ item: Case) throws {
        let store = try MailStore.inMemory()
        try store.replaceSendAs(Self.own)
        let row = InboxThread(id: "t1", messages: item.messages, ownAddresses: try store.sendableAddresses().map(\.address))
        #expect(row?.avatarSender == item.sender)
    }

    /// A row's verdict is that of the message its avatar sender comes from, whatever the thread's others say. It follows
    /// a verdict fetched after the message was stored (decision 0099).
    @Test(arguments: [DMARCVerdict.pass, .notPass, .unknown])
    func aThreadsAvatarVerdictIsItsSendersNewest(_ verdict: DMARCVerdict) throws {
        let store = try MailStore.inMemory()
        try store.replaceSendAs(Self.own)
        var messages = [Self.message("m1", 0, Fixtures.ada), Self.message("m2", 5, Fixtures.ada),
                        Self.message("m3", 9, Fixtures.me, [Label.sentID])]
        messages[0].dmarcVerdict = verdict == .pass ? .notPass : .pass
        messages[1].dmarcVerdict = verdict
        messages[2].dmarcVerdict = verdict == .pass ? .notPass : .pass
        try store.apply(SyncBatch(messages: messages))

        #expect(try store.reader.read(InboxThread.fetchInbox).first?.avatarVerdict == verdict)
        #expect(try store.search("lunch").first?.avatarVerdict == verdict)
        #expect(try store.threadRows(ids: ["t1"]).first?.avatarVerdict == verdict)
        let own = try store.sendableAddresses().map(\.address)
        #expect(InboxThread(id: "t1", messages: messages, ownAddresses: own)?.avatarVerdict == verdict)
    }

    /// An address holds whatever its sender put in it. Whatever that is, the row and the thread give it whole, so both
    /// read the domain the verdict was judged for, the one after the last `@` (decision 0106).
    @Test(arguments: [
        "x@bank.example\u{1F}_@sender.example", "\"x@bank.example\u{1F}\"@sender.example",
        "pass\u{1F}x@bank.example\u{1F}\u{1F}@sender.example", "x@bank.example\u{0}@sender.example",
        "x@bank.example\r\n\u{1E}@sender.example", "\u{FC}\u{1F600}@sender.example",
    ])
    func anAddressIsReadWholeWhateverItHolds(_ address: String) async throws {
        let store = try MailStore.inMemory()
        let sender = EmailAddress(name: "Bank\u{1F}Team", address: address)
        var message = Self.message("m1", 0, sender)
        message.dmarcVerdict = .pass
        try store.apply(SyncBatch(messages: [message]))

        let rows = [try await store.reader.read(InboxThread.fetchInbox).first, try store.search("lunch").first,
                    try store.threadRows(ids: ["t1"]).first]
        for row in rows {
            #expect(row?.avatarSender == sender)
            #expect(row?.avatarSender.domain == "sender.example")
            #expect(row?.avatarVerdict == .pass)
        }
        var thread = MailStore.threadMessages(id: "t1").values(in: store.reader).makeAsyncIterator()
        #expect(try await thread.next()?.map(\.message.headers.from) == [sender])
        #expect(try store.recordOpenedDomains(messageIDs: ["m1"], at: .now) { _ in false } == ["sender.example"])
    }

    /// The inbox's observation delivers a new avatar sender as messages arrive, are trashed, change labels and are
    /// deleted, and as the send-as list changes.
    @Test func theInboxKeepsTheAvatarSenderRight() async throws {
        let store = try MailStore.inMemory()
        try store.replaceSendAs(Self.own)
        try store.apply(SyncBatch(messages: [Self.message("m1", 0, Fixtures.ada)]))
        var inbox = MailStore.inbox.values(in: store.reader).makeAsyncIterator()
        #expect(try await inbox.next()?.first?.avatarSender == Fixtures.ada)

        try store.apply(SyncBatch(messages: [Self.message("m2", 5, Fixtures.bruno)]))
        #expect(try await nextValue(&inbox) { $0.first?.messageCount == 2 }.first?.avatarSender == Fixtures.bruno)

        try store.apply(SyncBatch(messages: [Self.message("m3", 9, Fixtures.me, [Label.sentID])]))
        #expect(try await nextValue(&inbox) { $0.first?.messageCount == 3 }.first?.avatarSender == Fixtures.bruno)

        try store.apply(SyncBatch(labelChanges: [LabelChange(messageID: "m2", added: [Label.trashID])]))
        #expect(try await nextValue(&inbox) { $0.first?.messageCount == 2 }.first?.avatarSender == Fixtures.ada)

        try store.apply(SyncBatch(labelChanges: [LabelChange(messageID: "m2", removed: [Label.trashID])]))
        #expect(try await nextValue(&inbox) { $0.first?.messageCount == 3 }.first?.avatarSender == Fixtures.bruno)

        try store.apply(SyncBatch(deletedMessageIDs: ["m2"]))
        #expect(try await nextValue(&inbox) { $0.first?.messageCount == 2 }.first?.avatarSender == Fixtures.ada)

        // Ada's address becomes one of the account's own: every message is then the account's.
        try store.replaceSendAs(Self.own + [
            SendAsAddress(address: Fixtures.ada.address, verificationStatus: SendAsAddress.acceptedStatus),
        ])
        #expect(try await nextValue(&inbox) { $0.first?.avatarSender != Fixtures.ada }.first?.avatarSender == Fixtures.me)
    }

    private func inboxSender(_ store: MailStore) throws -> EmailAddress? {
        try store.reader.read(InboxThread.fetchInbox).first?.avatarSender
    }
}
