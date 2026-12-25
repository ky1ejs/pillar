import Foundation
import GRDB
import PillarStore
import Synchronization
import Testing
@testable import PillarSync

// The send service (PILLAR-129): FR-23's alias guard and From read-back, and the sends of FR-24, against `FakeGmail`.
// Every person is made up, on example.com.

@Suite(.timeLimit(.minutes(1)))
struct MailSenderTests {
    static let alias = EmailAddress(name: "Sam at Work", address: "sam.alias@example.com")
    static let pending = EmailAddress(name: "Sam Pending", address: "sam.pending@example.com")
    static let draftID = UUID(uuidString: "0B9E4C1A-6D2F-4A8B-9C3D-2E1F0A9B8C7D")!

    /// The fixture's send-as list as the store keeps it: the primary address, an accepted alias and a pending one.
    static func store() throws -> MailStore {
        let store = try MailStore.inMemory()
        try store.replaceSendAs([
            SendAsAddress(address: FakeGmail.me.address, displayName: FakeGmail.me.name, isPrimary: true, isDefault: true),
            SendAsAddress(address: alias.address, displayName: alias.name, verificationStatus: "accepted"),
            SendAsAddress(address: pending.address, displayName: pending.name, verificationStatus: "pending"),
        ])
        return store
    }

    static func mail(
        from: EmailAddress = alias, to: [EmailAddress] = [FakeGmail.ada], attachments: [OutgoingAttachment] = [],
        inReplyTo: String? = nil
    ) -> OutgoingMail {
        OutgoingMail(
            draftID: draftID, from: from, to: to, subject: "Lunch on Friday", body: "Noon works.\nSam",
            attachments: attachments, inReplyTo: inReplyTo, references: inReplyTo.map { [$0] } ?? [])
    }

    private static func outgoingMIME(in store: MailStore) throws -> Data? {
        try store.reader.read { try Data.fetchOne($0, sql: "SELECT mime FROM outgoingSend") }
    }

    static func sender(
        _ gmail: FakeGmail, store: MailStore? = nil, tokens: any AccessTokenProvider = FixedToken()
    ) throws -> any MailSender {
        MailSenders.gmail(client: gmail.client(tokens: tokens), store: try store ?? Self.store())
    }

