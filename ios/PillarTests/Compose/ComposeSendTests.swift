import ComposeFeature
import Foundation
import GRDB
import MailFeature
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

    @Test func draftEditsAndAttachmentCleanupLeaveTheSnapshotUntilDiscardOrSignOut() async throws {
        let store = try ComposeFixture.store()
        let mail = MailModel(store: store, syncer: ScriptedSyncer())
        let opener = ComposeOpener(mail: mail)
        defer { mail.drafts.delete() }
        let mime = Data("Fixture message".utf8)
        let old = opener.compose(nil)
        old.to = "ada@example.com"
        #expect(try old.attach(Data("Notes".utf8), filename: "notes.txt"))
        let attachment = try #require(old.attachments.first)
        let session = store.outgoingSessionMark()
        #expect(try store.insertOutgoingSend(
            draftID: old.id, messageID: "<first@example.com>", threadID: nil, mime: mime, session: session))

        let new = opener.compose(nil)
        new.to = "bruno@example.com"
        new.subject = "Another message"
        #expect(mail.drafts.load()?.id == new.id)
        #expect(!FileManager.default.fileExists(atPath: mail.drafts.fileURL(of: attachment.id, draft: old.id).path))
        #expect(try !store.insertOutgoingSend(
            draftID: old.id, messageID: "<first@example.com>", threadID: nil, mime: mime, session: session))

        try old.discard()
        #expect(mail.drafts.load()?.id == new.id)
        #expect(try store.insertOutgoingSend(
            draftID: old.id, messageID: "<first@example.com>", threadID: nil, mime: mime, session: session))

        try await mail.eraseAll()

        #expect(mail.drafts.load() == nil)
        #expect(try !store.insertOutgoingSend(
            draftID: new.id, messageID: "<second@example.com>", threadID: nil, mime: mime, session: session))
        #expect(try store.insertOutgoingSend(
            draftID: old.id, messageID: "<first@example.com>", threadID: nil,
            mime: mime, session: store.outgoingSessionMark()))
    }

    @Test(arguments: [false, true])
    func aRefusedSendReopensForRetryOrCanBeCleared(clearDraft: Bool) async throws {
        let fixture = try recoveryFixture()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        let client = GmailClient(
            tokens: Token(), baseURL: FakeGmailServer.baseURL, session: FakeGmailServer.start(.apiDisabled))
        let store = try MailStore(url: fixture.url)
        try store.replaceSendAs(ComposeFixture.store().sendableAddresses())
        let draft = Draft(id: UUID(), to: "ada@example.com", subject: "Spring fair", unconfirmed: true)
        fixture.drafts.save(draft)
        let sender = MailSenders.gmail(client: client, store: store)
        let outgoing = OutgoingMail(draftID: draft.id, from: EmailAddress(address: "sam@example.com"),
                                    to: [EmailAddress(address: draft.to)], subject: draft.subject, body: "")
        // Kill boundary: the sender durably refuses, but Compose hasn't caught the error or rewritten its JSON.
        do {
            _ = try await sender.send(outgoing, threadID: nil)
            Issue.record("Expected Gmail to refuse the mail")
        } catch SendError.gmailRefused(status: 403, reason: _) {}
        #expect(fixture.drafts.load()?.unconfirmed == true)
        #expect(FakeGmailServer.received.isEmpty)

        let reopened = try MailStore(url: fixture.url)
        let mail = MailModel(store: reopened, syncer: ScriptedSyncer(), attachments: FakeAttachmentCache(),
                             sender: MailSenders.gmail(client: client, store: reopened), drafts: fixture.drafts)
        #expect(mail.drafts.load(in: reopened)?.unconfirmed == false)
        let compose = DraftOffer(reply: nil).continueDraft(with: ComposeOpener(mail: mail))
        #expect(compose.id == draft.id && compose.status == .editing && compose.canSend)
        if clearDraft {
            compose.to = ""
            compose.subject = ""
            compose.close()
            #expect(fixture.drafts.load() == nil)
            #expect(try reopened.outgoingOutcome(draftID: draft.id) == .refused)
            try await fixture.injector.write { try $0.execute(sql: "DROP TRIGGER rejectSendCleanup") }
            await mail.refresh()
            #expect(FakeGmailServer.received.isEmpty)
        } else {
            FakeGmailServer.serve(.fixture)
            try await fixture.injector.write { try $0.execute(sql: "DROP TRIGGER rejectSendCleanup") }
            compose.subject = "Edited after reopening"
            await compose.send()
            #expect(compose.status == .sent)
            #expect(FakeGmailServer.received.count == 1)
            #expect(try parse(#require(FakeGmailServer.received.first)).header("Subject") == compose.subject)
        }
        #expect(try reopened.outgoingOutcome(draftID: draft.id) == nil)
    }

    @Test(arguments: [false, true], [false, true])
    func confirmedDeliverySurvivesFailedCleanup(
        crashBeforeComposeHandlesDelivery: Bool, failSettlementUpdate: Bool
    ) async throws {
        let fixture = try recoveryFixture()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        if failSettlementUpdate {
            try await fixture.injector.write { db in
                try db.execute(sql: """
                    CREATE TRIGGER rejectSettlement BEFORE UPDATE ON outgoingSend
                    BEGIN SELECT RAISE(ABORT, 'injected settlement failure'); END
                    """)
            }
        }
        let client = GmailClient(
            tokens: Token(), baseURL: FakeGmailServer.baseURL, session: FakeGmailServer.start(.fixture))
        let store = try MailStore(url: fixture.url)
        try store.replaceSendAs(ComposeFixture.store().sendableAddresses())
        let sender = MailSenders.gmail(client: client, store: store)
        let compose = ComposeOpener.newMail(on: store, sender: sender, drafts: fixture.drafts)
        compose.to = "ada@example.com"
        compose.subject = "Spring fair"
        let notes = Data("Stalls open at ten.".utf8)
        #expect(try compose.attach(notes, filename: "notes.txt"))
        if crashBeforeComposeHandlesDelivery {
            var draft = try #require(fixture.drafts.load())
            draft.unconfirmed = true
            fixture.drafts.save(draft)
            let outgoing = OutgoingMail(
                draftID: draft.id, from: EmailAddress(address: "sam@example.com"),
                to: [EmailAddress(address: draft.to)], subject: draft.subject, body: "",
                attachments: [OutgoingAttachment(filename: "notes.txt", mimeType: "text/plain", data: notes)])
            _ = try await sender.send(outgoing, threadID: nil)
            #expect(fixture.drafts.load()?.unconfirmed == true)
        } else {
            await compose.send()
            #expect(compose.status == .sent)
            #expect(fixture.drafts.load() == nil)
        }
        #expect(FakeGmailServer.received.count == 1)
        #expect(try parse(#require(FakeGmailServer.received.first)).attachments.first?.data == notes)
        #expect(try store.outgoingOutcome(draftID: compose.id) == .delivered)
        #expect(try await store.reader.read { try Data.fetchOne($0, sql: "SELECT mime FROM outgoingSend") } == Data())

        let reopened = try MailStore(url: fixture.url)
        let mail = MailModel(store: reopened, syncer: ScriptedSyncer(), attachments: FakeAttachmentCache(),
                             sender: MailSenders.gmail(client: client, store: reopened), drafts: fixture.drafts)
        #expect(mail.drafts.load(in: reopened) == nil && fixture.drafts.load() == nil)
        #expect(!FileManager.default.fileExists(atPath: fixture.drafts.attachmentsRoot.path))
        #expect(try reopened.outgoingOutcome(draftID: compose.id) == .delivered)
        #expect(try !reopened.insertOutgoingSend(
            draftID: compose.id, messageID: "<duplicate@example.com>", threadID: nil, mime: notes,
            session: reopened.outgoingSessionMark()))
        try await fixture.injector.write { try $0.execute(sql: "DROP TRIGGER rejectSendCleanup") }
        await mail.refresh()
        #expect(try reopened.outgoingOutcome(draftID: compose.id) == nil)
        #expect(FakeGmailServer.received.count == 1)
    }

    private func recoveryFixture() throws -> (folder: URL, url: URL, injector: DatabaseQueue, drafts: DraftStore) {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appending(path: "Mail.sqlite")
        _ = try MailStore(url: url)
        let injector = try DatabaseQueue(path: url.path(percentEncoded: false))
        try injector.write { db in
            try db.execute(sql: """
                CREATE TRIGGER rejectSendCleanup BEFORE DELETE ON outgoingSend
                BEGIN SELECT RAISE(ABORT, 'injected send cleanup failure'); END
                """)
        }
        return (folder, url, injector, DraftStore(url: folder.appending(path: "Draft.json")))
    }

    @Test func failedStoreOpenKeepsComposeEditableWithoutDispatch() async throws {
        let fixture = try recoveryFixture()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        let client = GmailClient(
            tokens: Token(), baseURL: FakeGmailServer.baseURL, session: FakeGmailServer.start(.fixture))
        // SQLite cannot open a directory as its database. Exercise the same builder as Release.
        let mail = AppEnvironment.mail(
            storeURL: fixture.folder, client: client, attachmentsFolder: fixture.folder.appending(path: "Attachments"),
            draftURL: fixture.folder.appending(path: "Draft.json"))
        #expect(mail.store.isUnavailableFallback)
        try mail.store.replaceSendAs(ComposeFixture.store().sendableAddresses())
        let compose = ComposeOpener(mail: mail).compose(nil)
        compose.to = "ada@example.com"
        compose.subject = "Spring fair"
        #expect(compose.canSend)

        await compose.send()

        #expect(FakeGmailServer.received.isEmpty)
        let refused = try #require(compose.statusMessage)
        #expect(compose.status == .failed(refused) && refused.hasPrefix("Pillar couldn't save this mail for sending."))
        #expect(try mail.store.outgoingOutcome(draftID: compose.id) == nil)
        #expect(mail.drafts.load()?.unconfirmed == false)
        compose.subject = "Edited after failure"
        #expect(compose.canSend && mail.drafts.load()?.subject == compose.subject)
    }

    @Test func refusedSendCanBeRetriedAfterSettlementUpdateFails() async throws {
        let fixture = try recoveryFixture()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        // Preserve the separate DELETE-fault cases and isolate this fault to settlement.
        try await fixture.injector.write { db in
            try db.execute(sql: "DROP TRIGGER rejectSendCleanup")
            try db.execute(sql: """
                CREATE TRIGGER rejectSettlement BEFORE UPDATE ON outgoingSend
                BEGIN SELECT RAISE(ABORT, 'injected settlement failure'); END
                """)
        }
        let client = GmailClient(
            tokens: Token(), baseURL: FakeGmailServer.baseURL, session: FakeGmailServer.start(.apiDisabled))
        let store = try MailStore(url: fixture.url)
        try store.replaceSendAs(ComposeFixture.store().sendableAddresses())
        let compose = ComposeOpener.newMail(
            on: store, sender: MailSenders.gmail(client: client, store: store), drafts: fixture.drafts)
        compose.to = "ada@example.com"
        compose.subject = "Spring fair"

        await compose.send()

        #expect(FakeGmailServer.received.isEmpty)
        guard case .failed(let message) = compose.status else { Issue.record("Expected a refusal"); return }
        #expect(message.contains("Gmail refused"))
        #expect(try store.outgoingOutcome(draftID: compose.id) == .refused)
        #expect(try await store.reader.read { try Data.fetchOne($0, sql: "SELECT mime FROM outgoingSend") } == Data())

        try await fixture.injector.write { try $0.execute(sql: "DROP TRIGGER rejectSettlement") }
        let reopened = try MailStore(url: fixture.url)
        let mail = MailModel(store: reopened, syncer: ScriptedSyncer(), attachments: FakeAttachmentCache(),
                             sender: MailSenders.gmail(client: client, store: reopened), drafts: fixture.drafts)
        let retry = DraftOffer(reply: nil).continueDraft(with: ComposeOpener(mail: mail))
        #expect(retry.id == compose.id && retry.status == .editing && retry.canSend)
        retry.subject = "Edited after refusal"
        FakeGmailServer.serve(.fixture)
        await retry.send()
        #expect(retry.status == .sent)
        #expect(FakeGmailServer.received.count == 1)
        #expect(try parse(#require(FakeGmailServer.received.first)).header("Subject") == retry.subject)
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
        let thread = mail.thread(for: ThreadRoute(threadID: threadID))
        return try #require(thread.messages.first { $0.id == id })
    }

    /// FR-22, FR-24: a reply to the fixture mail sent to the alias reaches the fake Gmail from the alias, in the
    /// mail's thread, with its threading headers and the quote; after the next sync it is in that thread, not a new
    /// row (FR-20).
    @Test func fr24AReplyReachesTheFakeGmailFromTheAliasInItsThread() async throws {
        let mail = try await syncedMail()
        let reply = ComposeOpener(mail: mail).reply(.reply, to: try message("m-alias-1", in: "t-alias", of: mail))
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
        let thread = mail.thread(for: ThreadRoute(threadID: "t-alias"))
        #expect(thread.messages.map(\.id) == ["m-alias-1", "m-sent-1"])
        for _ in 0..<50 where mail.threads.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        #expect(mail.threads.map(\.id).sorted() == ["t-alias", "t-garden", "t-lunch", "t-news", "t-receipt"],
                "The reply made a row of its own")
    }

    /// FR-24: a forward to a new address reaches the fake Gmail as a new thread, with no threading headers, the
    /// original's headers and text in its body.
    @Test func fr24AForwardReachesTheFakeGmailAsANewThread() async throws {
        let mail = try await syncedMail()
        let forward = ComposeOpener(mail: mail).reply(.forward, to: try message("m-lunch-1", in: "t-lunch", of: mail))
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

    @Test func fr24OfflineReplyReplaysInItsOriginalThread() async throws {
        let mail = try await syncedMail(then: .offline)
        let reply = ComposeOpener(mail: mail).reply(.replyAll, to: try message("m-alias-1", in: "t-alias", of: mail))
        #expect(reply.cc == "bruno@example.com")
        reply.body = "Tonight." + reply.body
        await reply.send()

        #expect(reply.status == .queued)
        #expect(FakeGmailServer.received.isEmpty)
        #expect(mail.drafts.load() == nil)

        FakeGmailServer.serve(.fixture)
        await mail.refresh()
        await mail.refresh()
        for _ in 0..<100 where FakeGmailServer.received.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        #expect(FakeGmailServer.received.count == 1)
        let sent = try #require(FakeGmailServer.lastSent)
        #expect(sent.thread == "t-alias")
        let parsed = try parse(sent.raw)
        #expect(parsed.header("In-Reply-To") == "<m-alias-1@mail.example.com>")
        #expect(parsed.header("References") == "<plans-0@mail.example.com> <m-alias-1@mail.example.com>")
        #expect(parsed.header("Cc") == "bruno@example.com")
        #expect(parsed.body.hasPrefix("Tonight.\r\n"))
    }

    @Test func fr24OfflineForwardReplaysAsANewThread() async throws {
        let mail = try await syncedMail(then: .offline)
        let forward = ComposeOpener(mail: mail).reply(.forward, to: try message("m-alias-1", in: "t-alias", of: mail))
        forward.to = "dev@example.com"
        await forward.send()
        #expect(forward.status == .queued)

        FakeGmailServer.serve(.fixture)
        await mail.refresh()
        for _ in 0..<100 where FakeGmailServer.received.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        let sent = try #require(FakeGmailServer.lastSent)
        #expect(sent.thread.hasPrefix("t-sent-"))
        let parsed = try parse(sent.raw)
        #expect(parsed.header("In-Reply-To") == nil && parsed.header("References") == nil)
        #expect(parsed.header("Subject") == "Fwd: Plans for the spring fair")
        #expect(parsed.body.contains("Subject: Plans for the spring fair"))
    }

    /// FR-24: a new mail with an attachment whose name isn't ASCII reaches the fake Gmail through the live send
    /// service with the attachment's bytes, type and filename as attached.
    @Test func fr24ANewMailsAttachmentReachesTheFakeGmailWithItsBytesTypeAndName() async throws {
        let mail = try await syncedMail()
        let compose = ComposeOpener(mail: mail).compose(nil)
        compose.to = "ada@example.com"
        compose.subject = "Hall plan"
        compose.body = "The plan for the hall, and the notes."
        let notes = Data("Stalls open at ten.\nCafé by the door.\n".utf8)
        try compose.attach(notes, filename: "Café notes – spring fair.txt")
        try compose.attach(FakeGmailServer.logo, filename: "Hall plan.png")

        await compose.send()

        #expect(compose.status == .sent)
        let parsed = try parse(try #require(FakeGmailServer.received.last))
        #expect(parsed.attachments == [
            RawMessage.Attachment(filename: "Café notes – spring fair.txt", mimeType: "text/plain", data: notes),
            RawMessage.Attachment(filename: "Hall plan.png", mimeType: "image/png", data: FakeGmailServer.logo),
        ])
        #expect(parsed.body.contains("The plan for the hall"))
        #expect(!FileManager.default.fileExists(atPath: mail.drafts.attachmentsRoot.path),
                "The sent mail's attachment files stayed")
    }

    /// FR-24: a forward of the fixture receipt starts with its two attachments, fetches them through the live
    /// attachment cache from the fake Gmail at Send, and the fake receives each with exactly the original's bytes.
    @Test func fr24AForwardCarriesTheOriginalsAttachmentsByteForByte() async throws {
        let client = GmailClient(
            tokens: Token(), baseURL: FakeGmailServer.baseURL, session: FakeGmailServer.start(.fixture))
        let store = try MailStore.inMemory()
        let engine = SyncEngine(client: client, store: store)
        try await engine.sync()
        for _ in 0..<100 where try store.sendableAddresses().isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        let folder = FileManager.default.temporaryDirectory
            .appending(path: "ForwardCache-\(UUID().uuidString)", directoryHint: .isDirectory)
        let mail = MailModel(
            store: store, syncer: engine, attachments: try AttachmentCaches.live(store: store, client: client, folder: folder),
            sender: MailSenders.gmail(client: client, store: store), drafts: .temporary())
        let original = try message("m-receipt-1", in: "t-receipt", of: mail)

        let forward = ComposeOpener(mail: mail).reply(.forward, to: original)
        #expect(forward.attachments.map(\.filename) == ["receipt.txt", "voucher.png"])
        #expect(FakeGmailServer.attachmentRequests.isEmpty, "An attachment was fetched before Send")
        forward.to = "dev@example.com"
        await forward.send()

        #expect(forward.status == .sent)
        let parsed = try parse(try #require(FakeGmailServer.lastSent?.raw))
        let expected = [
            RawMessage.Attachment(
                filename: "receipt.txt", mimeType: "text/plain",
                data: try await client.attachment(messageID: "m-receipt-1", attachmentID: "att-receipt-1")),
            RawMessage.Attachment(
                filename: "voucher.png", mimeType: "image/png",
                data: try await client.attachment(messageID: "m-receipt-1", attachmentID: "att-receipt-2")),
        ]
        #expect(parsed.attachments == expected)
        #expect(expected[1].data == FakeGmailServer.logo)
        #expect(parsed.header("Subject") == "Fwd: Your receipt for December")
    }

    /// PILLAR-D45, A: with the fake Gmail offline, a forward whose attachments aren't on the phone is refused
    /// before any send, with nothing taken, and the draft keeps the forward with its attachments.
    @Test func fr24OfflineAForwardWhoseAttachmentsArentHereSendsNothing() async throws {
        let client = GmailClient(
            tokens: Token(), baseURL: FakeGmailServer.baseURL, session: FakeGmailServer.start(.fixture))
        let store = try MailStore.inMemory()
        let engine = SyncEngine(client: client, store: store)
        try await engine.sync()
        for _ in 0..<100 where try store.sendableAddresses().isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        let folder = FileManager.default.temporaryDirectory
            .appending(path: "ForwardCache-\(UUID().uuidString)", directoryHint: .isDirectory)
        let mail = MailModel(
            store: store, syncer: engine, attachments: try AttachmentCaches.live(store: store, client: client, folder: folder),
            sender: MailSenders.gmail(client: client, store: store), drafts: .temporary())
        let forward = ComposeOpener(mail: mail).reply(.forward, to: try message("m-receipt-1", in: "t-receipt", of: mail))
        forward.to = "dev@example.com"
        FakeGmailServer.serve(.offline)

        await forward.send()

        let refused = try #require(forward.statusMessage)
        #expect(forward.status == .failed(refused) && refused.contains("there's no connection to download it"))
        #expect(FakeGmailServer.received.isEmpty)
        #expect(forward.attachmentStates.count == 2)
        #expect(forward.attachmentStates.values.allSatisfy { $0 == .needsConnection })
        let kept = try #require(mail.drafts.load())
        #expect(kept.kind == .forward)
        #expect(kept.attachments.map(\.filename) == ["receipt.txt", "voucher.png"])
    }
}
