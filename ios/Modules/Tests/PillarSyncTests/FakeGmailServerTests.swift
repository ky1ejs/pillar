import Foundation
import PillarStore
import Testing
@testable import PillarSync

/// The fake Gmail of the app's fake-data mode, over a real client, sync and send. Serialized, and the only suite here
/// that starts it: its one mode is the whole process's.
@Suite(.serialized, .timeLimit(.minutes(10)))
struct FakeGmailServerTests {
    /// FR-24, FR-27: the fake-data mode's receipt has an attachment, stored by a sync as a part behind an attachment
    /// id, whose bytes `messages.attachments.get` serves.
    @Test func theFakeServerServesAFixtureAttachment() async throws {
        let client = GmailClient(
            tokens: FixedToken(), baseURL: FakeGmailServer.baseURL, session: FakeGmailServer.start(.fixture))
        let store = try MailStore.inMemory()
        try await SyncEngine(client: client, store: store).sync()

        let part = try #require(try store.bodyPart(messageID: "m-receipt-1", partID: "1"))
        #expect(part.attachmentID == "att-receipt-1" && part.filename == "receipt.txt" && part.text == nil)
        let bytes = try await client.attachment(messageID: "m-receipt-1", attachmentID: "att-receipt-1")
        #expect(String(decoding: bytes, as: UTF8.self) == "Made-up receipt\nOne lunch voucher: $18.00\n")
        await #expect(throws: GmailError.notFound) {
            try await client.attachment(messageID: "m-receipt-1", attachmentID: "att-other")
        }
    }

    /// FR-24: the fake-data mode's Gmail takes a reply through `messages.send`, keeps its raw bytes and serves it in
    /// its thread, so the next sync stores it there.
    @Test func theFakeServerTakesASentReplyIntoItsThread() async throws {
        let client = GmailClient(
            tokens: FixedToken(), baseURL: FakeGmailServer.baseURL, session: FakeGmailServer.start(.fixture))
        let store = try MailStore.inMemory()
        let engine = SyncEngine(client: client, store: store)
        try await engine.sync()
        try store.replaceSendAs([SendAsAddress(address: "sam@example.com", isPrimary: true, isDefault: true)])
        let reply = OutgoingMail(
            draftID: UUID(), from: EmailAddress(name: "Sam Tester", address: "sam@example.com"),
            to: [EmailAddress(name: "Ada Fernsby", address: "ada@example.com")], subject: "Re: Lunch on Friday",
            body: "See you at 12:15.", inReplyTo: "<m-lunch-2@mail.example.com>")

        let sent = try await MailSenders.gmail(client: client, store: store).send(reply, threadID: "t-lunch")
        try await engine.sync()

        #expect(sent == .sent(SentMail(messageID: "m-sent-1", threadID: "t-lunch", fromCheck: .matches)))
        #expect(FakeGmailServer.received.count == 1)
        #expect(try store.messageIDs(inThreads: ["t-lunch"]) == ["t-lunch": ["m-lunch-1", "m-lunch-2", "m-sent-1"]])
        #expect(try store.bodyPart(messageID: "m-sent-1", partID: "0")?.text == "See you at 12:15.")
    }
}
