import Foundation
import GRDB
import Testing
@testable import PillarStore

/// Each message's DMARC verdict and the list of company domains opened (decision 0099).
@Suite(.timeLimit(.minutes(10)))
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

    /// The verdicts the inbox owes, newest first and by id within one date, a page at a time, and without a trashed
    /// message, an archived thread's or one that was read.
    @Test func theInboxesOwedVerdictsComeInPagesNewestFirst() async throws {
        try await atStorePriority {
            let store = try MailStore.inMemory()
            try store.apply(SyncBatch(messages: [
                Fixtures.message("a", thread: "t1", minutes: 1, labels: [Label.inboxID]),
                Fixtures.message("b", thread: "t2", minutes: 2, labels: [Label.inboxID]),
                Fixtures.message("c", thread: "t2", minutes: 2, labels: []),
                Fixtures.message("read", thread: "t2", minutes: 3, labels: [Label.inboxID]),
                Fixtures.message("trashed", thread: "t2", minutes: 4, labels: [Label.trashID]),
                Fixtures.message("archived", thread: "t3", minutes: 5, labels: []),
            ]))
            let writer = try #require(store.reader as? any DatabaseWriter)
            try await writer.write { try $0.execute(sql: "UPDATE message SET dmarcVerdict = NULL WHERE id <> 'read'") }

            let first = try await store.inboxMessagesWithoutVerdict(after: nil, limit: 2)
            #expect(first.map(\.id) == ["c", "b"])
            #expect(first.map(\.from.address) == ["ada@example.com", "ada@example.com"])
            #expect(try await store.inboxMessagesWithoutVerdict(after: first.last, limit: 2).map(\.id) == ["a"])

            try store.storeVerdicts(["a": .pass, "b": .notPass, "read": .notPass, "gone": .pass])
            #expect(try await store.inboxMessagesWithoutVerdict(after: nil, limit: 9).map(\.id) == ["c"])
            let read = try await store.reader.read { try MailStore.fetchThreadMessages("t2", $0) }
            #expect(read.first { $0.id == "read" }?.dmarcVerdict == .unknown, "A verdict that was read is kept")
        }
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

    /// Every open tells the caller which domains count, recorded before or not.
    @Test func anOpenNamesItsDomainsEachTime() throws {
        let store = try MailStore.inMemory()
        try store.apply(SyncBatch(messages: [message("m1"), message("failed", verdict: .notPass)]))
        for _ in 0..<2 {
            let domains = try store.recordOpenedDomains(messageIDs: ["m1", "failed"], at: Fixtures.start) { _ in false }
            #expect(domains == ["gazette.example.com"])
        }
    }

    // MARK: The icon's request (decision 0106)

    @Test func aDomainIsClaimedOnceADayUntilItAnswers() throws {
        let store = try MailStore.inMemory()
        let domain = "gazette.example.com", start = Fixtures.start, day: TimeInterval = 24 * 60 * 60
        #expect(try !store.claimIconRequest(domain: domain, at: start), "Never opened")
        try store.apply(SyncBatch(messages: [message("m1")]))
        try store.recordOpenedDomains(messageIDs: ["m1"], at: start) { _ in false }

        #expect(try store.claimIconRequest(domain: domain, at: start))
        #expect(try !store.claimIconRequest(domain: domain, at: start))
        #expect(try !store.claimIconRequest(domain: domain, at: start + day - 1))
        #expect(try store.claimIconRequest(domain: domain, at: start + day))

        // An answer to the first claim is late: the second is the one under way.
        try store.recordIconResult(.noIcon, domain: domain, claimedAt: start)
        #expect(try store.claimIconRequest(domain: domain, at: start + 2 * day))
        try store.recordIconResult(.noIcon, domain: domain, claimedAt: start + 2 * day)
        #expect(try !store.claimIconRequest(domain: domain, at: start + 1_000 * day))
    }

    /// An answer that comes after sign-out isn't kept, though the next account has opened mail from the domain.
    @Test func anAnswerToAnErasedClaimIsNotKept() throws {
        let store = try MailStore.inMemory()
        let domain = "gazette.example.com"
        func open() throws {
            try store.apply(SyncBatch(messages: [message("m1")]))
            try store.recordOpenedDomains(messageIDs: ["m1"], at: Fixtures.start) { _ in false }
        }
        try open()
        #expect(try store.claimIconRequest(domain: domain, at: Fixtures.start))
        try store.eraseAll()
        #expect(try !store.claimIconRequest(domain: domain, at: Fixtures.start))
        try open()
        try store.recordIconResult(.icon, domain: domain, claimedAt: Fixtures.start)
        #expect(try store.claimIconRequest(domain: domain, at: Fixtures.start))
    }

    /// The store that stands in for one that couldn't be opened forgets at the next launch, so nothing is asked from it.
    @Test func theFallbackStoreClaimsNothing() throws {
        let store = try MailStore.inMemory(isUnavailableFallback: true)
        try store.apply(SyncBatch(messages: [message("m1")]))
        try store.recordOpenedDomains(messageIDs: ["m1"], at: Fixtures.start) { _ in false }
        #expect(try !store.claimIconRequest(domain: "gazette.example.com", at: Fixtures.start))
        #expect(try store.claimLogo(
            mainDomain: "example.com", forMailFrom: "gazette.example.com", at: Fixtures.start) == .refused)
    }

    /// A domain opened before the app fetched icons is asked at the next open of its mail, whichever of the two versions
    /// before that wrote the store.
    @Test(arguments: [Schema.senderDomains, Schema.recipientRanking])
    func aDomainRecordedBeforeTheMigrationCanBeClaimed(newest: String) throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "Before.sqlite")
        do {
            let queue = try DatabaseQueue(path: url.path(percentEncoded: false))
            try Schema.migrator.migrate(queue, upTo: newest)
            try queue.write { db in
                try db.execute(sql: "INSERT INTO openedDomain (domain, openedAt) VALUES ('shop.example.com', 5)")
            }
            try queue.close()
        }
        let store = try MailStore(url: url)
        #expect(try opened(store) == ["shop.example.com": 5])
        #expect(try store.claimIconRequest(domain: "shop.example.com", at: Fixtures.start))
    }

    // MARK: Verified mail in the inbox (decision 0157)

    /// Newest thread first, each domain once with its newest message, and only mail that passed, from others, in the
    /// inbox. `InboxLookupTests` has each sender that doesn't count.
    @Test func theInboxesVerifiedSendersComeNewestFirst() async throws {
        try await atStorePriority {
            let store = try MailStore.inMemory()
            func add(_ id: String, _ minutes: Double, _ address: String, _ verdict: DMARCVerdict = .pass, thread: String? = nil,
                     labels: Set<String> = [Label.inboxID]) throws {
                var message = Fixtures.message(
                    id, thread: thread ?? id, minutes: minutes, from: EmailAddress(address: address), labels: labels)
                message.dmarcVerdict = verdict
                try store.apply(SyncBatch(messages: [message]))
            }
            try add("m1", 1, "a@one.example")
            try add("m2", 3, "b@Two.example")
            try add("m3", 2, "c@three.example")
            try add("m4", 4, "d@one.example")
            try add("m5", 5, "e@failed.example", .notPass)
            try add("m6", 6, "f@archived.example", labels: [])
            try add("m7", 0, "g@four.example", thread: "answered")
            try add("m8", 7, Fixtures.me.address, thread: "answered", labels: [Label.sentID])
            #expect(try await store.verifiedInboxSenders().isEmpty, "The account's own addresses aren't known yet")

            try store.replaceSendAs([SendAsAddress(address: Fixtures.me.address, isPrimary: true, isDefault: true)])
            #expect(try await store.verifiedInboxSenders() == [
                VerifiedInboxSender(messageID: "m7", domain: "four.example"),
                VerifiedInboxSender(messageID: "m4", domain: "one.example"),
                VerifiedInboxSender(messageID: "m2", domain: "two.example"),
                VerifiedInboxSender(messageID: "m3", domain: "three.example"),
            ])
        }
    }

    /// The query runs after every sync: it reads the inbox by its index and each thread's messages by theirs.
    @Test func theSendersQueryScansNeitherThreadsNorMessages() throws {
        let store = try MailStore.inMemory()
        let plan = try store.reader.read { db in
            try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN " + InboxThread.inboxSendersSQL, arguments: ["pass"])
                .map { $0["detail"] as String }
        }
        #expect(plan.contains { $0.contains("SEARCH thread USING") && $0.contains("(isInInbox=?)") }, "plan: \(plan)")
        #expect(plan.contains { $0.contains("SEARCH shown USING INDEX") && $0.hasSuffix("(threadId=?)") }, "plan: \(plan)")
        #expect(!plan.contains { $0.contains("SCAN") && $0 != "SCAN sendAs" && $0 != "SCAN avatar" }, "plan: \(plan)")
    }

    /// The check of one message runs before each request: it reads that message's thread only.
    @Test func theCheckOfOneSenderScansNeitherThreadsNorMessages() throws {
        let store = try MailStore.inMemory()
        let plan = try store.reader.read { db in
            try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN " + InboxThread.inboxSenderSQL, arguments: ["m1", "pass"])
                .map { $0["detail"] as String }
        }
        #expect(plan.contains { $0.contains("SEARCH shown USING INDEX") && $0.hasSuffix("(threadId=?)") }, "plan: \(plan)")
        #expect(!plan.contains { $0.contains("SCAN") && !$0.hasPrefix("SCAN sendAs") }, "plan: \(plan)")
    }

    /// A main domain that doesn't answer is looked up for inbox mail once a day and three times, and then once in 30 days.
    /// Sign-out forgets the count.
    @Test func aMainDomainIsLookedUpThreeTimesForTheInbox() async throws {
        try await atStorePriority { [self] in
            let store = try MailStore.inMemory(), host = "example.com"
            let start = Fixtures.start, day: TimeInterval = 24 * 60 * 60
            func claim(_ date: Date, _ id: String = "m1") throws -> Bool {
                try store.claimInboxLookup(host, forInboxMessage: id, forLogos: true, at: date) != nil
            }
            func waits(_ date: Date) async throws -> Bool {
                try await store.unsettledMainDomains([host], forLogos: true, at: date).isEmpty
            }
            try store.apply(SyncBatch(messages: [message("m1")]))
            #expect(try !claim(start), "The account's own addresses aren't known yet")
            try store.replaceSendAs([SendAsAddress(address: Fixtures.me.address, isPrimary: true, isDefault: true)])
            #expect(try !claim(start, "other"), "No such mail")
            #expect(try await !waits(start))
            #expect(try claim(start))
            #expect(try !claim(start + day - 1))
            #expect(try await waits(start + day - 1))
            #expect(try await !waits(start + day))
            #expect(try claim(start + day))
            #expect(try claim(start + 2 * day))
            #expect(try !claim(start + 3 * day))
            #expect(try !claim(start + 32 * day - 1))
            #expect(try await waits(start + 32 * day - 1))
            #expect(try await !waits(start + 32 * day))
            #expect(try claim(start + 32 * day))
            #expect(try !claim(start + 33 * day))
            #expect(try !claim(start + 62 * day - 1))
            #expect(try claim(start + 62 * day))

            try store.eraseAll()
            try store.apply(SyncBatch(messages: [message("m1")]))
            try store.replaceSendAs([SendAsAddress(address: Fixtures.me.address, isPrimary: true, isDefault: true)])
            #expect(try claim(start))
        }
    }

    /// Mail opened from the company, at its main domain or below it, lets a lookup go on once the message that led to it is
    /// archived. Mail from a domain whose name only ends the same doesn't.
    @Test(arguments: [
        ("news@example.com", true), ("news@a.mail.example.com", true), ("news@notexample.com", false),
    ])
    func anOpenLetsALookupGoOn(sender: String, goesOn: Bool) throws {
        let store = try MailStore.inMemory()
        try store.replaceSendAs([SendAsAddress(address: Fixtures.me.address, isPrimary: true, isDefault: true)])
        try store.apply(SyncBatch(messages: [message("m1")]))
        #expect(try store.mayGoOnAsking("example.com", forInboxMessage: "m1"))
        try store.apply(SyncBatch(messages: [message("m1", labels: [])]))
        #expect(try !store.mayGoOnAsking("example.com", forInboxMessage: "m1"))
        var other = Fixtures.message("m2", thread: "t2", minutes: 1, from: EmailAddress(address: sender))
        other.dmarcVerdict = .pass
        try store.apply(SyncBatch(messages: [other]))
        try store.recordOpenedDomains(messageIDs: ["m2"], at: Fixtures.start) { _ in false }
        #expect(try store.mayGoOnAsking("example.com", forInboxMessage: "m1") == goesOn)
    }

    /// Inbox mail claims its main domain with nothing opened, once a day until it answers. Mail that didn't pass, was
    /// archived or went with a sign-out claims nothing.
    @Test func onlyVerifiedInboxMailClaimsItsMainDomain() throws {
        let store = try MailStore.inMemory(), host = "example.com"
        let start = Fixtures.start, day: TimeInterval = 24 * 60 * 60
        func claims(_ id: String, _ date: Date) throws -> [String] {
            ["\(try store.claimIconHost(host, forInboxMessage: id, at: date, askingAgainUpTo: .distantPast))",
             "\(try store.claimLogo(mainDomain: host, forInboxMessage: id, at: date, askingAgainUpTo: .distantPast))"]
        }
        try store.replaceSendAs([SendAsAddress(address: Fixtures.me.address, isPrimary: true, isDefault: true)])
        let refused = ["refused", "refused"], claimed = ["claimed", "claimed"]
        #expect(try claims("m1", start) == refused, "No such mail")
        try store.apply(SyncBatch(messages: [message("m1", verdict: .notPass)]))
        #expect(try claims("m1", start) == refused, "It failed")
        try store.apply(SyncBatch(messages: [message("m1", labels: [])]))
        #expect(try claims("m1", start) == refused, "It is archived")

        try store.apply(SyncBatch(messages: [message("m1")]))
        #expect(try claims("m1", start) == claimed)
        #expect(try claims("m1", start + day - 1) == refused, "Within a day")
        #expect(try claims("m1", start + day) == claimed)
        try store.recordIconAnswer(.noIcon, host: host, claimedAt: start + day)
        try store.recordLogoAnswer(hasLogo: false, mainDomain: host, claimedAt: start + day)
        #expect(try claims("m1", start + 9 * day) == ["answered(PillarStore.DomainIconResult.noIcon)", "answered(hasLogo: false)"])
        #expect(try opened(store).isEmpty)

        try store.eraseAll()
        #expect(try claims("m1", start + 9 * day) == refused, "Signed out")
    }

    @Test func theFallbackStoreClaimsNothingForTheInbox() async throws {
        try await atStorePriority { [self] in
            let store = try MailStore.inMemory(isUnavailableFallback: true)
            try store.apply(SyncBatch(messages: [message("m1")]))
            try store.replaceSendAs([SendAsAddress(address: Fixtures.me.address, isPrimary: true, isDefault: true)])
            #expect(try store.claimInboxLookup("example.com", forInboxMessage: "m1", forLogos: true, at: Fixtures.start) == nil)
            #expect(try store.claimIconHost(
                "example.com", forInboxMessage: "m1", at: Fixtures.start, askingAgainUpTo: .distantPast) == .refused)
            #expect(try store.claimLogo(
                mainDomain: "example.com", forInboxMessage: "m1", at: Fixtures.start, askingAgainUpTo: .distantPast) == .refused)
            #expect(try store.claimHomePage(
                of: "example.com", forInboxMessage: "m1", at: Fixtures.start, askingAgainUpTo: .distantPast) == .refused)
            #expect(try await store.unsettledMainDomains(["example.com"], forLogos: true, at: Fixtures.start).isEmpty)
        }
    }

    /// Which main domains are still to ask, by what each gave for its icon and its logo.
    @Test func aMainDomainIsSettledByALogoOrEveryAnswer() async throws {
        try await atStorePriority { [self] in
            let store = try MailStore.inMemory(), start = Fixtures.start, day: TimeInterval = 24 * 60 * 60
            try store.replaceSendAs([SendAsAddress(address: Fixtures.me.address, isPrimary: true, isDefault: true)])
            try store.apply(SyncBatch(messages: [message("m1")]))
            func ask(_ host: String, icon: DomainIconResult?) throws {
                #expect(try store.claimIconHost(
                    host, forInboxMessage: "m1", at: start, askingAgainUpTo: .distantPast) == .claimed)
                if let icon { try store.recordIconAnswer(icon, host: host, claimedAt: start) }
            }
            func ask(_ host: String, hasLogo: Bool?) throws {
                #expect(try store.claimLogo(
                    mainDomain: host, forInboxMessage: "m1", at: start, askingAgainUpTo: .distantPast) == .claimed)
                if let hasLogo { try store.recordLogoAnswer(hasLogo: hasLogo, mainDomain: host, claimedAt: start) }
            }
            try ask("icon", icon: .icon)
            try ask("none", icon: .noIcon)
            try ask("missing", icon: .notFound)
            try ask("silent", icon: nil)
            try ask("logo", hasLogo: true)
            try ask("both", hasLogo: false)
            try ask("both", icon: .noIcon)
            try ask("nologo", hasLogo: false)
            try ask("logosilent", hasLogo: nil)
            try ask("logosilent", icon: .icon)
            let all = ["new", "icon", "none", "missing", "silent", "logo", "both", "nologo", "logosilent"]
            func unsettled(logos: Bool, _ date: Date) async throws -> [String] {
                try await store.unsettledMainDomains(all, forLogos: logos, at: date)
            }
            // The app looks for icons alone, then for logos too.
            #expect(try await unsettled(logos: false, start + day - 1) == ["new", "none", "both", "nologo"])
            #expect(try await unsettled(logos: false, start + day) == ["new", "none", "missing", "silent", "both", "nologo"])
            #expect(try await unsettled(logos: true, start + day - 1)
                == ["new", "icon", "none", "missing", "silent", "both", "nologo"])
            #expect(try await unsettled(logos: true, start + day)
                == ["new", "icon", "none", "missing", "silent", "both", "nologo"], "A company with an icon was asked again")

            // With no icon at the paths, the home page is the last to ask (decision 0161).
            for (host, answer) in [("none", nil), ("both", DomainIconResult.noIcon)] {
                #expect(try store.claimHomePage(
                    of: host, forInboxMessage: "m1", at: start, askingAgainUpTo: .distantPast) == .claimed)
                if let answer { try store.recordHomePageAnswer(answer, mainDomain: host, claimedAt: start) }
            }
            #expect(try await unsettled(logos: false, start + day - 1) == ["new", "nologo"])
            #expect(try await unsettled(logos: false, start + day) == ["new", "none", "missing", "silent", "nologo"])
        }
    }

    /// A home page is claimed only for a main domain kept as having no icon, once a day until it answers, and never
    /// after. An icon is then the main domain's.
    @Test func aHomePageIsClaimedOnceADayUntilItAnswers() throws {
        let store = try MailStore.inMemory()
        let start = Fixtures.start, day: TimeInterval = 24 * 60 * 60
        let sender = "gazette.example.com", main = "example.com"
        func claim(_ date: Date) throws -> IconHostClaim? {
            try store.claimHomePage(of: main, forMailFrom: sender, at: date)
        }
        try store.apply(SyncBatch(messages: [message("m1")]))
        try store.recordOpenedDomains(messageIDs: ["m1"], at: start) { _ in false }
        #expect(try store.claimIconRequest(domain: sender, at: start))
        #expect(try claim(start) == nil, "The paths weren't asked for")
        #expect(try store.claimIconHost(main, forWalkFrom: sender, claimedAt: start) == .claimed)
        #expect(try claim(start) == nil, "The paths haven't answered")
        try store.recordIconAnswer(.noIcon, host: main, claimedAt: start)

        #expect(try store.claimHomePage(of: main, forMailFrom: "example.net", at: start) == .refused)
        #expect(try claim(start) == .claimed)
        #expect(try claim(start + day - 1) == .refused)
        #expect(try claim(start + day) == .claimed)
        try store.recordHomePageAnswer(.notFound, mainDomain: main, claimedAt: start + day)
        #expect(try claim(start + day + 1) == .notFound)
        #expect(try claim(start + 2 * day) == .claimed)
        // An answer to an earlier claim is late.
        try store.recordHomePageAnswer(.icon, mainDomain: main, claimedAt: start)
        #expect(try !store.hasIcon(host: main))
        try store.recordHomePageAnswer(.icon, mainDomain: main, claimedAt: start + 2 * day)
        #expect(try store.hasIcon(host: main))
        #expect(try claim(start + 9 * day) == .answered(.icon), "Nil would say that the paths haven't answered")

        try store.eraseAll()
        #expect(try store.reader.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM homePage") } == 0)
    }

    /// An icon that a page names has failed on three days once it has for three claims, whatever came between. A late failure
    /// doesn't count, and sign-out forgets the days.
    @Test func aNamedIconFailsForThreeDays() throws {
        let store = try MailStore.inMemory()
        let start = Fixtures.start, day: TimeInterval = 24 * 60 * 60
        let sender = "gazette.example.com", main = "example.com"
        for isFirstAccount in [true, false] {
            try store.apply(SyncBatch(messages: [message("m1")]))
            try store.recordOpenedDomains(messageIDs: ["m1"], at: start) { _ in false }
            #expect(try store.claimIconRequest(domain: sender, at: start))
            #expect(try store.claimIconHost(main, forWalkFrom: sender, claimedAt: start) == .claimed)
            try store.recordIconAnswer(.noIcon, host: main, claimedAt: start)
            // On the second day the page wasn't found, and on the third it didn't answer.
            for number in 0..<5 {
                let date = start + Double(number) * day
                #expect(try store.claimHomePage(of: main, forMailFrom: sender, at: date) == .claimed)
                if number > 0 { #expect(try !store.recordNamedIconFailure(mainDomain: main, claimedAt: date - day)) }
                if number == 1 { try store.recordHomePageAnswer(.notFound, mainDomain: main, claimedAt: date) }
                if number == 1 || number == 2 || (number == 4 && isFirstAccount) { continue }
                #expect(try store.recordNamedIconFailure(mainDomain: main, claimedAt: date) == (number == 4), "Day \(number + 1)")
            }
            if isFirstAccount { try store.eraseAll() }
        }
    }

    /// The page waits for a logo that isn't known, until requests for it got no answer on three days. The logo is asked for
    /// again all the same. A late answer doesn't count, and sign-out forgets the days.
    @Test func aHomePageWaitsThreeDaysForTheLogo() throws {
        let store = try MailStore.inMemory()
        let start = Fixtures.start, day: TimeInterval = 24 * 60 * 60
        let sender = "gazette.example.com", main = "example.com"
        func waits() throws -> Bool { try store.homePageWaitsForLogo(mainDomain: main) }
        func claimLogo(_ date: Date) throws -> LogoClaim { try store.claimLogo(mainDomain: main, forMailFrom: sender, at: date) }
        for isFirstAccount in [true, false] {
            try store.apply(SyncBatch(messages: [message("m1")]))
            try store.recordOpenedDomains(messageIDs: ["m1"], at: start) { _ in false }
            #expect(try store.claimIconRequest(domain: sender, at: start))
            #expect(try !waits(), "The paths haven't answered, so there is no page to ask")
            #expect(try store.claimIconHost(main, forWalkFrom: sender, claimedAt: start) == .claimed)
            try store.recordIconAnswer(.noIcon, host: main, claimedAt: start)
            #expect(try waits(), "The logo wasn't asked for")
            for number in 0..<3 {
                let date = start + Double(number) * day
                #expect(try claimLogo(date) == .claimed)
                #expect(try waits(), "Day \(number + 1)")
                if number > 0 { try store.recordNoLogoAnswer(mainDomain: main, claimedAt: date - day) }
                if number == 2, isFirstAccount { continue }
                try store.recordNoLogoAnswer(mainDomain: main, claimedAt: date)
                #expect(try waits() == (number < 2), "Day \(number + 1)")
            }
            if isFirstAccount { try store.eraseAll() }
        }
        #expect(try claimLogo(start + 3 * day) == .claimed)
        try store.recordLogoAnswer(hasLogo: true, mainDomain: main, claimedAt: start + 3 * day)
        #expect(try waits(), "It has a logo")
        try store.recordLogoAnswer(hasLogo: false, mainDomain: main, claimedAt: start + 3 * day)
        #expect(try !waits())
    }

    // MARK: Each host's answer (decision 0109)

    /// A host is claimed for one walk at a time, once a day until it answers, and its answer serves every other walk.
    @Test func aHostIsClaimedOnceADayUntilItAnswers() throws {
        let store = try MailStore.inMemory()
        let start = Fixtures.start, day: TimeInterval = 24 * 60 * 60
        let domains = ["news.shop.example", "mail.shop.example"], host = "shop.example"
        #expect(try store.claimIconHost(host, forWalkFrom: domains[0], claimedAt: start) == .refused, "Never opened")
        try store.apply(SyncBatch(messages: domains.map { message($0, from: EmailAddress(address: "hi@\($0)")) }))
        try store.recordOpenedDomains(messageIDs: domains, at: start) { _ in false }
        #expect(try store.claimIconHost(host, forWalkFrom: domains[0], claimedAt: start) == .refused, "No walk")

        #expect(try store.claimIconRequest(domain: domains[0], at: start))
        #expect(try store.claimIconRequest(domain: domains[1], at: start + 60))
        #expect(try store.claimIconHost(host, forWalkFrom: domains[0], claimedAt: start) == .claimed)
        #expect(try store.claimIconHost(host, forWalkFrom: domains[1], claimedAt: start + 60) == .refused)

        #expect(try store.claimIconRequest(domain: domains[1], at: start + 60 + day))
        #expect(try store.claimIconHost(host, forWalkFrom: domains[1], claimedAt: start + 60 + day) == .claimed)
        // An answer to the first claim is late.
        try store.recordIconAnswer(.noIcon, host: host, claimedAt: start)
        #expect(try store.claimIconHost(host, forWalkFrom: domains[1], claimedAt: start + 60 + day) == .refused)
        try store.recordIconAnswer(.icon, host: host, claimedAt: start + 60 + day)
        #expect(try store.claimIconHost(host, forWalkFrom: domains[0], claimedAt: start) == .answered(.icon))
    }

    /// Sign-out erases the hosts, and a walk still under way then notes no host in the next account's store.
    @Test func eraseAllRemovesTheHosts() throws {
        let store = try MailStore.inMemory()
        try store.apply(SyncBatch(messages: [message("m1")]))
        try store.recordOpenedDomains(messageIDs: ["m1"], at: Fixtures.start) { _ in false }
        let domain = "gazette.example.com"
        #expect(try store.claimIconRequest(domain: domain, at: Fixtures.start))
        #expect(try store.claimIconHost(domain, forWalkFrom: domain, claimedAt: Fixtures.start) == .claimed)
        try store.recordIconAnswer(.icon, host: domain, claimedAt: Fixtures.start)
        try store.recordIconResult(.icon, domain: domain, host: domain, claimedAt: Fixtures.start)
        #expect(try store.iconHost(for: domain) == domain)

        try store.eraseAll()
        #expect(try store.iconHost(for: domain) == nil)
        try store.apply(SyncBatch(messages: [message("m1")]))
        try store.recordOpenedDomains(messageIDs: ["m1"], at: Fixtures.start) { _ in false }
        #expect(try store.claimIconHost("example.com", forWalkFrom: domain, claimedAt: Fixtures.start) == .refused)
        #expect(try store.reader.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM iconHost") } == 0)
    }

    /// A main domain's logo is claimed by one lookup at a time, once a day until it answers, and never after (decision
    /// 0135). It needs mail that was opened, not a walk, so a domain whose icon is settled can still claim it.
    @Test func aLogoIsClaimedOnceADayUntilItAnswers() throws {
        let store = try MailStore.inMemory()
        let start = Fixtures.start, day: TimeInterval = 24 * 60 * 60
        let sender = "gazette.example.com", main = "example.com"
        func claim(_ date: Date) throws -> LogoClaim { try store.claimLogo(mainDomain: main, forMailFrom: sender, at: date) }
        #expect(try claim(start) == .refused, "Never opened")
        try store.apply(SyncBatch(messages: [message("m1")]))
        try store.recordOpenedDomains(messageIDs: ["m1"], at: start) { _ in false }
        #expect(try store.claimIconRequest(domain: sender, at: start))
        try store.recordIconResult(.icon, domain: sender, claimedAt: start)

        #expect(try claim(start) == .claimed)
        #expect(try claim(start + day - 1) == .refused)
        #expect(try claim(start + day) == .claimed)
        // An answer to the first claim is late.
        try store.recordLogoAnswer(hasLogo: false, mainDomain: main, claimedAt: start)
        #expect(try claim(start + day + 1) == .refused)
        #expect(try !store.hasLogo(mainDomain: main))
        try store.recordLogoAnswer(hasLogo: true, mainDomain: main, claimedAt: start + day)
        #expect(try claim(start + 365 * day) == .answered(hasLogo: true))
        #expect(try store.hasLogo(mainDomain: main))

        // Sign-out erases it, and a lookup still under way then notes nothing in the next account's store.
        try store.eraseAll()
        #expect(try !store.hasLogo(mainDomain: main))
        #expect(try claim(start) == .refused)
        try store.recordLogoAnswer(hasLogo: true, mainDomain: main, claimedAt: start + day)
        #expect(try store.reader.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM companyLogo") } == 0)
    }

    /// The third "no such record" is no logo. An answer to an earlier claim is late and doesn't count, and sign-out forgets
    /// the count.
    @Test func theThirdMissingLogoRecordIsNoLogo() throws {
        let store = try MailStore.inMemory(), start = Fixtures.start, day: TimeInterval = 24 * 60 * 60
        let main = "example.com"
        func claim(_ date: Date) throws -> LogoClaim {
            try store.claimLogo(mainDomain: main, forMailFrom: "gazette.example.com", at: date)
        }
        for isFirstAccount in [true, false] {
            try store.apply(SyncBatch(messages: [message("m1")]))
            try store.recordOpenedDomains(messageIDs: ["m1"], at: start) { _ in false }
            #expect(try claim(start) == .claimed)
            try store.recordNoLogoRecord(mainDomain: main, claimedAt: start)
            #expect(try claim(start + day - 1) == .refused)
            #expect(try claim(start + day) == .claimed)
            try store.recordNoLogoRecord(mainDomain: main, claimedAt: start)
            try store.recordNoLogoRecord(mainDomain: main, claimedAt: start + day)
            #expect(try claim(start + 2 * day) == .claimed, "Two were enough")
            if isFirstAccount { try store.eraseAll() }
        }
        try store.recordNoLogoRecord(mainDomain: main, claimedAt: start + 2 * day)
        #expect(try claim(start + 3 * day) == .answered(hasLogo: false))
    }

    /// A store from the version before that count: what it holds of logos stays, and the count starts at none. The
    /// companies without one may be asked again at once (decision 0174).
    @Test func aStoreFromBeforeMissingRecordsWereCountedKeepsItsLogos() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "Before.sqlite")
        do {
            let queue = try DatabaseQueue(path: url.path(percentEncoded: false))
            try Schema.migrator.migrate(queue, upTo: Schema.inboxLookups)
            try queue.write { db in
                try db.execute(sql: """
                    INSERT INTO companyLogo (domain, askedAt, hasLogo)
                      VALUES ('plain.example', 5, 0), ('shop.example', 5, 1), ('silent.example', 5, NULL);
                    """)
            }
            try queue.close()
        }
        let rows = try MailStore(url: url).reader.read { db in
            try Row.fetchAll(db, sql: "SELECT domain, askedAt, hasLogo, daysWithoutRecord FROM companyLogo ORDER BY domain")
                .map { "\($0["domain"] as String) \($0["askedAt"] as Int) \($0["hasLogo"] as Int? ?? -1) \($0["daysWithoutRecord"] as Int)" }
        }
        #expect(rows == ["plain.example 0 0 0", "shop.example 5 1 0", "silent.example 0 -1 0"])
    }

    /// A store from the version before logos: its icons stay, and its domains can be asked for a logo.
    @Test func aStoreFromBeforeLogosKeepsItsIcons() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "Before.sqlite")
        do {
            let queue = try DatabaseQueue(path: url.path(percentEncoded: false))
            try Schema.migrator.migrate(queue, upTo: Schema.iconHosts)
            try queue.write { db in
                try db.execute(sql: """
                    INSERT INTO openedDomain (domain, openedAt, iconAskedAt, iconResult, iconHost)
                      VALUES ('news.shop.example', 5, 5, 'icon', 'shop.example');
                    INSERT INTO iconHost (host, askedAt, result) VALUES ('shop.example', 5, 'icon');
                    """)
            }
            try queue.close()
        }
        let store = try MailStore(url: url)
        #expect(try store.iconHost(for: "news.shop.example") == "shop.example" && store.hasIcon(host: "shop.example"))
        #expect(try !store.hasLogo(mainDomain: "shop.example"))
        #expect(try store.claimLogo(mainDomain: "shop.example", forMailFrom: "news.shop.example", at: Fixtures.start) == .claimed)
    }

    /// A store from the version that asked only a sender's own domain: an icon it found still shows, a domain with none
    /// gets its walk at the next open without being asked again itself, and one that never answered waits out its day.
    @Test func resultsFromBeforeTheWalkAreKeptByHost() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "Before.sqlite")
        let asked = Fixtures.start
        do {
            let queue = try DatabaseQueue(path: url.path(percentEncoded: false))
            try Schema.migrator.migrate(queue, upTo: Schema.domainIcons)
            try queue.write { db in
                for (domain, result) in [("a.shop.example", "icon"), ("b.shop.example", "noIcon"), ("c.shop.example", nil)] {
                    try db.execute(
                        sql: "INSERT INTO openedDomain (domain, openedAt, iconAskedAt, iconResult) VALUES (?, 5, ?, ?)",
                        arguments: [domain, asked.millisecondsSince1970, result])
                }
                try db.execute(sql: "INSERT INTO openedDomain (domain, openedAt) VALUES ('d.shop.example', 5)")
            }
            try queue.close()
        }
        let store = try MailStore(url: url)
        #expect(try store.iconHost(for: "a.shop.example") == "a.shop.example")
        #expect(try !store.claimIconRequest(domain: "a.shop.example", at: asked + 1_000_000), "Settled")

        #expect(try store.iconHost(for: "b.shop.example") == nil)
        #expect(try store.claimIconRequest(domain: "b.shop.example", at: asked + 1))
        #expect(try store.claimIconHost("b.shop.example", forWalkFrom: "b.shop.example", claimedAt: asked + 1)
            == .answered(.noIcon))
        #expect(try store.claimIconHost("shop.example", forWalkFrom: "b.shop.example", claimedAt: asked + 1) == .claimed)

        #expect(try !store.claimIconRequest(domain: "c.shop.example", at: asked + 1))
        #expect(try store.claimIconRequest(domain: "c.shop.example", at: asked + 24 * 60 * 60))
        #expect(try store.claimIconRequest(domain: "d.shop.example", at: asked + 1))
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
