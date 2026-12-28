import Foundation
import GRDB
import PillarStore
@testable import PillarSync
import Testing
@testable import Pillar

/// In `MailModelTests`, whose tests run one at a time: these start `FakeGmailServer`, whose one mode is the whole
/// process's.
extension MailModelTests {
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
        let mail = MailModel(
            store: store, syncer: engine, attachments: FakeAttachmentCache(),
            sender: MailSenders.gmail(client: client, store: store), drafts: .temporary())

        let compose = ComposeOpener(mail: mail).compose(nil)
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
        await engine.waitForOutgoingReplay()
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

    @Test func draftEditsAndAttachmentCleanupLeaveTheSnapshotUntilDiscardOrSignOut() async throws {
        let store = try ComposeFixture.store()
        let mail = MailModel(store: store, syncer: ScriptedSyncer())
        let opener = ComposeOpener(mail: mail)
        defer { mail.drafts.delete() }
        let mime = Data("Fixture message".utf8)
        let old = opener.compose(nil)
        old.to = "ada@example.com"
        #expect(old.attach(Data("Notes".utf8), filename: "notes.txt", mimeType: "text/plain"))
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
    func failedDiscardKeepsTheDraftAndItsAttachment(canOfferReplacement: Bool) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "Mail.sqlite")
        let store = try MailStore(url: url)
        let mail = MailModel(store: store, syncer: ScriptedSyncer())
        let opener = ComposeOpener(mail: mail)
        defer { mail.drafts.delete() }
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
        #expect(mail.drafts.load()?.id == draft.id)
        #expect(draft.isEditable)
        #expect(try mail.drafts.fileData(of: part.id, draft: draft.id) == attachment)
        #expect(try await store.reader.read { try Data.fetchOne($0, sql: "SELECT mime FROM outgoingSend") } == mime)
        try await injector.write { try $0.execute(sql: "DROP TRIGGER rejectDiscard") }

        if canOfferReplacement {
            #expect(try offer.discardDraft(with: opener).id != draft.id)
        } else {
            try draft.discard()
            #expect(!draft.isEditable)
        }
        #expect(mail.drafts.load() == nil)
        #expect(!FileManager.default.fileExists(atPath: mail.drafts.fileURL(of: part.id, draft: draft.id).path))
        #expect(try await store.reader.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM outgoingSend") } == 0)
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
        let compose = ComposeModel(store: store, sender: sender, drafts: fixture.drafts, cache: FakeAttachmentCache())
        compose.to = "ada@example.com"
        compose.subject = "Spring fair"
        let notes = Data("Stalls open at ten.".utf8)
        #expect(compose.attach(notes, filename: "notes.txt", mimeType: "text/plain"))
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
        #expect(compose.status == .failed(ComposeModel.message(for: .localStorage)))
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
        let compose = ComposeModel(store: store, sender: MailSenders.gmail(client: client, store: store),
                                   drafts: fixture.drafts, cache: FakeAttachmentCache())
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
        let thread = ThreadModel(threadID: threadID, store: mail.store, attachments: mail.attachments)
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
        compose.attach(notes, filename: "Café notes – spring fair.txt", mimeType: "text/plain")
        compose.attach(FakeGmailServer.logo, filename: "Hall plan.png", mimeType: "image/png")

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

        #expect(forward.status == .failed(ComposeModel.message(for: ComposeModel.AttachmentFetchError.needsConnection)))
        #expect(FakeGmailServer.received.isEmpty)
        #expect(forward.attachmentStates.count == 2)
        #expect(forward.attachmentStates.values.allSatisfy { $0 == .needsConnection })
        let kept = try #require(mail.drafts.load())
        #expect(kept.kind == .forward)
        #expect(kept.attachments.map(\.filename) == ["receipt.txt", "voucher.png"])
    }
}
