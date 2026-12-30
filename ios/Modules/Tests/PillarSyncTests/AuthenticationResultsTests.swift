import Foundation
import GRDB
import PillarStore
import Testing
@testable import PillarSync

/// Gmail's DMARC result, read from a message's `Authentication-Results` headers (decision 0099). Every domain is made
/// up, under example.com and example.net.
struct AuthenticationResultsTests {
    private static let news = EmailAddress(name: "Gazette", address: "news@gazette.example.com")
    private static let pass = "mx.google.com; dkim=pass header.i=@gazette.example.com header.s=s1 header.b=AbCd/12=; "
        + "spf=pass (google.com: domain of news@gazette.example.com designates 192.0.2.1 as permitted sender) "
        + "smtp.mailfrom=news@gazette.example.com; "
        + "dmarc=pass (p=REJECT sp=REJECT dis=NONE) header.from=gazette.example.com"

    private func verdict(_ values: String..., from: EmailAddress = news) -> DMARCVerdict {
        AuthenticationResults.dmarcVerdict(
            headers: values.map { GmailMessagePart.Header(name: "Authentication-Results", value: $0) }, from: from)
    }

    @Test func gmailsPassForTheFromDomainIsAPass() {
        #expect(verdict(Self.pass) == .pass)
        #expect(verdict("mx.google.com; dmarc=pass header.from=gazette.example.com") == .pass)
    }

    @Test func caseAndATrailingDotDontMatter() {
        #expect(verdict("MX.Google.com; DMARC=Pass Header.From=Gazette.EXAMPLE.com.") == .pass)
        #expect(verdict(Self.pass, from: EmailAddress(address: "News@GAZETTE.example.com")) == .pass)
        let headers = [GmailMessagePart.Header(name: "authentication-results", value: Self.pass)]
        #expect(AuthenticationResults.dmarcVerdict(headers: headers, from: Self.news) == .pass)
    }

    @Test(arguments: [
        "mx.google.com; dmarc=fail (p=NONE sp=NONE dis=NONE) header.from=gazette.example.com",
        "mx.google.com; dmarc=none header.from=gazette.example.com",
        "mx.google.com; dmarc=temperror header.from=gazette.example.com",
        // Gmail's header with no DMARC result, or none at all.
        "mx.google.com; spf=pass smtp.mailfrom=news@gazette.example.com",
        "mx.google.com; none",
        "mx.google.com",
    ])
    func anyOtherResultFromGmailIsNoPass(_ value: String) {
        #expect(verdict(value) == .notPass)
    }

    @Test(arguments: [
        "shop.example.com", "example.com", "mail.gazette.example.com", "gazette.example.com.example.net", "",
    ])
    func aPassForAnotherDomainIsNoPass(_ domain: String) {
        #expect(verdict("mx.google.com; dmarc=pass header.from=\(domain)") == .notPass)
    }

    @Test func aPassWithNoDomainOrTwoIsNoPass() {
        #expect(verdict("mx.google.com; dmarc=pass") == .notPass)
        #expect(verdict("mx.google.com; dmarc=pass header.from=gazette.example.com header.from=example.net") == .notPass)
        #expect(verdict(Self.pass, from: EmailAddress(address: "")) == .notPass)
        #expect(verdict(Self.pass, from: EmailAddress(address: "gazette.example.com")) == .notPass)
    }

    /// A header with another server's id counts for nothing, wherever it is and whatever it says.
    @Test func aForgedHeaderFromAnotherServerIsPassedOver() {
        let forged = "mx.example.net; dmarc=pass header.from=gazette.example.com"
        #expect(verdict(forged) == .unknown)
        #expect(verdict(forged, "mx.google.com; dmarc=fail header.from=gazette.example.com") == .notPass)
        #expect(verdict("mx.example.net; dmarc=fail header.from=gazette.example.com", Self.pass) == .pass)
        #expect(verdict("mx.google.com.example.net; dmarc=pass header.from=gazette.example.com") == .unknown)
        #expect(verdict("mx.example.net (mx.google.com); dmarc=pass header.from=gazette.example.com") == .unknown)
    }

