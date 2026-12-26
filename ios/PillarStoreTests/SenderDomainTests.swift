import Foundation
import GRDB
import Testing
@testable import PillarStore

/// Each message's DMARC verdict and the list of company domains opened (decision 0099).
@Suite(.timeLimit(.minutes(1)))
struct SenderDomainTests {
    private static let news = EmailAddress(name: "Gazette", address: "News@Gazette.Example.com")

    private func message(
        _ id: String, from: EmailAddress = news, labels: Set<String> = [Label.inboxID], verdict: DMARCVerdict = .pass
    ) -> Message {
        var message = Fixtures.message(id, thread: "t1", minutes: 1, from: from, labels: labels)
        message.dmarcVerdict = verdict
        return message
    }

    /// The opened domains, each with its date in milliseconds, as the table holds them.
    private func opened(_ store: MailStore) throws -> [String: Int64] {
        try store.reader.read { db in
            Dictionary(uniqueKeysWithValues: try Row.fetchAll(db, sql: "SELECT domain, openedAt FROM openedDomain")
                .map { ($0["domain"] as String, $0["openedAt"] as Int64) })
        }
    }

    @Test(arguments: [DMARCVerdict.pass, .notPass, .unknown])
    func aVerdictIsReadBackAsStored(_ verdict: DMARCVerdict) throws {
        let store = try MailStore.inMemory()
        let stored = message("m1", verdict: verdict)
        try store.apply(SyncBatch(messages: [stored]))
        #expect(try store.reader.read { try MailStore.fetchThreadMessages("t1", $0) } == [stored])
        // Read, so nothing is owed, even with no header found.
        #expect(try store.messagesWithoutVerdict(inThread: "t1").isEmpty)
        try store.storeVerdict(.pass, messageID: "m1")
        #expect(try store.reader.read { try MailStore.fetchThreadMessages("t1", $0) } == [stored])
    }

    /// A store written by the newest migration before this one keeps its mail, whose verdicts read as unknown and owed.
    @Test func mailStoredBeforeTheMigrationReadsAsUnknown() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "Before.sqlite")
        let migrations = Schema.migrator.migrations
        let index = try #require(migrations.firstIndex(of: Schema.senderDomains))
        do {
            let queue = try DatabaseQueue(path: url.path(percentEncoded: false))
            try Schema.migrator.migrate(queue, upTo: migrations[index - 1])
            try queue.write { db in
                #expect(try !db.columns(in: "message").contains { $0.name == "dmarcVerdict" })
                #expect(try !db.tableExists("openedDomain"))
                try db.execute(sql: """
                    INSERT INTO thread (id, subject, isInInbox, messageCount, lastMessageDate) VALUES ('t1', 'News', 1, 1, 1);
                    INSERT INTO message (id, threadId, internalDate, snippet, subject, fromName, fromAddress,
                      toAddresses, ccAddresses, replyToAddresses)
                    VALUES ('m1', 't1', 1, 'Hello', 'News', 'Gazette', 'news@gazette.example.com', '[]', '[]', '[]');
                    INSERT INTO messageLabel (messageId, labelId) VALUES ('m1', 'INBOX');
                    """)
            }
            try queue.close()
        }

        let store = try MailStore(url: url)
        let read = try store.reader.read { try MailStore.fetchThreadMessages("t1", $0) }
        #expect(read.map(\.snippet) == ["Hello"] && read.map(\.dmarcVerdict) == [.unknown])
        #expect(try store.messagesWithoutVerdict(inThread: "t1").map(\.id) == ["m1"])
        #expect(try opened(store).isEmpty)
        try store.storeVerdict(.pass, messageID: "m1")
        #expect(try store.reader.read { try MailStore.fetchThreadMessages("t1", $0) }.map(\.dmarcVerdict) == [.pass])
        #expect(try store.messagesWithoutVerdict(inThread: "t1").isEmpty)
    }

    @Test func anOpenedDomainIsKeptOnceWithItsFirstDate() throws {
        let store = try MailStore.inMemory()
        try store.apply(SyncBatch(messages: [message("m1"), message("m2")]))
        try store.recordOpenedDomains(messageIDs: ["m1", "m2"], at: Fixtures.start) { _ in false }
        try store.recordOpenedDomains(messageIDs: ["m2"], at: Fixtures.start.addingTimeInterval(60)) { _ in false }
        #expect(try opened(store) == ["gazette.example.com": 1_790_000_000_000])
    }

    @Test func onlyAVerifiedCompanysShownMailCounts() throws {
        let store = try MailStore.inMemory()
        let alias = EmailAddress(address: "Sam@Alias.example.com")
        try store.replaceSendAs([
            SendAsAddress(address: "sam@example.com", isPrimary: true),
            SendAsAddress(address: "sam@alias.example.com", verificationStatus: SendAsAddress.acceptedStatus),
        ])
        try store.apply(SyncBatch(messages: [
            message("failed", verdict: .notPass),
            message("unknown", verdict: .unknown),
            message("sent", labels: ["SENT"]),
            message("alias", from: alias),
            message("trashed", labels: [Label.trashID]),
            message("shared", from: EmailAddress(address: "ada@mailbox.example.com")),
            message("nowhere", from: EmailAddress(address: "")),
            message("unopened", from: EmailAddress(address: "hello@unopened.example.com")),
        ]))
        try store.recordOpenedDomains(
            messageIDs: ["failed", "unknown", "sent", "alias", "trashed", "shared", "nowhere", "gone"],
            at: Fixtures.start) { $0 == "mailbox.example.com" }
        #expect(try opened(store).isEmpty)
    }

    /// Sign-out takes the list with the mail, and an open still under way then records nothing after it.
    @Test func eraseAllRemovesTheList() throws {
        let store = try MailStore.inMemory()
        try store.apply(SyncBatch(messages: [message("m1")]))
        try store.recordOpenedDomains(messageIDs: ["m1"], at: Fixtures.start) { _ in false }
        #expect(try !opened(store).isEmpty)
        try store.eraseAll()
        #expect(try opened(store).isEmpty)
        try store.recordOpenedDomains(messageIDs: ["m1"], at: Fixtures.start) { _ in false }
        #expect(try opened(store).isEmpty)
    }

    @Test func aDomainIsWhatFollowsTheLastAt() {
        #expect(EmailAddress(address: "News@Gazette.Example.com.").domain == "gazette.example.com")
        #expect(EmailAddress(address: "\"a@b\"@example.com").domain == "example.com")
        for address in ["", "news", "news@", "news@."] {
            #expect(EmailAddress(address: address).domain == nil)
        }
    }
}
