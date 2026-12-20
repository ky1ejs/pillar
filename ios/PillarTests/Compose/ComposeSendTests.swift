import Foundation
import PillarStore
import PillarSync
import Testing
@testable import Pillar

/// In `MailModelTests`, whose tests run one at a time: these start `FakeGmailServer`, whose one mode is the whole
/// process's.
extension MailModelTests {
    private struct Token: AccessTokenProvider {
        func accessToken() async throws -> String { "fixture-token" }
    }

    /// FR-24: a new mail written in compose reaches the fake Gmail through the live send service as a raw message
    /// that parses back to the From picked, the recipients, the subject and the body.
    @Test func fr24ANewMailReachesTheFakeGmailAsWritten() async throws {
        let client = GmailClient(
            tokens: Token(), baseURL: FakeGmailServer.baseURL, session: FakeGmailServer.start(.fixture))
        let store = try MailStore.inMemory()
        let engine = SyncEngine(client: client, store: store)
        try await engine.sync()
        let mail = MailModel(
            store: store, syncer: engine, attachments: FakeAttachmentCache(),
            sender: MailSenders.gmail(client: client, store: store), drafts: .temporary())

        let compose = mail.compose(nil)
        // The sync lists the send-as addresses off its own path; the picker fills in when they land.
        for _ in 0..<100 where compose.addresses.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        #expect(compose.addresses.map(\.address) == ["sam@example.com", "sam.alias@example.com"])
        compose.from = "sam.alias@example.com"
        compose.to = "ada@example.com, bruno@example.com"
        compose.cc = "cleo@example.com"
        compose.bcc = "dev@example.com"
        compose.subject = "Lunch on Friday"
        compose.body = "Are we still on for Friday?\nSam"
        await compose.send()

        #expect(compose.status == .sent)
        #expect(FakeGmailServer.received.count == 1)
        let raw = try #require(FakeGmailServer.received.first.flatMap { String(data: $0, encoding: .utf8) })
        let parsed = try #require(RawMessage(raw))
        #expect(parsed.header("From") == "Sam at Work <sam.alias@example.com>")
        #expect(parsed.header("To") == "ada@example.com, bruno@example.com")
        #expect(parsed.header("Cc") == "cleo@example.com")
        #expect(parsed.header("Bcc") == "dev@example.com")
        #expect(parsed.header("Subject") == "Lunch on Friday")
        #expect(parsed.header("Message-ID") == "<\(compose.id.uuidString.lowercased())@example.com>")
        #expect(parsed.body == "Are we still on for Friday?\r\nSam")
        #expect(mail.drafts.load() == nil)
    }

    /// PILLAR-D45, A: with the fake Gmail offline, the live send service's "no connection" reaches compose as its
    /// message, and the fake takes nothing.
    @Test func fr24OfflineTheLiveSenderRefusesAndTheFakeTakesNothing() async throws {
        let client = GmailClient(
            tokens: Token(), baseURL: FakeGmailServer.baseURL, session: FakeGmailServer.start(.offline))
        let store = try ComposeFixture.store()
        let compose = ComposeModel(
            store: store, sender: MailSenders.gmail(client: client, store: store), drafts: .temporary())
        compose.to = "ada@example.com"
        compose.subject = "Lunch on Friday"

        await compose.send()

        #expect(compose.status == .failed(ComposeModel.message(for: .noConnection)))
        #expect(FakeGmailServer.received.isEmpty)
    }

    /// A synced fixture mailbox on the fake Gmail, served in `mode` from then on, and the app's mail model on it.
    private func syncedMail(then mode: FakeGmailServer.Mode = .fixture) async throws -> MailModel {
        let client = GmailClient(
            tokens: Token(), baseURL: FakeGmailServer.baseURL, session: FakeGmailServer.start(.fixture))
        let store = try MailStore.inMemory()
        let engine = SyncEngine(client: client, store: store)
        try await engine.sync()
        // The sync lists the send-as addresses off its own path: wait for them before the fake changes mode.
        for _ in 0..<100 where try store.sendableAddresses().isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        #expect(try store.sendableAddresses().count == 2)
        if mode != .fixture { FakeGmailServer.serve(mode) }
        return MailModel(
            store: store, syncer: engine, attachments: FakeAttachmentCache(),
            sender: MailSenders.gmail(client: client, store: store), drafts: .temporary())
    }

    /// A raw message the fake Gmail took, parsed.
    private func parse(_ raw: Data) throws -> RawMessage {
        let text = try #require(String(data: raw, encoding: .utf8))
        return try #require(RawMessage(text))
    }

    /// The stored message `id` of thread `threadID`, as the thread view has it.
    private func message(_ id: String, in threadID: String, of mail: MailModel) throws -> ThreadMessage {
        let thread = ThreadModel(threadID: threadID, store: mail.store, attachments: mail.attachments)
        return try #require(thread.messages.first { $0.id == id })
    }