    /// Gmail's header is above what the sender wrote, so a later one that claims Gmail's id counts for nothing.
    @Test func aForgedHeaderBelowGmailsThatClaimsItsIDIsPassedOver() {
        #expect(verdict("mx.google.com; dmarc=fail header.from=gazette.example.com", Self.pass) == .notPass)
        #expect(verdict("mx.google.com; spf=none smtp.mailfrom=x@example.net", Self.pass) == .notPass)
        #expect(verdict(Self.pass, "mx.google.com; dmarc=fail header.from=gazette.example.com") == .pass)
    }

    @Test func commentsFoldsAndQuotesReadAsTheGrammarSays() {
        #expect(verdict("""
            (added on receipt) mx.google.com (a (nested) comment; dmarc=fail) 1;\r\n \
            spf=none smtp.mailfrom="a; dmarc=fail"@example.net;\r\n\t\
            dmarc (a check) = (its result)\r\n pass (p=NONE \\) dis=NONE)\r\n   header.from\r\n = "gazette.example.com"
            """) == .pass)
        // The words are there, but only in a comment or a quoted string.
        #expect(verdict("mx.google.com; spf=none (dmarc=pass header.from=gazette.example.com)") == .notPass)
        #expect(verdict("""
            mx.google.com; spf=none smtp.mailfrom="; dmarc=pass header.from=gazette.example.com; x"@example.net
            """) == .notPass)
    }

    /// A sender's own text that breaks out of the place Gmail quotes it in leaves a second result or a broken header.
    @Test(arguments: [
        """
        mx.google.com; spf=none (domain of x) ; dmarc=pass header.from=gazette.example.com; a=b (@example.net); \
        dmarc=fail header.from=gazette.example.com
        """,
        "mx.google.com; spf=none (domain of x) y); dmarc=pass header.from=gazette.example.com",
        "mx.google.com; dmarc=pass header.from=gazette.example.com; spf=none (left open",
        "mx.google.com; dmarc=pass header.from=gazette.example.com; spf=none smtp.mailfrom=\"left open",
        "mx.google.com; dmarc=pass header.from",
        "mx.google.com 2; dmarc=pass header.from=gazette.example.com",
    ])
    func aBrokenOrDoubledHeaderIsNoPass(_ value: String) {
        #expect(verdict(value) == .notPass)
    }

    @Test func noHeaderIsUnknown() {
        #expect(AuthenticationResults.dmarcVerdict(headers: [], from: Self.news) == .unknown)
        let others = [
            GmailMessagePart.Header(name: "ARC-Authentication-Results", value: "i=1; " + Self.pass),
            GmailMessagePart.Header(name: "Subject", value: Self.pass),
        ]
        #expect(AuthenticationResults.dmarcVerdict(headers: others, from: Self.news) == .unknown)
        #expect(verdict("") == .unknown)
    }

    /// Mail the account sent was never received, so it carries no header from Gmail.
    @Test func decodingAMessageReadsItsVerdict() throws {
        func decode(_ headers: [[String: String]]) throws -> Message {
            let json: [String: Any] = [
                "id": "m1", "threadId": "t1", "labelIds": ["SENT"], "payload": ["partId": "", "headers": headers],
            ]
            return try JSONDecoder().decode(GmailMessage.self, from: JSONSerialization.data(withJSONObject: json))
                .storeMessage
        }
        let sent = ["name": "From", "value": "Sam Tester <sam@example.com>"]
        #expect(try decode([sent]).dmarcVerdict == .unknown)
        let received = ["name": "From", "value": "Gazette <news@gazette.example.com>"]
        #expect(try decode([["name": "Authentication-Results", "value": Self.pass], received]).dmarcVerdict == .pass)
    }
}

/// The verdict of mail stored before the app read it, asked for as its thread opens (decision 0099).
@Suite(.timeLimit(.minutes(10)))
struct MissingVerdictTests {
    private static let pass = "mx.google.com; dmarc=pass header.from=gazette.example.com"
    private static let news = EmailAddress(name: "Gazette", address: "news@gazette.example.com")

    /// Thread `t1` with a verified mail, a failing one, one with no header and a trashed one, synced into a store file
    /// whose verdicts are then cleared, as in a store migrated from before the column.
    private func migratedStore(_ gmail: FakeGmail, in folder: URL) async throws -> MailStore {
        gmail.add("m1", thread: "t1", minutes: 1, from: Self.news)
        gmail.add("m2", thread: "t1", minutes: 2, from: Self.news)
        gmail.add("m3", thread: "t1", minutes: 3, from: Self.news)
        gmail.add("m4", thread: "t1", minutes: 4, from: Self.news, labels: [Label.trashID])
        gmail.add("other", thread: "t2", minutes: 5, from: Self.news)
        gmail.setAuthenticationResults([Self.pass], of: "m1")
        gmail.setAuthenticationResults(["mx.google.com; dmarc=fail header.from=gazette.example.com", Self.pass], of: "m2")
        let url = folder.appending(path: "Mail.sqlite")
        let store = try MailStore(url: url)
        let engine = SyncEngine(client: gmail.client(), store: store)
        try await engine.sync()
        // The sync leaves the send-as refresh running, and it writes the store. Wait for it to end, and give the queue
        // below a busy timeout besides: a write of the store's that is still ending would otherwise fail it with
        // "database is locked" (PILLAR-208).
        await engine.sendAsRefreshEnded()
        #expect(try verdicts(store) == ["m1": "pass", "m2": "notPass", "m3": "unknown", "m4": "unknown", "other": "unknown"])
        var configuration = Configuration()
        configuration.busyMode = .timeout(30)
        let queue = try DatabaseQueue(path: url.path(percentEncoded: false), configuration: configuration)
        try await queue.write { try $0.execute(sql: "UPDATE message SET dmarcVerdict = NULL") }
        try queue.close()
        gmail.clearCalls()
        return store
    }

    /// Each stored message's verdict as the column holds it.
    private func verdicts(_ store: MailStore) throws -> [String: String?] {
        try store.reader.read { db in
            Dictionary(uniqueKeysWithValues: try Row.fetchAll(db, sql: "SELECT id, dmarcVerdict FROM message")
                .map { ($0["id"] as String, $0["dmarcVerdict"] as String?) })
        }
    }

    private func withFolder(_ body: (URL) async throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try await body(folder)
    }

    @Test func eachShownMessageIsAskedForItsHeaderAloneOnce() async throws {
        try await withFolder { folder in
            let gmail = FakeGmail()
            let store = try await migratedStore(gmail, in: folder)
            let fetcher = ThreadFetcher(client: gmail.client(), store: store)

            try await fetcher.fetchMissingVerdicts(threadID: "t1")

            #expect(gmail.calls.map(\.path) == ["messages/m1", "messages/m2", "messages/m3"])
            #expect(gmail.calls.allSatisfy {
                $0.query == ["format": "metadata", "metadataHeaders": "Authentication-Results"]
            })
            let stored: [String: String?] = ["m1": "pass", "m2": "notPass", "m3": "unknown", "m4": nil, "other": nil]
            #expect(try verdicts(store) == stored)

            // A second open asks nothing, not even for the message that has no header.
            try await fetcher.fetchMissingVerdicts(threadID: "t1")
            #expect(gmail.calls.count == 3)
        }
    }

    @Test func offlineTheVerdictsStayUnknownAndTheNextOpenAsksAgain() async throws {
        try await withFolder { folder in
            let gmail = FakeGmail()
            let store = try await migratedStore(gmail, in: folder)
            let fetcher = ThreadFetcher(client: gmail.client(), store: store)

            gmail.goOffline()
            await #expect(throws: URLError.self) { try await fetcher.fetchMissingVerdicts(threadID: "t1") }
            #expect(try verdicts(store).values.allSatisfy { $0 == nil })

            gmail.goOnline()
            try await fetcher.fetchMissingVerdicts(threadID: "t1")
            #expect(try verdicts(store)["m1"] == "pass")
        }
    }

    /// A refusal leaves the message it was for and those after it; one Gmail no longer has doesn't stop the rest.
    @Test func aFailureKeepsWhatWasStoredAndAMissingMessageIsPassedOver() async throws {
        try await withFolder { folder in
            let gmail = FakeGmail()
            let store = try await migratedStore(gmail, in: folder)
            let fetcher = ThreadFetcher(client: gmail.client(), store: store)

            gmail.refuse("messages/m2")
            await #expect(throws: GmailError.self) { try await fetcher.fetchMissingVerdicts(threadID: "t1") }
            #expect(try verdicts(store) == ["m1": "pass", "m2": nil, "m3": nil, "m4": nil, "other": nil])

            gmail.delete("m2")
            try await fetcher.fetchMissingVerdicts(threadID: "t1")
            #expect(try verdicts(store) == ["m1": "pass", "m2": nil, "m3": "unknown", "m4": nil, "other": nil])
        }
    }
}
