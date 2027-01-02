import Foundation
import PillarStore
import Testing
@testable import PillarSync

@Suite(.timeLimit(.minutes(10)))
struct GmailClientTests {
    @Test func sendsTheTokenAndPagesThroughInboxThreads() async throws {
        let gmail = FakeGmail()
        for index in 1...3 { gmail.add("m\(index)", thread: "t\(index)", minutes: index) }
        gmail.add("m4", thread: "t4", minutes: 4, labels: ["SENT"])
        let client = gmail.client()

        let first = try await client.inboxThreads(pageToken: nil, maxResults: 2)
        #expect(first.nextPageToken != nil)
        let second = try await client.inboxThreads(pageToken: first.nextPageToken, maxResults: 2)
        #expect(first.threads?.map(\.id) == ["t1", "t2"])
        #expect(second.threads?.map(\.id) == ["t3"])
        #expect(second.nextPageToken == nil)

        let calls = gmail.calls
        #expect(calls.map(\.path) == ["threads", "threads"])
        #expect(calls.allSatisfy { $0.authorization == "Bearer test-token" && $0.query["labelIds"] == "INBOX" })
        #expect(calls[1].query["pageToken"] == first.nextPageToken)
    }

    /// FR-29 (decision 0070): the thread search is `threads.list` with `q` the text as typed and no label filter, so
    /// it finds archived mail, leaves out Trash and Spam as Gmail does by default, and pages like `inboxThreads`.
    @Test func searchThreadsSendsTheTextAsTypedWithNoLabelFilterAndPages() async throws {
        let gmail = FakeGmail()
        gmail.add("m1", thread: "t1", minutes: 1, subject: "Coast trip", labels: [Label.inboxID])
        gmail.add("m2", thread: "t2", minutes: 2, subject: "Coast trip plans", labels: [])
        gmail.add("m3", thread: "t3", minutes: 3, subject: "Coast trip receipt", labels: ["SENT"])
        gmail.add("m4", thread: "t4", minutes: 4, subject: "Coast trip, binned", labels: [Label.trashID])
        gmail.add("m5", thread: "t5", minutes: 5, subject: "Coast trip offer", labels: [Label.spamID])
        gmail.add("m6", thread: "t6", minutes: 6, subject: "Garden club", labels: [])
        let client = gmail.client()

        let first = try await client.searchThreads(query: "Coast  TRIP", pageToken: nil, maxResults: 2)
        let second = try await client.searchThreads(query: "Coast  TRIP", pageToken: first.nextPageToken, maxResults: 2)

        #expect(first.threads?.map(\.id) == ["t3", "t2"])
        #expect(second.threads?.map(\.id) == ["t1"])
        #expect(second.nextPageToken == nil)
        let calls = gmail.calls
        #expect(calls.map(\.path) == ["threads", "threads"])
        #expect(calls.allSatisfy {
            $0.query["q"] == "Coast  TRIP" && $0.query["labelIds"] == nil && $0.query["maxResults"] == "2"
                && $0.authorization == "Bearer test-token"
        })
        #expect(calls[0].query["pageToken"] == nil && calls[1].query["pageToken"] == first.nextPageToken)
    }

    @Test(arguments: [0, 1, 1_000, 1_001])
    func batchModifyPostsOneRequestPerThousandDistinctMessageIDs(count: Int) async throws {
        let gmail = FakeGmail()
        let ids = (0..<count).map { "m\($0)" }
        let duplicated = ids + Array(ids.prefix(1))

        try await gmail.client().batchModify(
            messageIDs: duplicated, addLabelIDs: ["Label_1"], removeLabelIDs: ["INBOX"])

        let expected = Array(ids.prefix(1_000))
        let remaining = Array(ids.dropFirst(1_000))
        let chunks = [expected, remaining].filter { !$0.isEmpty }
        let calls = gmail.calls
        #expect(calls.count == chunks.count)
        for (call, chunk) in zip(calls, chunks) {
            #expect(call.path == "messages/batchModify")
            #expect(call.method == "POST")
            #expect(call.authorization == "Bearer test-token")
            #expect(call.query.isEmpty)
            let data = try #require(call.body)
            let payload = try #require(try JSONSerialization.jsonObject(with: data) as? [String: [String]])
            #expect(payload == ["ids": chunk, "addLabelIds": ["Label_1"], "removeLabelIds": ["INBOX"]])
        }
    }

    @Test(arguments: [403, 429])
    func batchModifyReportsQuotaErrorsAfterRetrying(status: Int) async throws {
        let gmail = FakeGmail()
        let reason = "userRateLimitExceeded"
        gmail.refuse("messages/batchModify", status: status, times: 5, reason: reason)

        await #expect(throws: GmailError.http(status: status, reason: GmailErrorReason(reason: reason))) {
            try await gmail.client().batchModify(
                messageIDs: ["m1"], addLabelIDs: [], removeLabelIDs: ["INBOX"])
        }
        #expect(gmail.calls.map(\.path) == Array(repeating: "messages/batchModify", count: 5))
    }

    @Test func batchModifyStopsBeforeLaterBatchesOnPermanentFailure() async throws {
        let gmail = FakeGmail()
        gmail.fail("messages/batchModify", with: [403], reason: "insufficientPermissions")

        await #expect(throws: GmailError.http(status: 403, reason: .init(reason: "insufficientPermissions"))) {
            try await gmail.client().batchModify(
                messageIDs: (0...1_000).map { "m\($0)" }, addLabelIDs: ["INBOX"], removeLabelIDs: [])
        }
        #expect(gmail.calls.map(\.path) == ["messages/batchModify"])
    }

    /// A raw message the fake can parse, in base64url.
    static func raw(subject: String = "Lunch on Friday") -> String {
        let text = "From: Sam Tester <sam@example.com>\r\nTo: ada@example.com\r\nSubject: \(subject)\r\n"
            + "Message-ID: <draft-1@example.com>\r\n\r\nNoon works.\r\n"
        return Data(text.utf8).base64URLEncoded
    }

    /// FR-24: `messages.send` is a POST of `{"raw": ..., "threadId": ...}` that returns the sent message's id and
    /// thread.
    @Test func sendPostsTheRawMessageAndReturnsItsIDs() async throws {
        let gmail = FakeGmail()
        gmail.add("m1", thread: "t1", minutes: 0)

        let sent = try await gmail.client().send(raw: Self.raw(), threadID: "t1")

        #expect(sent.id == "sent-1" && sent.threadId == "t1")
        let call = try #require(gmail.calls.first)
        #expect(call.path == "messages/send" && call.method == "POST" && call.authorization == "Bearer test-token")
        let callBody = try #require(call.body)
        let body = try #require(try JSONSerialization.jsonObject(with: callBody) as? [String: String])
        #expect(body == ["raw": Self.raw(), "threadId": "t1"])

        _ = try await gmail.client().send(raw: Self.raw(), threadID: nil)
        let secondBody = try #require(gmail.calls.last?.body)
        let second = try #require(try JSONSerialization.jsonObject(with: secondBody) as? [String: String])
        #expect(second == ["raw": Self.raw()])
        #expect(gmail.received.count == 2)
    }

    /// A 5xx on a send leaves unknown whether Gmail took the mail, so the client doesn't send again by itself.
    @Test func aSendIsNotRetriedAfterAServerError() async throws {
        let gmail = FakeGmail()
        gmail.fail("messages/send", with: [503])

        await #expect(throws: GmailError.http(status: 503)) { try await gmail.client().send(raw: Self.raw(), threadID: nil) }
        #expect(gmail.calls.count == 1)
    }

    @Test(arguments: [429, 403])
    func aRateLimitedSendReturnsWithoutASecondPost(status: Int) async throws {
        let gmail = FakeGmail()
        gmail.fail("messages/send", with: [status], retryAfter: "45", reason: "userRateLimitExceeded")

        await #expect(throws: GmailClient.SendRateLimit(retryAfter: .seconds(45))) {
            try await gmail.client().send(raw: Self.raw(), threadID: nil)
        }
        #expect(gmail.calls.map(\.path) == ["messages/send"])
        #expect(gmail.received.isEmpty)
    }

    @Test func findsAMessageByItsMessageID() async throws {
        let gmail = FakeGmail()
        gmail.add("m1", thread: "t1", minutes: 0)
        gmail.add("m2", thread: "t2", minutes: 1)
        let client = gmail.client()

        let found = try await client.messages(matching: "rfc822msgid:m2@mail.example.com")
        #expect(found.map(\.id) == ["m2"] && found.first?.threadId == "t2")
        #expect(try await client.messages(matching: "rfc822msgid:nothing@example.com").isEmpty)
        #expect(gmail.calls.first?.query["q"] == "rfc822msgid:m2@mail.example.com")
    }

    /// FR-24, FR-27: `messages.attachments.get` returns the part's bytes, decoded from base64url.
    @Test func fetchesAnAttachmentsBytes() async throws {
        let gmail = FakeGmail()
        let bytes = Data((0..<300).map { UInt8($0 % 256) })
        gmail.add("m1", thread: "t1", minutes: 0, attachments: [
            FakeGmail.Attachment(partID: "1", mimeType: "application/pdf", filename: "plan.pdf", bytes: bytes),
        ])

        #expect(try await gmail.client().attachment(messageID: "m1", attachmentID: "att-1") == bytes)
        #expect(gmail.calls.map(\.path) == ["messages/m1/attachments/att-1"])
        #expect(gmail.calls[0].authorization == "Bearer test-token")
    }

    @Test func anAttachmentThatIsGoneIsNotFound() async throws {
        let gmail = FakeGmail()
        gmail.add("m1", thread: "t1", minutes: 0)
        let client = gmail.client()

        await #expect(throws: GmailError.notFound) { try await client.attachment(messageID: "m1", attachmentID: "att-9") }
        await #expect(throws: GmailError.notFound) { try await client.attachment(messageID: "gone", attachmentID: "att-1") }
        #expect(gmail.calls.count == 2)
    }

    @Test func retriesAnAttachmentFetchLikeTheOtherCalls() async throws {
        let gmail = FakeGmail()
        gmail.add("m1", thread: "t1", minutes: 0, attachments: [
            FakeGmail.Attachment(partID: "1", mimeType: "image/png", bytes: Data([1, 2, 3])),
        ])
        gmail.fail("messages/m1/attachments/att-1", with: [503, 429], retryAfter: "2")
        let sleeps = SleepRecorder()

        #expect(try await gmail.client(sleep: sleeps.sleep).attachment(messageID: "m1", attachmentID: "att-1") == Data([1, 2, 3]))
        #expect(gmail.calls.count == 3)
        #expect(sleeps.delays == [.seconds(2), .seconds(2)])

        gmail.fail("messages/m1/attachments/att-1", with: [401])
        await #expect(throws: GmailError.needsSignIn) {
            try await gmail.client().attachment(messageID: "m1", attachmentID: "att-1")
        }
    }

    @Test func retries429And5xxWithBackoffThenSucceeds() async throws {
        let gmail = FakeGmail()
        gmail.add("m1", thread: "t1", minutes: 0)
        gmail.fail("messages/m1", with: [429, 500, 503])
        let sleeps = SleepRecorder()

        let message = try await gmail.client(sleep: sleeps.sleep).message(id: "m1")
        #expect(message.id == "m1")
        #expect(gmail.calls.map(\.path) == Array(repeating: "messages/m1", count: 4))
        #expect(sleeps.delays == [.seconds(1), .seconds(2), .seconds(4)])
    }

    @Test func waitsForRetryAfterAndGivesUpAfterTheLastAttempt() async throws {
        let gmail = FakeGmail()
        gmail.fail("profile", with: [429, 429, 429], retryAfter: "7")
        let sleeps = SleepRecorder()
        let client = GmailClient(
            tokens: FixedToken(), baseURL: gmail.baseURL, session: gmail.session,
            retry: .init(maxAttempts: 3, maxDelay: .seconds(5), sleep: sleeps.sleep))

        await #expect(throws: GmailError.http(status: 429)) { try await client.profile() }
        #expect(gmail.calls.count == 3)
        // Retry-After wins over the backoff, capped at maxDelay.
        #expect(sleeps.delays == [.seconds(5), .seconds(5)])
    }

    @Test func retriesRateLimit403sButNotOther403s() async throws {
        let gmail = FakeGmail()
        gmail.fail("profile", with: [403], reason: "userRateLimitExceeded")
        gmail.fail("profile", with: [403], reason: "rateLimitExceeded")
        let sleeps = SleepRecorder()
        let client = gmail.client(sleep: sleeps.sleep)

        _ = try await client.profile()
        #expect(gmail.calls.count == 3)
        #expect(sleeps.delays == [.seconds(1), .seconds(2)])

        gmail.clearCalls()
        gmail.fail("labels", with: [403], reason: "insufficientPermissions")
        await #expect(throws: GmailError.http(status: 403, reason: GmailErrorReason(reason: "insufficientPermissions"))) {
            try await client.labels()
        }
        #expect(gmail.calls.count == 1)
    }

    /// The error a call to `profile` ends in.
    private func refusal(_ gmail: FakeGmail) async -> GmailError? {
        do {
            _ = try await gmail.client().profile()
            return nil
        } catch {
            return error as? GmailError
        }
    }

    /// PILLAR-97 criterion 1: each reason Gmail gives for a 403 on the app's own token is kept as its status and
    /// machine codes, and sorted by what it means. Gmail's message text and the details' metadata (which name the
    /// Cloud project) are not kept anywhere in the error.
    @Test func keepsEachRefusalsStatusAndReasonCodesOnly() async throws {
        struct Case {
            var reason: String
            var detail: String?
            var kind: GmailErrorReason.Kind
        }
        let cases = [
            Case(reason: "accessNotConfigured", detail: "SERVICE_DISABLED", kind: .apiDisabled),
            Case(reason: "insufficientPermissions", detail: "ACCESS_TOKEN_SCOPE_INSUFFICIENT", kind: .missingScope),
            Case(reason: "domainPolicy", detail: nil, kind: .other),
            Case(reason: "forbidden", detail: "IAM_PERMISSION_DENIED", kind: .other),
        ]
        for item in cases {
            let gmail = FakeGmail()
            gmail.refuse("profile", reason: item.reason, errorStatus: "PERMISSION_DENIED", details: item.detail.map { [$0] } ?? [])
            let error = try #require(await refusal(gmail))
            let expected = GmailErrorReason(
                reason: item.reason, status: "PERMISSION_DENIED", details: item.detail.map { [$0] } ?? [])
            #expect(error == .http(status: 403, reason: expected))
            #expect(expected.kind == item.kind, "\(item.reason)")
            #expect(gmail.calls.count == 1, "a \(item.reason) refusal isn't retried")
            let described = String(describing: error) + String(reflecting: error)
            #expect(!described.contains("Made-up") && !described.contains("projects/"), "\(described)")
        }
    }

    @Test func aRateLimitThatOutlastsTheRetriesKeepsItsReason() async throws {
        let gmail = FakeGmail()
        gmail.refuse("profile", times: 5, reason: "userRateLimitExceeded", errorStatus: "PERMISSION_DENIED")
        let error = try #require(await refusal(gmail))
        #expect(gmail.calls.count == 5)
        #expect(error == .http(status: 403, reason: GmailErrorReason(reason: "userRateLimitExceeded", status: "PERMISSION_DENIED")))
        guard case .http(_, let reason?) = error else { return }
        #expect(reason.kind == .rateLimited)
    }

    /// How long Gmail asks to be left alone reaches the caller whole, though the client's own retries wait no longer than
    /// `maxDelay`.
    @Test func aRateLimitKeepsItsRetryAfter() async throws {
        let gmail = FakeGmail()
        gmail.fail("profile", with: [429, 429, 429, 429, 429], retryAfter: "600", reason: "rateLimitExceeded")
        guard case .http(429, let reason?) = await refusal(gmail) else {
            Issue.record("Not a 429 with a reason")
            return
        }
        #expect(reason.kind == .rateLimited && reason.retryAfter == .seconds(600))
    }

    @Test func readsTheOlderAndTheNewerFormOnTheirOwn() async throws {
        let older = FakeGmail()
        older.refuse("profile", reason: "accessNotConfigured")
        #expect(await refusal(older) == .http(status: 403, reason: GmailErrorReason(reason: "accessNotConfigured")))

        let newer = FakeGmail()
        newer.refuse("profile", errorStatus: "PERMISSION_DENIED", details: ["ACCESS_TOKEN_SCOPE_INSUFFICIENT"])
        let error = await refusal(newer)
        #expect(error == .http(status: 403, reason: GmailErrorReason(
            status: "PERMISSION_DENIED", details: ["ACCESS_TOKEN_SCOPE_INSUFFICIENT"])))
        guard case .http(_, let reason?)? = error else { return }
        #expect(reason.kind == .missingScope)
        #expect(reason.description == "PERMISSION_DENIED, ACCESS_TOKEN_SCOPE_INSUFFICIENT")
    }

    /// A field of the wrong type loses only itself: the well-formed codes beside it are kept.
    @Test func aWronglyTypedFieldLosesOnlyItself() {
        let numberReason = #"""
            {"error":{"status":"PERMISSION_DENIED","errors":[{"reason":"accessNotConfigured"}],
            "details":[{"reason":7},{"reason":"SERVICE_DISABLED"}]}}
            """#
        #expect(GmailErrorReason.parse(Data(numberReason.utf8)) == GmailErrorReason(
            reason: "accessNotConfigured", status: "PERMISSION_DENIED", details: ["SERVICE_DISABLED"]))

        let oddShapes = #"""
            {"error":{"status":5,"errors":"not a list","details":[3,{"reason":{}},{"reason":"SERVICE_DISABLED"}]}}
            """#
        let reason = GmailErrorReason.parse(Data(oddShapes.utf8))
        #expect(reason == GmailErrorReason(details: ["SERVICE_DISABLED"]))
        #expect(reason?.kind == .apiDisabled)

        #expect(GmailErrorReason.parse(Data(#"{"error":"not an object"}"#.utf8)) == nil)
    }

    @Test func aBodyWithNoCodeKeepsOnlyTheStatus() async throws {
        let bare = FakeGmail()
        bare.fail("profile", with: [403])
        #expect(await refusal(bare) == .http(status: 403))
        // Free text where a code belongs is dropped, not kept.
        let text = FakeGmail()
        text.refuse("profile", reason: "Mail for ada@example.com is blocked", errorStatus: "PERMISSION_DENIED")
        #expect(await refusal(text) == .http(status: 403, reason: GmailErrorReason(status: "PERMISSION_DENIED")))
        #expect(GmailErrorReason.parse(Data("<html>403</html>".utf8)) == nil)
        #expect(GmailErrorReason(reason: String(repeating: "a", count: 65)).codes.isEmpty)
    }

    @Test func surfaces401AsNeedsSignInWithoutRetrying() async throws {
        let gmail = FakeGmail()
        gmail.fail("profile", with: [401])
        await #expect(throws: GmailError.needsSignIn) { try await gmail.client().profile() }
        #expect(gmail.calls.count == 1)
    }

    @Test func tokenProviderErrorsReachTheCaller() async throws {
        let gmail = FakeGmail()
        await #expect(throws: GmailError.needsSignIn) {
            try await gmail.client(tokens: FailingToken(error: .needsSignIn)).profile()
        }
        await #expect(throws: AccessTokenError.refreshUnavailable) {
            try await gmail.client(tokens: FailingToken(error: .refreshUnavailable)).profile()
        }
        #expect(gmail.calls.isEmpty)
    }

    @Test func surfaces404AsNotFound() async throws {
        let gmail = FakeGmail()
        await #expect(throws: GmailError.notFound) { try await gmail.client().message(id: "gone") }
        await #expect(throws: GmailError.notFound) { try await gmail.client().thread(id: "gone") }
    }

    @Test func readsProfileLabelsAndHistory() async throws {
        let gmail = FakeGmail()
        let client = gmail.client()
        let start = String(try await client.profile().historyId)
        gmail.add("m1", thread: "t1", minutes: 0)
        gmail.archive(thread: "t1")

        let labels = try await client.labels().map(\.storeLabel)
        #expect(labels.contains(Label(id: "Label_1", name: "Receipts", kind: .user)))
        #expect(labels.contains(Label(id: "INBOX", name: "INBOX", kind: .system)))

        let history = try await client.history(startHistoryID: start, pageToken: nil, maxResults: 10)
        #expect(history.history?.count == 2)
        #expect(history.history?.first?.messagesAdded?.first?.message.id == "m1")
        #expect(history.history?.last?.labelsRemoved?.first?.labelIds == [Label.inboxID])
        #expect(history.historyId == String(gmail.historyID))
    }
}

@Suite
struct MessageDecodingTests {
    private func decode(_ json: String) throws -> GmailMessage {
        try JSONDecoder().decode(GmailMessage.self, from: Data(json.utf8))
    }

    @Test func decodesHeadersAddressesAndDate() throws {
        let message = try decode("""
            {"id": "m1", "threadId": "t1", "labelIds": ["INBOX", "UNREAD"], "snippet": "See you there",
             "internalDate": "1790000060000",
             "payload": {"partId": "", "mimeType": "text/plain", "filename": "",
               "headers": [
                 {"name": "from", "value": "\\"Fernsby, Ada\\" <ada@example.com>"},
                 {"name": "To", "value": "Sam Tester <sam@example.com>, bruno@example.com"},
                 {"name": "Cc", "value": "\\"Quill \\\\\\"BQ\\\\\\" Bruno\\" <bruno@example.com>"},
                 {"name": "Subject", "value": "Lunch on Friday"},
                 {"name": "Message-ID", "value": "<m1@mail.example.com>"},
                 {"name": "In-Reply-To", "value": "<m0@mail.example.com>"}
               ],
               "body": {"size": 5, "data": "SGVsbG8"}}}
            """).storeMessage

        #expect(message.id == "m1")
        #expect(message.threadID == "t1")
        #expect(message.labelIDs == [Label.inboxID, Label.unreadID])
        #expect(message.internalDate == Date(timeIntervalSince1970: 1_790_000_060))
        #expect(message.snippet == "See you there")
        #expect(message.headers.from == EmailAddress(name: "Fernsby, Ada", address: "ada@example.com"))
        #expect(message.headers.to == [
            EmailAddress(name: "Sam Tester", address: "sam@example.com"),
            EmailAddress(address: "bruno@example.com"),
        ])
        #expect(message.headers.cc == [EmailAddress(name: "Quill \"BQ\" Bruno", address: "bruno@example.com")])
        #expect(message.headers.subject == "Lunch on Friday")
        #expect(message.headers.rfc822MessageID == "<m1@mail.example.com>")
        #expect(message.headers.inReplyTo == "<m0@mail.example.com>")
        #expect(message.headers.references == nil)
    }

    @Test func keepsTextAndHTMLPartsAndAttachmentMetadata() throws {
        // "Café ✓" in UTF-8 is base64url "Q2Fmw6kg4pyT"; "Caf\u{E9}" in Latin-1 is "Q2Fm6Q".
        let message = try decode("""
            {"id": "m1", "threadId": "t1",
             "payload": {"partId": "", "mimeType": "multipart/mixed", "body": {"size": 0}, "parts": [
               {"partId": "0", "mimeType": "multipart/alternative", "body": {"size": 0}, "parts": [
                 {"partId": "0.0", "mimeType": "text/plain", "filename": "",
                  "headers": [{"name": "Content-Type", "value": "text/plain; charset=\\"UTF-8\\""}],
                  "body": {"size": 8, "data": "Q2Fmw6kg4pyT"}},
                 {"partId": "0.1", "mimeType": "TEXT/HTML",
                  "headers": [{"name": "Content-Type", "value": "text/html; charset=ISO-8859-1"}],
                  "body": {"size": 4, "data": "Q2Fm6Q"}}
               ]},
               {"partId": "1", "mimeType": "application/pdf", "filename": "menu.pdf",
                "body": {"size": 2048, "attachmentId": "att-1"}}
             ]}}
            """)

        #expect(message.bodyParts == [
            MessagePart(partID: "0.0", mimeType: "text/plain", text: "Café ✓", size: 8),
            MessagePart(partID: "0.1", mimeType: "text/html", text: "Café", size: 4),
            MessagePart(partID: "1", mimeType: "application/pdf", filename: "menu.pdf", attachmentID: "att-1", size: 2048),
        ])
        // A message with no payload, or no From, still decodes.
        let bare = try decode(#"{"id": "m2", "threadId": "t2"}"#)
        #expect(bare.bodyParts.isEmpty)
        #expect(bare.storeMessage.headers.from == EmailAddress(address: ""))
    }

    @Test func decodesBase64URLWithAndWithoutPadding() {
        #expect(Data(base64URLEncoded: "_-8") == Data([0xFF, 0xEF]))
        #expect(Data(base64URLEncoded: "_-8=") == Data([0xFF, 0xEF]))
        #expect(Data(base64URLEncoded: "SGVsbG8") == Data("Hello".utf8))
    }

    // FR-21: the data under the From picker.
    @Test func sendAsReadsEachEntrysAddressNameAndStatuses() async throws {
        let gmail = FakeGmail()
        let entries = try await gmail.client().sendAs()

        #expect(entries.map(\.sendAsEmail) == ["sam@example.com", "sam.alias@example.com", "sam.pending@example.com"])
        #expect(entries.map(\.displayName) == ["Sam Tester", "Sam at Work", "Sam Pending"])
        #expect(entries.map { $0.isPrimary ?? false } == [true, false, false])
        #expect(entries.map { $0.isDefault ?? false } == [true, false, false])
        #expect(entries.map(\.verificationStatus) == [nil, "accepted", "pending"])
        let call = try #require(gmail.settingsCalls.first)
        #expect(gmail.settingsCalls.count == 1 && call.path == "settings/sendAs")
        #expect(call.authorization == "Bearer test-token")
    }

    @Test func sendAsOfAnAccountWithNoEntriesIsEmpty() async throws {
        let gmail = FakeGmail()
        gmail.setSendAs([])
        #expect(try await gmail.client().sendAs().isEmpty)
    }
}
