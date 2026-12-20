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
