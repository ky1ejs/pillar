import Foundation
import GRDB
import PillarStore
import PillarSync
import Testing
@testable import ComposeFeature

/// Compose's sends through the live send service to the fake Gmail, and its queue. They run one at a time: the fake's
/// one mode is the whole process's, so a test in this module that starts `FakeGmailServer` goes here.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct ComposeSendTests {
    private struct Token: AccessTokenProvider {
        func accessToken() async throws -> String { "fixture-token" }
    }

    /// PILLAR-184: Gmail's empty alias name means the primary name, including after a draft is reopened.
    /// Inspect the bytes taken by messages.send, rather than assuming a provider supplies a missing name.
    @Test(arguments: [FakeGmailServer.Mode.fixture, .inheritedSenderName])
    func aVerifiedSenderNameReachesGmailInPlainAndAttachmentMail(mode: FakeGmailServer.Mode) async throws {
        let client = GmailClient(tokens: Token(), baseURL: FakeGmailServer.baseURL,
                                 session: FakeGmailServer.start(mode))
        let store = try MailStore.inMemory()
        let engine = SyncEngine(client: client, store: store)
        try await engine.sync()
        for _ in 0..<100 where try store.sendableAddresses().isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        let name = mode == .inheritedSenderName ? "Sam Tester" : "Sam at Work"
        #expect(try store.sendableAddresses().last?.displayName == name)
        for attached in [false, true] {
            let drafts = DraftStore.temporary()
            let draft = Draft(id: UUID(), from: "sam.alias@example.com", to: "ada@example.com",
                              subject: "Spring fair", body: "Made-up notes.")
            drafts.save(draft)
            let compose = ComposeModel(store: store, sender: MailSenders.gmail(client: client, store: store),
                                       drafts: drafts, cache: FakeAttachmentCache(), draft: drafts.load())
            if attached { #expect(compose.attach(Data("Notes".utf8), filename: "notes.txt", mimeType: "text/plain")) }
            await compose.send()
            #expect(compose.status == .sent)
            let raw = try #require(FakeGmailServer.received.last)
            let parsed = try parse(raw)
            #expect(parsed.header("From") == "\(name) <sam.alias@example.com>")
            #expect(parsed.attachments.count == (attached ? 1 : 0))
            let sent = try await client.message(id: "m-sent-\(FakeGmailServer.received.count)", format: .metadata)
            #expect(sent.payload?.headers?.first { $0.name == "From" }?.value == "\(name) <sam.alias@example.com>")
        }
        #expect(FakeGmailServer.received.count == 2)
    }

    /// FR-24: a new mail written in compose reaches the fake Gmail through the live send service as a raw message
    /// that parses back to the From picked, the recipients, the subject and the body.
    @Test func fr24ANewMailReachesTheFakeGmailAsWritten() async throws {
        let client = GmailClient(
            tokens: Token(), baseURL: FakeGmailServer.baseURL, session: FakeGmailServer.start(.fixture))
        let store = try MailStore.inMemory()
        let engine = SyncEngine(client: client, store: store)
        try await engine.sync()
        let drafts = DraftStore.temporary()

        let compose = ComposeOpener(
            store: store, sender: MailSenders.gmail(client: client, store: store), drafts: drafts).compose(nil)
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
        #expect(drafts.load() == nil)
    }

    @Test func fr24OfflineComposeReportsQueuedAndGmailTakesNothing() async throws {
        let client = GmailClient(
            tokens: Token(), baseURL: FakeGmailServer.baseURL, session: FakeGmailServer.start(.offline))
        let store = try ComposeFixture.store()
        let compose = ComposeModel(
            store: store, sender: MailSenders.gmail(client: client, store: store), drafts: .temporary(),
            cache: FakeAttachmentCache())
        compose.to = "ada@example.com"
        compose.subject = "Lunch on Friday"

        await compose.send()

        #expect(compose.status == .queued)
        #expect(FakeGmailServer.received.isEmpty)
    }

    @Test func fr24OfflineTheQueueKeepsTheAttachmentAfterDraftCleanup() async throws {
        let client = GmailClient(
            tokens: Token(), baseURL: FakeGmailServer.baseURL, session: FakeGmailServer.start(.offline))
        let store = try ComposeFixture.store()
        let drafts = DraftStore.temporary()
        let compose = ComposeModel(
            store: store, sender: MailSenders.gmail(client: client, store: store), drafts: drafts,
            cache: FakeAttachmentCache())
        compose.to = "ada@example.com"
        compose.subject = "Spring fair"
        let notes = Data("Made-up notes.\nStalls open at ten.\n".utf8)
        #expect(compose.attach(notes, filename: "Café notes.txt", mimeType: "text/plain"))

        await compose.send()

        #expect(compose.status == .queued)
        #expect(FakeGmailServer.received.isEmpty)
        #expect(DraftStore(url: drafts.url).load() == nil)
        FakeGmailServer.serve(.fixture)
        let engine = SyncEngine(client: client, store: store)
        try await engine.sync()
        // The replay runs off the sync's own path. 20 seconds or more, for a slow runner.
        for _ in 0..<1000 where FakeGmailServer.received.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        let parsed = try parse(try #require(FakeGmailServer.received.first))
        #expect(parsed.attachments == [
            RawMessage.Attachment(filename: "Café notes.txt", mimeType: "text/plain", data: notes),
        ])
    }

    @Test func aMissingDraftFilePreventsPersistingOrSendingAnIncompleteMessage() async throws {
        let client = GmailClient(
            tokens: Token(), baseURL: FakeGmailServer.baseURL, session: FakeGmailServer.start(.fixture))
        let store = try ComposeFixture.store()
        let drafts = DraftStore.temporary()
        defer { drafts.delete() }
        let compose = ComposeModel(
            store: store, sender: MailSenders.gmail(client: client, store: store), drafts: drafts,
            cache: FakeAttachmentCache())
        compose.to = "ada@example.com"
        #expect(compose.attach(Data("Notes".utf8), filename: "notes.txt", mimeType: "text/plain"))
        let attachment = try #require(compose.attachments.first)
        drafts.removeFile(of: attachment.id, draft: compose.id)

        await compose.send()

        #expect(compose.attachmentStates[attachment.id] == .failed)
        #expect(FakeGmailServer.received.isEmpty)
        #expect(drafts.load()?.unconfirmed == false)
        // A snapshot for this draft ID would reject an insert, even with a different Message-ID.
        #expect(try store.insertOutgoingSend(
            draftID: compose.id, messageID: "<probe@example.com>", threadID: nil,
            mime: Data("Fixture message".utf8), session: store.outgoingSessionMark()))
    }

    @Test(arguments: [false, true])
    func failedDiscardKeepsTheDraftAndItsAttachment(canOfferReplacement: Bool) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "Mail.sqlite")
        let store = try MailStore(url: url)
        let drafts = DraftStore.temporary()
        let opener = ComposeOpener(store: store, drafts: drafts)
        defer { drafts.delete() }
        let draft = opener.compose(nil)
        draft.to = "ada@example.com"
        let attachment = Data("Notes".utf8)
        #expect(draft.attach(attachment, filename: "notes.txt", mimeType: "text/plain"))
        let part = try #require(draft.attachments.first)
        let mime = Data("Fixture message".utf8)
        #expect(try store.insertOutgoingSend(
            draftID: draft.id, messageID: "<fixture@example.com>", threadID: nil,
            mime: mime, session: store.outgoingSessionMark()))
        let injector = try DatabaseQueue(path: url.path(percentEncoded: false))
        try await injector.write { db in
            try db.execute(sql: """
                CREATE TRIGGER rejectDiscard BEFORE DELETE ON outgoingSend
                BEGIN SELECT RAISE(ABORT, 'injected discard failure'); END
                """)
        }
        let offer = DraftOffer(reply: nil)

        #expect(throws: DatabaseError.self) {
            if canOfferReplacement {
                _ = try offer.discardDraft(with: opener)
            } else {
                try draft.discard()
            }
        }
        #expect(drafts.load()?.id == draft.id)
        #expect(draft.isEditable)
        #expect(try drafts.fileData(of: part.id, draft: draft.id) == attachment)
        #expect(try outgoingMail(in: store) == [mime])
        try await injector.write { try $0.execute(sql: "DROP TRIGGER rejectDiscard") }

        if canOfferReplacement {
            #expect(try offer.discardDraft(with: opener).id != draft.id)
        } else {
            try draft.discard()
            #expect(!draft.isEditable)
        }
        #expect(drafts.load() == nil)
        #expect(!FileManager.default.fileExists(atPath: drafts.fileURL(of: part.id, draft: draft.id).path))
        #expect(try outgoingMail(in: store).isEmpty)
    }

    /// The queued messages. Not an `await`ed read: after one on a store's file, the checker reports the main actor's next
    /// read as waiting on a thread of lower priority, and the run fails (decision 0065). The app has the same report
    /// when a recipient's look-up, which is such a read, is followed by opening another compose (PILLAR-383).
    private func outgoingMail(in store: MailStore) throws -> [Data] {
        try store.reader.read { try Data.fetchAll($0, sql: "SELECT mime FROM outgoingSend") }
    }

    /// A raw message the fake Gmail took, parsed.
    private func parse(_ raw: Data) throws -> RawMessage {
        let text = try #require(String(data: raw, encoding: .utf8))
        return try #require(RawMessage(text))
    }
}