    /// FR-23: a From the account may not send from (the fixture's pending alias) is refused before any request.
    @Test func FR23_aPendingAliasIsRefusedBeforeAnyRequest() async throws {
        let gmail = FakeGmail()
        let sender = try Self.sender(gmail)

        await #expect(throws: SendError.refusedAddress) { try await sender.send(Self.mail(from: Self.pending), threadID: nil) }
        await #expect(throws: SendError.refusedAddress) {
            try await sender.send(Self.mail(from: EmailAddress(address: "someone@example.com")), threadID: nil)
        }
        #expect(gmail.calls.isEmpty && gmail.settingsCalls.isEmpty)
        #expect(gmail.received.isEmpty)
    }

    /// FR-23: with no send-as list stored, nothing can be shown sendable, so nothing is sent.
    @Test func FR23_anEmptyStoreRefusesEveryAddress() async throws {
        let gmail = FakeGmail()
        let sender = try Self.sender(gmail, store: MailStore.inMemory())

        await #expect(throws: SendError.refusedAddress) { try await sender.send(Self.mail(from: FakeGmail.me), threadID: nil) }
        #expect(gmail.calls.isEmpty)
    }

    /// FR-24: a new mail with an attachment reaches Gmail as a raw message that parses back to its headers, text and
    /// attachment bytes; the From is read back and matches.
    @Test func FR24_sendsANewMailAndReadsItsFromBack() async throws {
        let gmail = FakeGmail()
        let bytes = Data((0..<500).map { UInt8($0 % 256) })
        let mail = Self.mail(attachments: [OutgoingAttachment(filename: "plan.pdf", mimeType: "application/pdf", data: bytes)])

        let store = try Self.store()
        let result = try await Self.sender(gmail, store: store).send(mail, threadID: nil)
        guard case .sent(let sent) = result else { Issue.record("Expected Gmail receipt"); return }

        #expect(try store.outgoingOutcome(draftID: mail.draftID) == .delivered)
        #expect(try Self.outgoingMIME(in: store) == Data())
        try store.removeSettledOutgoingSends(keeping: nil)
        #expect(try await store.reader.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM outgoingSend") } == 0)
        #expect(sent == SentMail(messageID: "sent-1", threadID: "t-sent-1", fromCheck: .matches))
        #expect(gmail.calls.map(\.path) == ["messages/send", "messages/sent-1"])
        #expect(gmail.calls[0].method == "POST")
        #expect(gmail.calls[1].query["format"] == "metadata")
        let received = try #require(gmail.received.first)
        #expect(gmail.received.count == 1 && received.threadID == nil)
        let parsed = try ParsedEntity(received.raw)
        #expect(try parsed.addresses("From") == [Self.alias])
        #expect(try parsed.addresses("To") == [FakeGmail.ada])
        #expect(try parsed.header("Subject") == "Lunch on Friday")
        #expect(try parsed.header("Message-ID") == "<\(Self.draftID.uuidString.lowercased())@example.com>")
        let parts = try parsed.parts()
        #expect(String(decoding: try parts[0].decodedBody(), as: UTF8.self).hasPrefix("Noon works.\r\nSam"))
        #expect(try parts[1].decodedBody() == bytes)
    }

    /// The request body is `{"raw": ..., "threadId": ...}`, the raw message in base64url.
    @Test func postsTheRawMessageAndTheThreadID() async throws {
        let gmail = FakeGmail()
        gmail.add("m1", thread: "t1", minutes: 0)

        _ = try await Self.sender(gmail).send(Self.mail(inReplyTo: "<m1@mail.example.com>"), threadID: "t1")

        let body = try #require(gmail.calls.first?.body)
        let json = try #require(try JSONSerialization.jsonObject(with: body) as? [String: String])
        #expect(Set(json.keys) == ["raw", "threadId"])
        #expect(json["threadId"] == "t1")
        #expect(Data(base64URLEncoded: json["raw"]!) == gmail.received.first?.raw)
    }

    /// FR-23: Gmail sending from another address than the one picked (here the primary) is flagged in the result,
    /// not thrown: the mail has gone.
    @Test func FR23_aFromGmailRewroteIsFlagged() async throws {
        let gmail = FakeGmail()
        gmail.sendFrom(FakeGmail.me)

        let result = try await Self.sender(gmail).send(Self.mail(), threadID: nil)
        guard case .sent(let sent) = result else { Issue.record("Expected Gmail receipt"); return }

        #expect(sent.fromCheck == .differs(sentFrom: FakeGmail.me.address))
        #expect(gmail.received.count == 1)
    }

    @Test func aFailedReadBackLeavesTheFromUnchecked() async throws {
        let gmail = FakeGmail()
        gmail.goOffline(paths: ["messages/sent-1"])

        let result = try await Self.sender(gmail).send(Self.mail(), threadID: nil)
        guard case .sent(let sent) = result else { Issue.record("Expected Gmail receipt"); return }

        #expect(sent == SentMail(messageID: "sent-1", threadID: "t-sent-1", fromCheck: .unchecked))
    }

    /// The answer to a send Gmail took is lost on the way back: a look-up by `Message-ID` finds the mail, so it isn't
    /// sent again, and exactly one mail is sent.
    @Test func aDroppedAnswerAfterGmailTookTheMailSendsItOnce() async throws {
        let gmail = FakeGmail()
        gmail.dropAnswer("messages/send")

        let result = try await Self.sender(gmail).send(Self.mail(), threadID: nil)
        guard case .sent(let sent) = result else { Issue.record("Expected Gmail receipt"); return }

        #expect(gmail.received.count == 1)
        #expect(sent == SentMail(messageID: "sent-1", threadID: "t-sent-1", fromCheck: .matches))
        #expect(gmail.calls.map(\.path) == ["messages/send", "messages", "messages/sent-1"])
        #expect(gmail.calls[1].query["q"] == "rfc822msgid:\(Self.draftID.uuidString.lowercased())@example.com")
    }

    @Test func aServerErrorAndSearchMissLeaveTheSendUnconfirmed() async throws {
        let gmail = FakeGmail()
        gmail.fail("messages/send", with: [503])
        let store = try Self.store()
        let sender = GmailMailSender(client: gmail.client(), store: store)

        await #expect(throws: SendError.unconfirmed) {
            try await sender.send(Self.mail(), threadID: nil)
        }
        await sender.replay()
        #expect(gmail.received.isEmpty)
        #expect(gmail.calls.map(\.path) == ["messages/send", "messages", "messages"])
        #expect(try store.outgoingOutcome(draftID: Self.draftID) == .pending)
    }

    @Test func aLateSearchReceiptSettlesWithoutAnotherSend() async throws {
        let gmail = FakeGmail()
        gmail.dropAnswer("messages/send")
        gmail.lagSearch(times: 2)
        let store = try Self.store()
        let sender = GmailMailSender(client: gmail.client(), store: store)

        await #expect(throws: SendError.unconfirmed) { try await sender.send(Self.mail(), threadID: nil) }
        await sender.replay()
        #expect(try store.outgoingOutcome(draftID: Self.draftID) == .pending)
        await sender.replay()
        #expect(try store.outgoingOutcome(draftID: Self.draftID) == .delivered)
        #expect(gmail.received.count == 1)
        #expect(gmail.calls.filter { $0.path == "messages/send" }.count == 1)
        #expect(gmail.calls.filter { $0.path == "messages" }.allSatisfy { $0.query["labelIds"] == "SENT" })
    }

    /// A response and its lookup are both lost. The exact submitted bytes survive reopening and a changed retry
    /// cannot replace the unresolved row or reach Gmail.
    @Test func anUnconfirmedSendSurvivesReopenWithItsAttachmentAndIdentity() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "Mail.sqlite")
        let gmail = FakeGmail()
        gmail.add("m1", thread: "t1", minutes: 0)
        gmail.dropAnswer("messages/send")
        gmail.goOffline(paths: ["messages"])
        let attachment = OutgoingAttachment(filename: "notes.txt", mimeType: "text/plain", data: Data("Notes".utf8))
        var mail = Self.mail(attachments: [attachment], inReplyTo: "<m1@mail.example.com>")
        do {
            let store = try MailStore(url: url)
            try store.replaceSendAs(Self.store().sendableAddresses())
            await #expect(throws: SendError.unconfirmed) {
                try await Self.sender(gmail, store: store).send(mail, threadID: "t1")
            }
        }

        let reopened = try MailStore(url: url)
        let snapshot = try await reopened.reader.read { db -> (Data, String, String)? in
            guard let row = try Row.fetchOne(db, sql: "SELECT * FROM outgoingSend") else { return nil }
            return (row["mime"], row["messageId"], row["threadId"])
        }
        let (raw, messageID, threadID) = try #require(snapshot)
        #expect(raw == gmail.received.first?.raw)
        #expect(messageID == "<\(Self.draftID.uuidString.lowercased())@example.com>")
        #expect(threadID == "t1")
        let parts = try ParsedEntity(raw).parts()
        #expect(try parts[1].decodedBody() == attachment.data)

        mail.subject = "Changed subject"
        await #expect(throws: SendError.unconfirmed) {
            try await Self.sender(gmail, store: reopened).send(mail, threadID: "t1")
        }
        #expect(gmail.received.count == 1)
        #expect(gmail.calls.map(\.path) == ["messages/send"])
        #expect(try await reopened.reader.read {
            try Data.fetchOne($0, sql: "SELECT mime FROM outgoingSend")
        } == raw)
    }

    @Test func offlineSendQueuesAndReplaysTheSameBytesAfterReopening() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "Mail.sqlite")
        let gmail = FakeGmail()
        gmail.add("m1", thread: "t1", minutes: 0)
        gmail.goOffline()
        let mail = Self.mail(
            attachments: [OutgoingAttachment(filename: "notes.txt", mimeType: "text/plain", data: Data([0, 1, 255]))],
            inReplyTo: "<m1@mail.example.com>")
        do {
            let store = try MailStore(url: url)
            try store.replaceSendAs(Self.store().sendableAddresses())
            #expect(try await Self.sender(gmail, store: store).send(mail, threadID: "t1") == .queued)
            #expect(try store.outgoingOutcome(draftID: mail.draftID) == .queued)
        }
        #expect(gmail.calls.isEmpty && gmail.received.isEmpty)

        let store = try MailStore(url: url)
        let raw = try Self.outgoingMIME(in: store)
        gmail.goOnline()
        let sender = GmailMailSender(client: gmail.client(), store: store)
        async let first: Void = sender.replay()
        async let second: Void = sender.replay()
        _ = await (first, second)
        await sender.replay()
        #expect(try store.outgoingOutcome(draftID: mail.draftID) == .delivered)
        #expect(gmail.calls.first?.path == "messages")
        #expect(gmail.calls.filter { $0.path == "messages/send" }.count == 1)
        #expect(gmail.received.first?.raw == raw)
        #expect(gmail.received.first?.threadID == "t1")
    }

    @Test func replayRefusalKeepsItsSnapshotAndStopsFurtherDispatch() async throws {
        let gmail = FakeGmail()
        gmail.goOffline()
        let store = try Self.store()
        let sender = GmailMailSender(client: gmail.client(), store: store)
        #expect(try await sender.send(Self.mail(), threadID: nil) == .queued)
        let raw = try Self.outgoingMIME(in: store)

        gmail.goOnline()
        gmail.fail("messages/send", with: [400])
        await sender.replay()
        await sender.replay()
        #expect(try store.outgoingOutcome(draftID: Self.draftID) == .replayRefused)
        #expect(try Self.outgoingMIME(in: store) == raw)
        #expect(gmail.calls.map(\.path) == ["messages", "messages/send"])
        #expect(gmail.received.isEmpty)
    }

    @Test func rateLimitedReplayBacksOffAndLooksUpSentBeforeEveryPost() async throws {
        let gmail = FakeGmail()
        gmail.goOffline()
        let store = try Self.store()
        let initial = Date(timeIntervalSince1970: 1_766_241_600)
        let now = Mutex(initial)
        let sender = GmailMailSender(client: gmail.client(), store: store, now: { now.withLock { $0 } })
        #expect(try await sender.send(Self.mail(), threadID: nil) == .queued)

        gmail.goOnline()
        gmail.fail("messages/send", with: [429], retryAfter: "45")
        gmail.fail("messages/send", with: [403], reason: "userRateLimitExceeded")
        let session = store.outgoingSessionMark()
        let messageID = "<\(Self.draftID.uuidString.lowercased())@example.com>"

        await sender.replay()
        let first = try #require(store.outgoingSends(session: session).first)
        #expect(first.outcome == .queued && first.retryAt == initial.addingTimeInterval(45))
        now.withLock { $0 = initial.addingTimeInterval(44) }
        await sender.replay()
        #expect(gmail.calls.map(\.path) == ["messages", "messages/send"])

        now.withLock { $0 = initial.addingTimeInterval(45) }
        await sender.replay()
        let second = try #require(store.outgoingSends(session: session).first)
        #expect(second.outcome == .queued && second.retryAt == initial.addingTimeInterval(47))
        #expect(try await store.claimOutgoingSend(first, session: session) == nil)

        now.withLock { $0 = initial.addingTimeInterval(47) }
        await sender.replay()
        await sender.replay()
        #expect(gmail.calls.map(\.path) == [
            "messages", "messages/send", "messages", "messages/send", "messages", "messages/send", "messages/sent-1",
        ])
        #expect(gmail.calls.filter { $0.path == "messages" }.allSatisfy {
            $0.query["labelIds"] == "SENT" && $0.query["q"] == "rfc822msgid:\(messageID.dropFirst().dropLast())"
        })
        #expect(gmail.received.count == 1)
        #expect(try store.outgoingOutcome(draftID: Self.draftID) == .delivered)
    }

    @Test func queueHandoffWakesAfterAReconnectPassThatSawTheLiveClaim() async throws {
        let gmail = FakeGmail()
        gmail.goOffline()
        let held = gmail.hold("messages/send")
        defer { held.open() }
        let client = gmail.client()
        let store = try Self.store()
        let engine = SyncEngine(client: client, store: store)
        let sender = MailSenders.gmail(client: client, store: store, syncer: engine)
        let send = Task { try await sender.send(Self.mail(), threadID: nil) }
        await held.arrived()

        gmail.goOnline()
        try await engine.sync()
        await engine.waitForOutgoingReplay()
        #expect(gmail.calls.filter { $0.path == "messages" }.count == 1)
        #expect(try store.outgoingOutcome(draftID: Self.draftID) == .pending)
        #expect(gmail.received.isEmpty)

        let replaySend = gmail.hold("messages/send")
        defer { replaySend.open() }
        held.open()
        #expect(try await send.value == .queued)
        await replaySend.arrived()
        replaySend.open()
        await engine.waitForOutgoingReplay()
        #expect(gmail.calls.filter { $0.path == "messages/send" }.count == 1)
        #expect(gmail.received.count == 1)
        #expect(try store.outgoingOutcome(draftID: Self.draftID) == .delivered)
    }

    /// Holds the second token request through cancellation so the POST preflight sees the cancelled sync.
    private actor HeldSendToken: AccessTokenProvider {
        let held = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        private var count = 0
        private var pending: CheckedContinuation<Void, Never>?

        func accessToken() async throws -> String {
            count += 1
            if count == 2 {
                await withCheckedContinuation { continuation in
                    pending = continuation
                    held.continuation.yield()
                }
            }
            return "test-token"
        }

        func release() {
            pending?.resume()
            pending = nil
        }
    }

    @Test func replacementSyncReplaysAfterTheCancelledWorkerRequeuesItsClaim() async throws {
        let gmail = FakeGmail()
        gmail.goOffline()
        let store = try Self.store()
        let sender = GmailMailSender(client: gmail.client(), store: store)
        #expect(try await sender.send(Self.mail(), threadID: nil) == .queued)
        gmail.goOnline()

        let token = HeldSendToken()
        let engine = SyncEngine(client: gmail.client(tokens: token), store: store)
        await engine.outgoingQueued(at: .now, session: store.outgoingSessionMark())
        var arrival = token.held.stream.makeAsyncIterator()
        _ = await arrival.next()
        #expect(try store.outgoingOutcome(draftID: Self.draftID) == .pending)

        await engine.cancelSync()
        // The replacement can finish reading mail while the cancelled worker still owns the claim.
        #expect(try await engine.sync() == .full)
        #expect(try store.outgoingOutcome(draftID: Self.draftID) == .pending)
        #expect(gmail.received.isEmpty)

        await token.release()
        await engine.waitForOutgoingReplay()
        #expect(try store.outgoingOutcome(draftID: Self.draftID) == .delivered)
        #expect(gmail.calls.filter { $0.path == "messages" }.count == 2)
        #expect(gmail.calls.filter { $0.path == "messages/send" }.count == 1)
        #expect(gmail.received.count == 1)
    }

    @Test func cancelledReplayAfterPostOnlyLooksForAReceipt() async throws {
        let gmail = FakeGmail()
        gmail.goOffline()
        let store = try Self.store()
        let sender = GmailMailSender(client: gmail.client(), store: store)
        #expect(try await sender.send(Self.mail(), threadID: nil) == .queued)
        gmail.goOnline()

        let sendResponse = gmail.hold("messages/send")
        defer { sendResponse.open() }
        let engine = SyncEngine(client: gmail.client(), store: store)
        await engine.outgoingQueued(at: .now, session: store.outgoingSessionMark())
        await sendResponse.arrived()

        await engine.cancelSync()
        await engine.waitForOutgoingReplay()
        #expect(try store.outgoingOutcome(draftID: Self.draftID) == .pending)
        #expect(gmail.received.count == 1)

        gmail.lagSearch(times: 1)
        try await engine.sync()
        await engine.waitForOutgoingReplay()
        #expect(try store.outgoingOutcome(draftID: Self.draftID) == .pending)

        try await engine.sync()
        await engine.waitForOutgoingReplay()
        #expect(try store.outgoingOutcome(draftID: Self.draftID) == .delivered)
        #expect(gmail.calls.filter { $0.path == "messages/send" }.count == 1)
        #expect(gmail.received.count == 1)
    }

    @Test func incomingRefreshCommitsWhileTheSentLookupIsHeld() async throws {
        let gmail = FakeGmail()
        let store = try Self.store()
        let engine = SyncEngine(client: gmail.client(), store: store)
        try await engine.sync()
        await engine.waitForOutgoingReplay()

        let session = store.outgoingSessionMark()
        let sender = GmailMailSender(client: gmail.client(), store: store)
        gmail.goOffline()
        #expect(try await sender.send(Self.mail(), threadID: nil) == .queued)
        let outgoing = try #require(store.outgoingSends(session: session).first)
        #expect(try await store.claimOutgoingSend(outgoing, session: session) != nil)
        gmail.goOnline()

        gmail.add("new-message", thread: "new-thread", minutes: 0)
        let lookup = gmail.hold("messages")
        defer { lookup.open() }
        let refresh = Task { try await engine.sync() }
        await lookup.arrived()
        #expect(try await refresh.value == .incremental)
        #expect(try store.messageIDs(inThreads: ["new-thread"]) == ["new-thread": ["new-message"]])
        #expect(try store.outgoingOutcome(draftID: Self.draftID) == .pending)
        #expect(gmail.calls.allSatisfy { $0.path != "messages/send" })

        lookup.open()
        await engine.waitForOutgoingReplay()
        #expect(try store.outgoingOutcome(draftID: Self.draftID) == .pending)
        #expect(gmail.calls.allSatisfy { $0.path != "messages/send" })
    }

    @Test func aCrashAfterClaimNeverRepeatsADispatchWithoutAReceipt() async throws {
        let gmail = FakeGmail()
        gmail.goOffline()
        let store = try Self.store()
        let sender = GmailMailSender(client: gmail.client(), store: store)
        #expect(try await sender.send(Self.mail(), threadID: nil) == .queued)
        let session = store.outgoingSessionMark()
        let outgoing = try #require(store.outgoingSends(session: session).first)
        #expect(try await store.claimOutgoingSend(outgoing, session: session) != nil)

        gmail.goOnline()
        await sender.replay()
        #expect(gmail.calls.map(\.path) == ["messages"])
        #expect(try store.outgoingOutcome(draftID: Self.draftID) == .pending)
    }

    @Test func aDefiniteRefusalCanBeRetriedAfterSnapshotDeletionFails() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "Mail.sqlite")
        let store = try MailStore(url: url)
        try store.replaceSendAs(Self.store().sendableAddresses())
        let injector = try DatabaseQueue(path: url.path(percentEncoded: false))
        try await injector.write { db in
            try db.execute(sql: """
                CREATE TRIGGER rejectSendDeletion BEFORE DELETE ON outgoingSend
                BEGIN SELECT RAISE(ABORT, 'injected send deletion failure'); END
                """)
        }
        let refused = FakeGmail()
        refused.fail("messages/send", with: [400])
        await #expect(throws: SendError.gmailRefused(status: 400, reason: nil)) {
            try await Self.sender(refused, store: store).send(Self.mail(), threadID: nil)
        }
        #expect(refused.received.isEmpty)
        #expect(throws: DatabaseError.self) { try store.removeSettledOutgoingSends(keeping: nil) }
        #expect(try store.outgoingOutcome(draftID: Self.draftID) == .refused)
        try await injector.write { try $0.execute(sql: "DROP TRIGGER rejectSendDeletion") }

        let reopened = try MailStore(url: url)
        let online = FakeGmail()
        var edited = Self.mail()
        edited.subject = "Edited after refusal"
        _ = try await Self.sender(online, store: reopened).send(edited, threadID: nil)

        #expect(online.calls.map(\.path) == ["messages/send", "messages/sent-1"])
        let sent = try #require(online.received.first)
        #expect(try ParsedEntity(sent.raw).header("Subject") == edited.subject)
        #expect(try reopened.outgoingOutcome(draftID: Self.draftID) == .delivered)
        try reopened.removeSettledOutgoingSends(keeping: nil)
        #expect(try await reopened.reader.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM outgoingSend") } == 0)
    }

    /// A failed TLS handshake, as behind a captive portal, never sent the mail: no connection, and no look-up.
    @Test func aFailedHandshakeIsNoConnection() async throws {
        let gmail = FakeGmail()
        gmail.goOffline(with: .secureConnectionFailed)

        #expect(try await Self.sender(gmail).send(Self.mail(), threadID: nil) == .queued)
        #expect(gmail.calls.isEmpty && gmail.received.isEmpty)
    }

    @Test func aTokenThatCantRefreshIsNoConnectionAndAGoneGrantNeedsSignIn() async throws {
        let gmail = FakeGmail()

        let sender = try Self.sender(gmail, tokens: FailingToken(error: .refreshUnavailable))
        #expect(try await sender.send(Self.mail(), threadID: nil) == .queued)
        await #expect(throws: SendError.needsSignIn) {
            try await Self.sender(gmail, tokens: FailingToken(error: .needsSignIn)).send(Self.mail(), threadID: nil)
        }
        gmail.fail("messages/send", with: [401])
        await #expect(throws: SendError.needsSignIn) { try await Self.sender(gmail).send(Self.mail(), threadID: nil) }
        gmail.refuse("messages/send", reason: "insufficientPermissions", details: ["ACCESS_TOKEN_SCOPE_INSUFFICIENT"])
        await #expect(throws: SendError.needsSignIn) { try await Self.sender(gmail).send(Self.mail(), threadID: nil) }
        #expect(gmail.received.isEmpty)
    }

    @Test func gmailsRefusalCarriesItsReasonCodes() async throws {
        let gmail = FakeGmail()
        gmail.refuse("messages/send", status: 400, reason: "invalidArgument", errorStatus: "INVALID_ARGUMENT")

        await #expect(throws: SendError.gmailRefused(
            status: 400, reason: GmailErrorReason(reason: "invalidArgument", status: "INVALID_ARGUMENT"))
        ) { try await Self.sender(gmail).send(Self.mail(), threadID: nil) }
        #expect(gmail.calls.map(\.path) == ["messages/send"])
    }

    @Test func aMessageOverTheLimitIsTooLarge() async throws {
        let gmail = FakeGmail()
        let big = OutgoingAttachment(
            filename: "big.bin", mimeType: "application/octet-stream", data: Data(count: GmailMailSender.maxMessageBytes))

        await #expect(throws: SendError.tooLarge) {
            try await Self.sender(gmail).send(Self.mail(attachments: [big]), threadID: nil)
        }
        #expect(gmail.calls.isEmpty)

        gmail.fail("messages/send", with: [413])
        await #expect(throws: SendError.tooLarge) { try await Self.sender(gmail).send(Self.mail(), threadID: nil) }
        #expect(gmail.calls.map(\.path) == ["messages/send"])
    }

    /// FR-24: a built message of exactly Gmail's limit (`OutgoingMail.maxMessageBytes`, 25 MiB of the raw message,
    /// attachments in base64) is sent; one byte more is refused as too large before any request. The minimum the
    /// compose screen checks before fetching anything is never more than the built size.
    @Test func FR24_aMessageAtTheLimitIsSentAndOneByteOverIsRefused() async throws {
        let date = Date(timeIntervalSince1970: 1_766_241_600)
        func mail(attachment size: Int, padding: Int) -> OutgoingMail {
            var mail = Self.mail(attachments: [OutgoingAttachment(
                filename: "big.bin", mimeType: "application/octet-stream", data: Data(count: size))])
            // A body of one short line: each character adds one byte to the message.
            mail.body = String(repeating: "a", count: padding)
            return mail
        }
        func built(_ mail: OutgoingMail) throws -> Int { try MIMEBuilder.build(mail, date: date).data.count }

        // The message with an empty attachment, and what n bytes of attachment add: their base64, in lines of 76
        // characters each ending CRLF. The largest n, in steps of 3 bytes, whose message is within the limit.
        let overhead = try built(mail(attachment: 0, padding: 0))
        func encoded(_ size: Int) -> Int {
            let characters = (size + 2) / 3 * 4
            return characters + 2 * ((characters + 75) / 76)
        }
        var size = (OutgoingMail.maxMessageBytes - overhead) / 78 * 57
        while overhead + encoded(size + 3) <= OutgoingMail.maxMessageBytes { size += 3 }
        let padding = OutgoingMail.maxMessageBytes - overhead - encoded(size)
        #expect(padding < 60)
        let atLimit = mail(attachment: size, padding: padding)
        #expect(try built(atLimit) == OutgoingMail.maxMessageBytes)
        #expect(OutgoingMail.minimumEncodedSize(attachmentSizes: [size], text: atLimit.body) <= OutgoingMail.maxMessageBytes)

        let gmail = FakeGmail()
        let sender = GmailMailSender(client: gmail.client(tokens: FixedToken()), store: try Self.store(), now: { date })
        let over = mail(attachment: size, padding: padding + 1)
        await #expect(throws: SendError.tooLarge) { try await sender.send(over, threadID: nil) }
        #expect(gmail.calls.isEmpty)

        _ = try await sender.send(atLimit, threadID: nil)
        #expect(gmail.received.count == 1)
    }

    @Test func aMailTheBuilderRefusesIsNeverSent() async throws {
        let gmail = FakeGmail()

        await #expect(throws: SendError.invalidMail(.noRecipients)) {
            try await Self.sender(gmail).send(Self.mail(to: []), threadID: nil)
        }
        #expect(gmail.calls.isEmpty)
    }

    /// FR-24: a reply passes its thread id, and the sent message is in that thread in the store after the next sync.
    @Test func FR24_aReplyLandsInItsThreadAfterTheNextSync() async throws {
        let gmail = FakeGmail()
        gmail.add("m1", thread: "t1", minutes: 0)
        let store = try Self.store()
        let engine = SyncEngine(client: gmail.client(), store: store)
        try await engine.sync()

        let result = try await Self.sender(gmail, store: store)
            .send(Self.mail(inReplyTo: "<m1@mail.example.com>"), threadID: "t1")
        guard case .sent(let sent) = result else { Issue.record("Expected Gmail receipt"); return }
        #expect(sent.threadID == "t1")
        try await engine.sync()

        #expect(try store.messageIDs(inThreads: ["t1"]) == ["t1": ["m1", sent.messageID]])
        let parsed = try ParsedEntity(try #require(gmail.received.first).raw)
        #expect(try parsed.header("In-Reply-To") == "<m1@mail.example.com>")
    }

    // MARK: The fake

    @Test func theFakeSenderRefusesAsTheLiveOneAndRecordsWhatItTakes() async throws {
        let sender = FakeMailSender()

        await #expect(throws: SendError.refusedAddress) { try await sender.send(Self.mail(from: Self.pending), threadID: nil) }
        sender.answer([.failure(.noConnection)])
        await #expect(throws: SendError.noConnection) { try await sender.send(Self.mail(), threadID: nil) }
        let result = try await sender.send(Self.mail(), threadID: "t1")
        guard case .sent(let sent) = result else { Issue.record("Expected Gmail receipt"); return }

        #expect(sent == SentMail(messageID: "sent-1", threadID: "t1", fromCheck: .matches))
        #expect(sender.sent == [FakeMailSender.Sent(mail: Self.mail(), threadID: "t1")])
    }
}