    /// FR-22, FR-24: a reply to the fixture mail sent to the alias reaches the fake Gmail from the alias, in the
    /// mail's thread, with its threading headers and the quote; after the next sync it is in that thread, not a new
    /// row (FR-20).
    @Test func fr24AReplyReachesTheFakeGmailFromTheAliasInItsThread() async throws {
        let mail = try await syncedMail()
        let reply = mail.reply(.reply, to: try message("m-alias-1", in: "t-alias", of: mail))
        #expect(reply.from == "sam.alias@example.com")
        #expect(reply.to == "ada@example.com")
        reply.body = "Sending it tonight." + reply.body
        await reply.send()

        #expect(reply.status == .sent)
        let sent = try #require(FakeGmailServer.lastSent)
        #expect(sent.thread == "t-alias")
        let parsed = try parse(sent.raw)
        #expect(parsed.header("From") == "Sam at Work <sam.alias@example.com>")
        #expect(parsed.header("To") == "ada@example.com")
        #expect(parsed.header("Subject") == "Re: Plans for the spring fair")
        #expect(parsed.header("In-Reply-To") == "<m-alias-1@mail.example.com>")
        #expect(parsed.header("References")?.split(separator: " ")
            == ["<plans-0@mail.example.com>", "<m-alias-1@mail.example.com>"])
        #expect(parsed.body.hasPrefix("Sending it tonight.\r\n\r\nOn "))
        #expect(parsed.body.contains("Ada Fernsby <ada@example.com> wrote:\r\n> Could you send me the stall list"))

        try await mail.syncer.sync()
        let thread = ThreadModel(threadID: "t-alias", store: mail.store, attachments: mail.attachments)
        #expect(thread.messages.map(\.id) == ["m-alias-1", "m-sent-1"])
        for _ in 0..<50 where mail.threads.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        #expect(mail.threads.map(\.id).sorted() == ["t-alias", "t-garden", "t-lunch", "t-news", "t-receipt"],
                "The reply made a row of its own")
    }

    /// FR-24: a forward to a new address reaches the fake Gmail as a new thread, with no threading headers, the
    /// original's headers and text in its body.
    @Test func fr24AForwardReachesTheFakeGmailAsANewThread() async throws {
        let mail = try await syncedMail()
        let forward = mail.reply(.forward, to: try message("m-lunch-1", in: "t-lunch", of: mail))
        forward.to = "dev@example.com"
        await forward.send()

        #expect(forward.status == .sent)
        let sent = try #require(FakeGmailServer.lastSent)
        #expect(sent.thread.hasPrefix("t-sent-"))
        let parsed = try parse(sent.raw)
        #expect(parsed.header("From") == "Sam Tester <sam@example.com>")
        #expect(parsed.header("To") == "dev@example.com")
        #expect(parsed.header("Subject") == "Fwd: Lunch on Friday")
        #expect(parsed.header("In-Reply-To") == nil)
        #expect(parsed.header("References") == nil)
        #expect(parsed.body.contains("From: Ada Fernsby <ada@example.com>\r\nDate: "))
        #expect(parsed.body.contains("Subject: Lunch on Friday\r\nTo: Sam Tester <sam@example.com>"))
        #expect(parsed.body.contains("Are we still on for lunch on Friday?"))
    }

    /// PILLAR-D45, A: with the fake Gmail offline, a reply opens and is written from the store, Send refuses and
    /// sends nothing, and the kept draft holds its threading; back online, the kept draft sends into the thread.
    @Test func fr24OfflineAReplyIsKeptWithItsThreadingAndLandsInTheThreadOnceOnline() async throws {
        let mail = try await syncedMail(then: .offline)
        let reply = mail.reply(.replyAll, to: try message("m-alias-1", in: "t-alias", of: mail))
        #expect(reply.cc == "bruno@example.com")
        reply.body = "Tonight." + reply.body
        await reply.send()

        #expect(reply.status == .failed(ComposeModel.message(for: .noConnection)))
        #expect(FakeGmailServer.received.isEmpty)
        let kept = try #require(mail.drafts.load())
        #expect(kept.kind == .replyAll)
        #expect(kept.threading == Draft.Threading(
            threadID: "t-alias", inReplyTo: "<m-alias-1@mail.example.com>",
            references: ["<plans-0@mail.example.com>", "<m-alias-1@mail.example.com>"]))

        FakeGmailServer.serve(.fixture)
        let again = mail.compose(kept)
        #expect(again.title == "Reply All")
        await again.send()
        #expect(again.status == .sent)
        let sent = try #require(FakeGmailServer.lastSent)
        #expect(sent.thread == "t-alias")
        let parsed = try parse(sent.raw)
        #expect(parsed.header("In-Reply-To") == "<m-alias-1@mail.example.com>")
        #expect(parsed.header("Cc") == "bruno@example.com")
        #expect(parsed.body.hasPrefix("Tonight.\r\n"))
    }
}

/// A raw RFC 5322 message's unfolded headers and its body as sent.
private struct RawMessage {
    private let headers: [(name: String, value: String)]
    let body: String

    init?(_ raw: String) {
        guard let split = raw.range(of: "\r\n\r\n") else { return nil }
        var headers: [(name: String, value: String)] = []
        for line in raw[..<split.lowerBound].components(separatedBy: "\r\n") {
            if line.hasPrefix(" ") || line.hasPrefix("\t"), !headers.isEmpty {
                headers[headers.count - 1].value += line
            } else if let colon = line.firstIndex(of: ":") {
                headers.append((String(line[..<colon]), String(line[line.index(after: colon)...])))
            }
        }
        self.headers = headers.map { ($0.name, $0.value.trimmingCharacters(in: .whitespaces)) }
        body = String(raw[split.upperBound...]).trimmingCharacters(in: .newlines)
    }

    func header(_ name: String) -> String? {
        headers.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
    }
}
