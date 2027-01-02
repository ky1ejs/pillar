#if DEBUG
import Foundation
import PillarStore
import Synchronization

/// Debug builds only: a fixed Gmail mailbox served to `GmailClient` through a `URLProtocol`, for UI tests,
/// screenshots and the fake-data mode. Nothing leaves the process. Every person in it is made up, on example.com.
///
/// Modes (`--pillar-fake-gmail=<mode>`):
/// - `fixture`: five inbox threads, one of them a conversation with a reply, one an HTML newsletter and one a mail
///   sent to the account's alias, for a reply's From (FR-22), and an archived thread about a pottery class that was
///   never in the inbox, so no sync stores it: only Gmail's search finds it (FR-29, decision 0070). The receipt has two attachments, a text file and a PNG image, and the newsletter an inline logo it shows by `cid:`, whose
///   bytes `messages.attachments.get` serves.
/// - `arriving`: as `fixture`, but each sync after the first finds a new thread at the top.
/// - `arriving-on-resume-held`: as `arriving`, with history held after the first sync.
/// - `reordering-held`: as `arriving-held`, with a reply moving the spring fair above the new thread.
///   The inbox releases the held history on touch-down.
/// - `history-failure-held`: serves the fixture, but a held history request fails offline when touch-down releases it.
/// - `arriving-held`: as `arriving`, from the first sync on, and its history answer waits until a UI test releases
///   it (`releaseHeldAnswers()`), so the test taps before the new thread lands however slow its runner. For a
///   launch on a store an earlier launch filled.
/// - `archived`: as `fixture`, plus a thread about train tickets that is in the inbox when the first sync lists it
///   and archived by the time that sync replays history: the history's one record takes `INBOX` off it. So the
///   store holds it whole, with its body, out of the inbox, as a thread archived on another device after a sync
///   would be (FR-28, FR-29).
/// - `long-address`: as `fixture`, but the default sending address is a verified alias 49 characters long, for the
///   compose bar's truncation.
/// - `recipients`: as `fixture`, plus three inbox threads from people compose's recipient suggestions find by "may":
///   two named Maya Chen, at `maya@example.com` and `mchen@studio.example.com`, and May Patel at `may@example.com`.
///   One of them copies in Bea Thornton, at the newsletter's domain, whose icon her avatar shows once that is opened.
/// - `avatars`: as `fixture`, plus the senders it lacks for the avatars: verified mail from two of a company's subdomains,
///   `news.fernway.example` and `orders.fernway.example`, of which only the main domain has an icon in the fake-data mode
///   (decision 0131); verified mail from a shared mailbox; and a thread with Maya, a contact with a photo, that the
///   account wrote in last.
/// - `company-logo`: as `fixture`, plus verified mail from `news.tidewell.example`, whose main domain publishes a logo in
///   the fake-data mode (decision 0135), and mail that says it is from there and failed Gmail's check.
/// - `companies`: one thread for each way a company's avatar comes out in the fake-data mode, and nothing else (decisions
///   0131, 0135, 0157 and 0161). Newest first: a published logo, a website icon, an icon only at the subdomain the mail
///   is from, a logo the app refuses beside a website icon, a JPEG that only the home page names, a failed check at a
///   company with a logo, a shared mailbox, and a contact with a photo at the first company.
/// - `held`: as `fixture`, with every answer waiting until a UI test releases it, so a test can act before Gmail answers (the swipe tests keep the store and never release it).
/// - `scrolling`: a long list of plain-text fixture threads for inbox scroll and navigation tests.
/// - `odd-mail`: the odd mails of `OddMail`, one inbox thread each, with their attachments' made-up bytes.
/// - `offline`: every call fails as with no network.
/// - `api-disabled`: every call is refused as Gmail refuses a project without the Gmail API enabled: 403
///   `accessNotConfigured`, `PERMISSION_DENIED`, `SERVICE_DISABLED`.
/// - `scope-insufficient`: every call is refused as Gmail refuses a token without the Gmail scope: 403
///   `insufficientPermissions`, `PERMISSION_DENIED`, `ACCESS_TOKEN_SCOPE_INSUFFICIENT`.
///
/// In every mode that answers, `threads.list` with a `q` is a search, matched simply: every word of it in a mail's
/// subject, sender or text, ignoring case, over all mail but Trash and Spam, newest first. `threads.get` in metadata
/// format leaves out the body parts, and `messages.get` with `metadataHeaders` answers with that header alone.
///
/// In every mode that answers, `messages.send` takes a raw message: the server keeps its bytes (`received`) and
/// serves it from then on as a sent mail, in the thread the send named or a new one, with a history record, so the
/// next sync stores it.
///
/// The held modes wait on the UI test, not on the clock: a test releases them once it has checked what the wait is
/// for. `UITestScenarios` passes the release on, so they are for launches with `--pillar-ui-tests`.
public final class FakeGmailServer: Sendable {
    public enum Mode: String, Sendable, CaseIterable {
        case fixture, arriving, archived, held, offline
        case snoozeMutationHeld = "snooze-mutation-held"
        case archiveRefusedOnce = "archive-refused-once"
        /// A verified custom address whose empty name inherits the primary send-as name.
        case inheritedSenderName = "inherited-sender-name"
        /// The default sending address is a long verified alias.
        case longAddress = "long-address"
        case scrolling
        case recipients
        case avatars
        case companyLogo = "company-logo"
        case companies
        case oddMail = "odd-mail"
        case arrivingHeld = "arriving-held"
        case arrivingOnResumeHeld = "arriving-on-resume-held"
        case reorderingHeld = "reordering-held"
        case historyFailureHeld = "history-failure-held"
        case apiDisabled = "api-disabled"
        case scopeInsufficient = "scope-insufficient"
    }

    /// `long-address` mode's default sending address: 49 characters, made up on example.com.
    static let longAddress = "samantha.tester.with.a.very.long.name@example.com"

    static let host = "gmail.fake.test"
    public static let baseURL = URL(string: "https://\(host)/gmail/v1/users/me/")!

    /// The server the protocol answers from. One per process.
    fileprivate static let current = Mutex<FakeGmailServer?>(nil)
    /// Names the session a request came from, and the last one `start` returned.
    private static let sessionHeader = "X-Fake-Session"
    private static let lastSession = Mutex(0)

    let mode: Mode
    private let historyCalls = Mutex(0)
    /// In `archived` mode: whether the train tickets thread is archived, which it is from the first history answer.
    private let tripArchived = Mutex(false)
    private let changedLabels = Mutex<[String: Set<String>]>([:])
    private let archivedMessageIDs = Mutex<Set<String>>([])
    private let archiveAttempts = Mutex(0)
    private let hasRefusedArchive = Mutex(false)
    private let archivesAtFirstHistory = Mutex<Set<String>?>(nil)
    private let now = Date.now
    /// Each mail `messages.send` took, with the raw bytes it came as, in order.
    private let sent = Mutex<[(raw: Data, mail: Mail)]>([])
    /// The message id of each `messages.attachments.get` request, answered or not, in order.
    private let attachmentRequests = Mutex<[String]>([])
    /// Answers waiting for `releaseHeldAnswers()`, and whether it has come, after which none waits.
    private let held = Mutex<(released: Bool, answers: [@Sendable () -> Void])>((false, []))

    private init(mode: Mode) {
        self.mode = mode
    }

    /// Starts serving `mode`, and returns a session whose requests reach it. Those of the sessions it returned before fail
    /// as with no network from now on, so what a test's app still does as it ends is never in the next test's requests.
    public static func start(_ mode: Mode) -> URLSession {
        let session = lastSession.withLock { last in
            last += 1
            return last
        }
        serve(mode)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpAdditionalHeaders = [sessionHeader: String(session)]
        configuration.protocolClasses = [FakeGmailProtocol.self]
        return URLSession(configuration: configuration)
    }

    fileprivate static func answers(_ request: URLRequest) -> Bool {
        request.value(forHTTPHeaderField: sessionHeader) == String(lastSession.withLock { $0 })
    }

    /// Serves `mode` from now on, to the session `start` returned last, as a launch on it would: from a fresh server,
    /// whose syncs count from the first. A UI test's scenario switch calls it. Answers the old server still held
    /// go out, so no request is left waiting.
    public static func serve(_ mode: Mode) {
        let old = current.withLock { current in
            defer { current = FakeGmailServer(mode: mode) }
            return current
        }
        old?.releaseHeldAnswers()
    }

    /// Lets the current server's held answers go, and every later one at once.
    public static func releaseHeldAnswers() {
        current.withLock { $0 }?.releaseHeldAnswers()
    }

    private var releasesHistoryOnInboxTouch: Bool {
        mode == .reorderingHeld || mode == .historyFailureHeld
    }

    public static var holdsHistoryUntilInboxTouch: Bool {
        current.withLock { $0 }?.releasesHistoryOnInboxTouch == true
    }

    public static var hasHeldHistory: Bool {
        guard let server = current.withLock({ $0 }),
              server.mode == .arrivingHeld || server.mode == .arrivingOnResumeHeld else { return false }
        return server.held.withLock { !$0.answers.isEmpty }
    }

    public static func releaseHeldHistoryOnInboxTouch() {
        guard let server = current.withLock({ $0 }), server.releasesHistoryOnInboxTouch else { return }
        server.releaseHeldAnswers()
    }

    /// The raw messages the current server's `messages.send` took, in order.
    public static var received: [Data] {
        current.withLock { $0 }?.sent.withLock { $0.map(\.raw) } ?? []
    }

    /// The thread the current server put its last sent mail in, with that mail's raw bytes: the thread the send named,
    /// or a new `t-sent-<n>` when it named none.
    public static var lastSent: (thread: String, raw: Data)? {
        current.withLock { $0 }?.sent.withLock { $0.last.map { ($0.mail.thread, $0.raw) } }
    }

    /// The message ids of the current server's `messages.attachments.get` requests, in order, each counted when it
    /// arrives, whether or not the mode answers it.
    public static var attachmentRequests: [String] {
        current.withLock { $0 }?.attachmentRequests.withLock { $0 } ?? []
    }

    public static var archiveAttemptCount: Int {
        current.withLock { $0 }?.archiveAttempts.withLock { $0 } ?? 0
    }

    /// The archives the current server had accepted when its first history request arrived.
    public static var archivesBeforeHistory: Set<String>? {
        current.withLock { $0 }?.archivesAtFirstHistory.withLock { $0 }
    }

    private let snoozeMutations = Mutex((arrived: 0, applied: 0))

    public static var snoozeMutationStatus: String {
        current.withLock { server in
            server?.snoozeMutations.withLock { "snoozes=\($0.arrived)/\($0.applied)" } ?? ""
        }
    }

    private let requestedPaths = Mutex<[String]>([])

    /// The path of every request the current server has had, in order, each counted when it arrives, whether or not the
    /// mode answers it: what Gmail's quota counts.
    public static var requests: [String] {
        current.withLock { $0 }?.requestedPaths.withLock { $0 } ?? []
    }

    fileprivate func record(_ path: String) {
        requestedPaths.withLock { $0.append(path) }
        if mode == .snoozeMutationHeld, path.hasSuffix("/modify") {
            snoozeMutations.withLock { $0.arrived += 1 }
        }
        if path == "messages/batchModify" { archiveAttempts.withLock { $0 += 1 } }
        if path == "history" {
            archivesAtFirstHistory.withLock { ids in
                if ids == nil { ids = archivedMessageIDs.withLock { $0 } }
            }
        }
        let parts = path.split(separator: "/")
        if parts.count == 4, parts[0] == "messages", parts[2] == "attachments" {
            attachmentRequests.withLock { $0.append(String(parts[1])) }
        }
    }

    private func releaseHeldAnswers() {
        let answers = held.withLock { held in
            held.released = true
            defer { held.answers = [] }
            return held.answers
        }
        for answer in answers { DispatchQueue.global().async(execute: answer) }
    }

    // MARK: The mailbox

    private struct Mail {
        var id: String
        var thread: String
        var minutesAgo: Double
        var from: String
        var to: String
        var cc: String?
        var subject: String
        var labels: [String]
        var plain: String?
        var html: String?
        var attachments: [Attachment] = []
        /// The `Message-ID` header's value; nil for `<id@mail.example.com>`.
        var messageID: String?
        /// The `References` header's value, if it has one.
        var references: String?
        /// The `Authentication-Results` header's value as Gmail adds it on receipt, if it has one.
        var authenticationResults: String?

        /// Gmail's snippets are text, with entities escaped.
        var snippet: String {
            String((plain ?? html.map(HTMLText.plainText(fromHTML:)) ?? "").replacingOccurrences(of: "\n", with: " ")
                .prefix(90)).replacingOccurrences(of: "'", with: "&#39;")
        }
    }

    /// A part served behind an attachment id, with made-up bytes. With a `contentID`, it is inline, for the HTML
    /// to show by `cid:`.
    private struct Attachment {
        var partID: String
        var id: String
        var mimeType: String
        var filename: String
        var bytes: Data
        var contentID: String?
    }

    /// The newsletter's made-up logo: a 160 by 48 PNG of green and yellow stripes.
    public static let logo = Data(base64Encoded: """
        iVBORw0KGgoAAAANSUhEUgAAAKAAAAAwCAIAAAAZy+Y5AAAAkElEQVR42u3bMQ0AIAxFwTpCBisGkIsXZDAzdiIpl/z5kfRmYq9uhRdOANgAG2ADbIAN\
        sF3AbY7Usg/ov+0DBgwAMADA+oD1AesD1gcM2IEAAwAMALA+YH3A+oABOxBgAIABANYHrA9YH7A+YMAOBBgAYH3A+oD1AesDBuxAtYB9kfbD3wAb\
        YANsgA2wAf5oB8fOqsK6DuDNAAAAAElFTkSuQmCC
        """)!

    private static let mailbox: [Mail] = [
        Mail(id: "m-lunch-1", thread: "t-lunch", minutesAgo: 95, from: "Ada Fernsby <ada@example.com>",
             to: "Sam Tester <sam@example.com>", cc: "Bruno Quill <bruno@example.com>", subject: "Lunch on Friday",
             labels: ["INBOX"],
             plain: "Are we still on for lunch on Friday? The new place on Elm Street opens at noon.\n\nAda"),
        Mail(id: "m-lunch-2", thread: "t-lunch", minutesAgo: 12, from: "Bruno Quill <bruno@example.com>",
             to: "Ada Fernsby <ada@example.com>, Sam Tester <sam@example.com>", subject: "Re: Lunch on Friday",
             labels: ["INBOX", "UNREAD"],
             html: "<div><p>Count me in.</p><p>I&#39;ll book a table for <b>three</b> at 12:15.</p></div>"),
        // An HTML newsletter (FR-25, FR-26): its tracking pixel, declared 1 by 1, and its remote stylesheet must
        // never load, and its script must never run, so the thread reads the same with or without them. Gmail verified
        // this company sender (decision 0099); the receipt's fails, and the garden club's carries no result.
        Mail(id: "m-news-1", thread: "t-news", minutesAgo: 60 * 5,
             from: "Hollow Lane Gazette <news@gazette.example.com>",
             to: "sam@example.com", subject: "This week on Hollow Lane",
             labels: ["INBOX"],
             html: """
                 <!DOCTYPE html><html><head><title>Hollow Lane Gazette</title>
                 <link rel="stylesheet" href="https://news.example.com/style.css"></head>
                 <body style="font-family: -apple-system, sans-serif; padding: 12px">
                 <img id="logo" src="cid:logo.hollow-lane@example.com" width="720" height="360"
                  alt="Hollow Lane Gazette">
                 <h2 style="color: #2f5d50">This week on Hollow Lane</h2>
                 <img src="https://news.example.com/pixel.png" width="1" height="1" alt="">
                 <p>The street fair is on Saturday from ten until four.</p>
                 <p id="scripted">Scripts in mail never run.</p>
                 <ul><li>Bake sale by the library</li><li>Bicycle repair stall</li></ul>
                 <p><a href="https://www.example.com/fair">Read the full programme</a></p>
                 <script>document.getElementById("scripted").textContent = "A script ran.";</script>
                 </body></html>
                 """,
             attachments: [Attachment(
                partID: "2", id: "att-news-logo", mimeType: "image/png", filename: "logo.png", bytes: logo,
                contentID: "logo.hollow-lane@example.com")],
             authenticationResults: """
                 mx.google.com; dkim=pass header.i=@gazette.example.com header.s=s1 header.b=AbCdEf12; \
                 spf=pass (google.com: domain of news@gazette.example.com designates 192.0.2.1 as permitted sender) \
                 smtp.mailfrom=news@gazette.example.com; \
                 dmarc=pass (p=REJECT sp=REJECT dis=NONE) header.from=gazette.example.com
                 """),
        // Sent to the alias, with a thread before it: a reply goes from the alias (FR-22) and carries this mail's
        // `References` with its `Message-ID` after them.
        Mail(id: "m-alias-1", thread: "t-alias", minutesAgo: 60 * 3, from: "Ada Fernsby <ada@example.com>",
             to: "Sam at Work <sam.alias@example.com>", cc: "Bruno Quill <bruno@example.com>",
             subject: "Plans for the spring fair", labels: ["INBOX"],
             plain: "Could you send me the stall list by Thursday?\nThe hall needs it a week ahead.\n\nAda",
             references: "<plans-0@mail.example.com>"),
        Mail(id: "m-garden-1", thread: "t-garden", minutesAgo: 60 * 26, from: "Cleo Marsh <cleo@garden.example.com>",
             to: "Garden Club <garden@example.com>", subject: "Garden club minutes",
             labels: ["INBOX"],
             plain: "Minutes from Tuesday: the tulip bulbs arrive next week, and the shed key is with Dev."),
        Mail(id: "m-receipt-1", thread: "t-receipt", minutesAgo: 60 * 24 * 9, from: "Billing <billing@shop.example.com>",
             to: "sam@example.com", subject: "Your receipt for December",
             labels: ["INBOX", "UNREAD"],
             plain: "Thanks for your order. Total: $18.00. This is a made-up receipt.",
             attachments: [
                Attachment(
                    partID: "1", id: "att-receipt-1", mimeType: "text/plain", filename: "receipt.txt",
                    bytes: Data("Made-up receipt\nOne lunch voucher: $18.00\n".utf8)),
                // An image the plain text body can't show inline, so it is listed and opens in Quick Look.
                Attachment(
                    partID: "2", id: "att-receipt-2", mimeType: "image/png", filename: "voucher.png", bytes: logo),
             ],
             authenticationResults: """
                 mx.google.com; spf=softfail smtp.mailfrom=billing@shop.example.com; \
                 dmarc=fail (p=NONE sp=NONE dis=NONE) header.from=shop.example.com
                 """),
        // Archived before the app was installed: never in the inbox, so no sync stores it (FR-29).
        Mail(id: "m-pottery-1", thread: "t-pottery", minutesAgo: 60 * 24 * 40, from: "Mara Lind <mara@example.com>",
             to: "Sam Tester <sam@example.com>", subject: "Pottery class moves to Thursday", labels: [],
             plain: "The pottery class moves to Thursday at six. Bring an apron; the clay is provided."),
    ]

    private static let arrival = Mail(
        id: "m-new-1", thread: "t-new", minutesAgo: 0, from: "Dev Okafor <dev@example.com>",
        to: "Sam Tester <sam@example.com>", subject: "Just arrived", labels: ["INBOX", "UNREAD"],
        plain: "This one came in while the inbox was open.")

    /// A new reply moves an existing visible row above the inserted thread during the held sync.
    private static let reply = Mail(
        id: "m-alias-2", thread: "t-alias", minutesAgo: -1, from: "Bruno Quill <bruno@example.com>",
        to: "Sam Tester <sam@example.com>", subject: "Re: Plans for the spring fair", labels: ["INBOX"],
        plain: "Here is the updated stall list.")

    /// The thread `archived` mode archives: in the inbox until the first history answer, out of it after.
    private static let trip = Mail(
        id: "m-trip-1", thread: "t-trip", minutesAgo: 60 * 24 * 3, from: "Ines Varga <ines@example.com>",
        to: "Sam Tester <sam@example.com>", subject: "Train tickets for the coast", labels: ["INBOX"],
        plain: "The train tickets for the coast are booked: we leave at 8:40 from platform 3.")

    /// The history id of the record that archives the train tickets thread.
    private static let tripArchivedHistoryID = 2001

    /// `recipients` mode's mail from two people with one name and a third whose name starts the same.
    private static let recipientMail: [Mail] = [
        Mail(id: "m-maya-1", thread: "t-maya", minutesAgo: 60 * 30, from: "Maya Chen <maya@example.com>",
             to: "Sam Tester <sam@example.com>", cc: "Bea Thornton <bea@gazette.example.com>", subject: "Saturday morning", labels: ["INBOX"],
             plain: "Does Saturday morning still work?"),
        Mail(id: "m-studio-1", thread: "t-studio", minutesAgo: 60 * 31, from: "Maya Chen <mchen@studio.example.com>",
             to: "Sam Tester <sam@example.com>", subject: "Studio proofs", labels: ["INBOX"],
             plain: "The proofs are ready to look over."),
        Mail(id: "m-may-1", thread: "t-may", minutesAgo: 60 * 32, from: "May Patel <may@example.com>",
             to: "Sam Tester <sam@example.com>", subject: "Book club", labels: ["INBOX"],
             plain: "Next month's book is on the shelf by the door."),
    ]

    /// `avatars` mode's mail beside the fixture's. Gmail verified the company's and the shared mailbox's. The latter's
    /// domain is a made-up one below a listed domain, so the address is nobody's.
    private static let avatarMail: [Mail] = [
        Mail(id: "m-fernway-1", thread: "t-fernway", minutesAgo: 60,
             from: "Fernway Outfitters <hello@news.fernway.example>",
             to: "Sam Tester <sam@example.com>", subject: "Your boots are on their way", labels: ["INBOX"],
             plain: "Your walking boots left our workshop this morning. They should reach you on Tuesday.",
             authenticationResults:
                "mx.google.com; dmarc=pass (p=REJECT sp=REJECT dis=NONE) header.from=news.fernway.example"),
        Mail(id: "m-fernway-2", thread: "t-fernway-orders", minutesAgo: 70,
             from: "Fernway Orders <orders@orders.fernway.example>",
             to: "Sam Tester <sam@example.com>", subject: "We have your order", labels: ["INBOX"],
             plain: "Thank you for your order. We will write again when it leaves our workshop.",
             authenticationResults:
                "mx.google.com; dmarc=pass (p=REJECT sp=REJECT dis=NONE) header.from=orders.fernway.example"),
        Mail(id: "m-shared-1", thread: "t-shared", minutesAgo: 60 * 8, from: "Noor Haddad <noor@example.gmail.com>",
             to: "Sam Tester <sam@example.com>", subject: "Spare bicycle", labels: ["INBOX"],
             plain: "Do you still have the spare bicycle?",
             authenticationResults: "mx.google.com; dmarc=pass (p=NONE sp=NONE dis=NONE) header.from=example.gmail.com"),
        Mail(id: "m-picnic-1", thread: "t-picnic", minutesAgo: 50, from: "Maya Chen <maya@example.com>",
             to: "Sam Tester <sam@example.com>", subject: "Picnic by the river", labels: ["INBOX"],
             plain: "Shall we meet at the bridge on Sunday?"),
        Mail(id: "m-picnic-2", thread: "t-picnic", minutesAgo: 40, from: "Sam Tester <sam@example.com>",
             to: "Maya Chen <maya@example.com>", subject: "Re: Picnic by the river", labels: ["SENT"],
             plain: "Yes, and I will bring sandwiches."),
    ]

    /// `company-logo` mode's mail: one that Gmail verified, and one that it didn't.
    private static let logoMail = [
        Mail(
            id: "m-tidewell-1", thread: "t-tidewell", minutesAgo: 60, from: "Tidewell Kettles <hello@news.tidewell.example>",
            to: "Sam Tester <sam@example.com>", subject: "The copper kettle is back", labels: ["INBOX"],
            plain: "The copper kettle you asked about is in the shop again, in two sizes.",
            authenticationResults: "mx.google.com; dmarc=pass (p=REJECT sp=REJECT dis=NONE) header.from=news.tidewell.example"),
        Mail(
            id: "m-tidewell-2", thread: "t-tidewell-forged", minutesAgo: 70, from: "Tidewell Prizes <prizes@tidewell.example>",
            to: "Sam Tester <sam@example.com>", subject: "You have won a kettle", labels: ["INBOX"],
            plain: "Answer today to claim your prize.",
            authenticationResults: "mx.google.com; dmarc=fail (p=NONE sp=NONE dis=NONE) header.from=tidewell.example"),
    ]

    /// `companies` mode's mail, each in a thread of its own.
    private static let companyMail: [Mail] = [
        companyMail("logo", 1, from: "Tidewell Kettles", "hello@news.tidewell.example", "The copper kettle is back",
                    "The copper kettle you asked about is in the shop again, in two sizes."),
        companyMail("icon", 2, from: "Fernway Outfitters", "hello@news.fernway.example", "Your boots are on their way",
                    "Your walking boots left our workshop this morning. They should reach you on Tuesday."),
        companyMail("subdomain", 3, from: "Hollow Lane Gazette", "news@gazette.example.com", "This week on Hollow Lane",
                    "The street fair is on Saturday from ten until four."),
        companyMail("refused-logo", 4, from: "Brackenbury Tools", "shop@mail.brackenbury.example", "Your mallet is ready",
                    "The mallet you left with us has a new handle. Collect it any weekday."),
        companyMail("page", 5, from: "Quillfeather Books", "letters@post.quillfeather.example", "New on our shelves",
                    "Four new books about the coast came in this week."),
        companyMail("forged", 6, from: "Marrowby Savings", "prizes@marrowby.example", "You have won a prize",
                    "Answer today to claim your prize.", verdict: "fail"),
        companyMail("shared", 7, from: "Noor Haddad", "noor@example.gmail.com", "Spare bicycle",
                    "Do you still have the spare bicycle?"),
        companyMail("contact", 8, from: "Rosa Penhale", "rosa@tidewell.example", "The workshop tour",
                    "I can show you around the workshop on Thursday."),
    ]

    /// Mail that Gmail's check gave `verdict`, `position` times 20 minutes old.
    private static func companyMail(
        _ id: String, _ position: Double, from name: String, _ address: String, _ subject: String, _ text: String,
        verdict: String = "pass"
    ) -> Mail {
        let domain = address.split(separator: "@").last ?? ""
        return Mail(
            id: "m-\(id)", thread: "t-\(id)", minutesAgo: position * 20, from: "\(name) <\(address)>",
            to: "Sam Tester <sam@example.com>", subject: subject, labels: ["INBOX"], plain: text,
            authenticationResults: "mx.google.com; dmarc=\(verdict) (p=NONE sp=NONE dis=NONE) header.from=\(domain)")
    }

    /// Enough plain-text mail to flick the inbox without hitting either end.
    private static let scrollingMailbox: [Mail] = (1...60).map { number in
        Mail(id: "m-scroll-\(number)", thread: "t-scroll-\(number)", minutesAgo: Double(number),
             from: "Ada Fernsby <ada@example.com>", to: "Sam Tester <sam@example.com>",
             subject: "Garden club update \(number)", labels: ["INBOX"],
             plain: "Here are the notes from the garden club.")
    }

    private var hasArrived: Bool {
        switch mode {
        case .archiveRefusedOnce: archivedMessageIDs.withLock { $0.contains("m-lunch-2") }
        case .arrivingHeld, .reorderingHeld: true
        case .arriving, .arrivingOnResumeHeld: historyCalls.withLock { $0 } > 1
        default: false
        }
    }

    private var mail: [Mail] {
        let changes = changedLabels.withLock { $0 }
        return fixtureMail.map { item in
            var item = item
            if let labels = changes[item.id] { item.labels = labels.sorted() }
            return item
        }
    }

    private var fixtureMail: [Mail] {
        let sentMail = sent.withLock { $0.map(\.mail) }
        switch mode {
        case .offline, .apiDisabled, .scopeInsufficient, .oddMail: return sentMail
        case .fixture, .inheritedSenderName, .longAddress, .held, .historyFailureHeld, .snoozeMutationHeld: return Self.mailbox + sentMail
        case .scrolling: return Self.scrollingMailbox + sentMail
        case .recipients: return Self.mailbox + Self.recipientMail + sentMail
        case .avatars: return Self.mailbox + Self.avatarMail + sentMail
        case .companyLogo: return Self.mailbox + Self.logoMail + sentMail
        case .companies: return Self.companyMail + sentMail
        case .archived:
            var trip = Self.trip
            if tripArchived.withLock({ $0 }) { trip.labels = [] }
            return Self.mailbox + [trip] + sentMail
        case .arriving, .arrivingHeld, .arrivingOnResumeHeld, .archiveRefusedOnce:
            return Self.mailbox + (hasArrived ? [Self.arrival] : []) + sentMail
        case .reorderingHeld: return Self.mailbox + [Self.arrival, Self.reply] + sentMail
        }
    }

    /// The history id of the `number`th sent mail, past every id the mailbox's own changes use.
    private static func sentHistoryID(_ number: Int) -> Int { 3000 + number }

    // MARK: Answers

    /// The 403 every call answers in a refusing mode, shaped as Gmail's (its message text made up), or nil.
    fileprivate var refusal: [String: Any]? {
        let (reason, detail, message): (String, String, String)
        switch mode {
        case .apiDisabled:
            (reason, detail, message) =
                ("accessNotConfigured", "SERVICE_DISABLED", "Made-up message: the API is disabled in project 0.")
        case .scopeInsufficient:
            (reason, detail, message) =
                ("insufficientPermissions", "ACCESS_TOKEN_SCOPE_INSUFFICIENT", "Made-up message: insufficient scopes.")
        default:
            return nil
        }
        return ["error": [
            "code": 403, "message": message, "status": "PERMISSION_DENIED",
            "errors": [["message": message, "domain": "global", "reason": reason]],
            "details": [[
                "@type": "type.googleapis.com/google.rpc.ErrorInfo", "reason": detail, "domain": "googleapis.com",
                "metadata": ["service": "gmail.googleapis.com", "consumer": "projects/0"],
            ]],
        ] as [String: Any]]
    }

    /// Runs `answer` for a request of `path`: at once, or once the held answers are released.
    fileprivate func whenAnswerable(_ path: String, run answer: @escaping @Sendable () -> Void) {
        // The full sync replays history once; later history calls are later syncs.
        if mode == .arriving || mode == .arrivingOnResumeHeld, path == "history" {
            historyCalls.withLock { $0 += 1 }
        }
        let holds = switch mode {
        case .held: true
        case .snoozeMutationHeld: path.hasSuffix("/modify")
        case .arrivingHeld, .reorderingHeld, .historyFailureHeld: path == "history"
        case .arrivingOnResumeHeld: path == "history" && hasArrived
        default: false
        }
        let atOnce = !holds || held.withLock { held in
            if !held.released { held.answers.append(answer) }
            return held.released
        }
        if atOnce { DispatchQueue.global().async(execute: answer) }
    }

    /// The JSON body for a GET of `path` under the mailbox root, or nil for a 404.
    fileprivate func answer(_ path: String, query: [String: String]) -> Any? {
        // The archive is recorded once the first sync lists the inbox and replays history, so it lists the thread
        // in the inbox and the replay takes it out.
        if mode == .archived, path == "history" { tripArchived.withLock { $0 = true } }
        let sentCount = sent.withLock { $0.count }
        let hasArrived = self.hasArrived
        let historyID = sentCount > 0 ? String(Self.sentHistoryID(sentCount))
            : hasArrived || tripArchived.withLock({ $0 }) ? "2001" : "2000"
        switch path {
        case "profile":
            return ["emailAddress": "sam@example.com", "historyId": historyID]
        case "labels":
            let system = ["INBOX", "UNREAD", "SENT", "TRASH", "SPAM", "DRAFT"].map {
                ["id": $0, "name": $0, "type": "system"]
            }
            var labels = system + [["id": "Label_1", "name": "Follow Up", "type": "user"]]
            if hasSnoozedLabel.withLock({ $0 }) {
                labels.append(["id": "Label_snoozed", "name": "Snoozed", "type": "user"])
            }
            return ["labels": labels]
        case "settings/sendAs":
            // A primary address, an accepted alias and a pending one: the picker lists the first two only.
            var addresses: [[String: Any]] = [
                ["sendAsEmail": "sam@example.com", "displayName": "Sam Tester", "isPrimary": true,
                 "isDefault": mode != .longAddress],
                ["sendAsEmail": "sam.alias@example.com", "displayName": mode == .inheritedSenderName ? "" : "Sam at Work", "isDefault": false,
                 "verificationStatus": "accepted"],
                ["sendAsEmail": "sam.pending@example.com", "displayName": "Sam Pending", "isDefault": false,
                 "verificationStatus": "pending"],
            ]
            if mode == .longAddress {
                addresses.append(["sendAsEmail": Self.longAddress, "displayName": "Sam Long", "isDefault": true,
                                  "verificationStatus": "accepted"])
            }
            return ["sendAs": addresses]
        case "threads" where query["q"] != nil:
            let words = (query["q"] ?? "").lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
            var ids: [String] = []
            for item in mail.sorted(by: { $0.minutesAgo < $1.minutesAgo })
            where !item.labels.contains("TRASH") && !item.labels.contains("SPAM") && !ids.contains(item.thread)
                && !words.isEmpty && words.allSatisfy({ word in
                    [item.subject, item.from, item.plain ?? item.html ?? ""].joined(separator: " ").lowercased()
                        .contains(word)
                }) {
                ids.append(item.thread)
            }
            return ["threads": ids.map { ["id": $0] }]
        case "threads":
            // The odd mails, newest first, as the fixture numbers count up in time.
            var ids = mode == .oddMail ? OddMail.fixtures.reversed().map(\.threadID) : []
            for item in mail.sorted(by: { $0.minutesAgo < $1.minutesAgo })
            where item.labels.contains("INBOX") && !ids.contains(item.thread) {
                ids.append(item.thread)
            }
            return ["threads": ids.map { ["id": $0] }]
        case "history":
            var records: [[String: Any]] = []
            if hasArrived {
                let ref: [String: Any] = ["id": Self.arrival.id, "threadId": Self.arrival.thread, "labelIds": Self.arrival.labels]
                records.append(["id": "2001", "messagesAdded": [["message": ref]]])
            }
            if mode == .reorderingHeld {
                let ref: [String: Any] = ["id": Self.reply.id, "threadId": Self.reply.thread, "labelIds": Self.reply.labels]
                records.append(["id": "2001", "messagesAdded": [["message": ref]]])
            }
            let start = Int(query["startHistoryId"] ?? "") ?? 0
            if mode == .archived, Self.tripArchivedHistoryID > start {
                let ref: [String: Any] = ["id": Self.trip.id, "threadId": Self.trip.thread, "labelIds": [String]()]
                records.append([
                    "id": String(Self.tripArchivedHistoryID), "labelsRemoved": [["message": ref, "labelIds": ["INBOX"]]],
                ])
            }
            for (index, item) in sent.withLock({ $0.map(\.mail) }).enumerated()
            where Self.sentHistoryID(index + 1) > start {
                let ref: [String: Any] = ["id": item.id, "threadId": item.thread, "labelIds": item.labels]
                records.append(["id": String(Self.sentHistoryID(index + 1)), "messagesAdded": [["message": ref]]])
            }
            return records.isEmpty ? ["historyId": historyID] : ["historyId": historyID, "history": records]
        case "messages":
            // Only the search the send service makes: `rfc822msgid:<id>`.
            let wanted = (query["q"] ?? "").replacingOccurrences(of: "rfc822msgid:", with: "")
                .trimmingCharacters(in: CharacterSet(charactersIn: "<> "))
            let matches = mail.filter { messageIDHeader($0) == "<\(wanted)>" }
            return matches.isEmpty ? [:] : ["messages": matches.map { ["id": $0.id, "threadId": $0.thread] }]
        default:
            let parts = path.split(separator: "/").map(String.init)
            if parts.count == 4, parts[0] == "messages", parts[2] == "attachments" {
                if mode == .oddMail, let bytes = OddMail.attachment(parts[3]) {
                    return ["size": bytes.count, "data": base64URL(bytes)]
                }
                return mail.first { $0.id == parts[1] }?.attachments.first { $0.id == parts[3] }.map {
                    ["size": $0.bytes.count, "data": base64URL($0.bytes)]
                }
            }
            guard parts.count == 2 else { return nil }
            if mode == .oddMail, let fixture = OddMail.fixtures.first(where: {
                [$0.threadID, $0.messageID].contains(parts[1])
            }), let message = try? OddMail.message(fixture) {
                return parts[0] == "threads" ? ["id": fixture.threadID, "messages": [message]] : message
            }
            if parts[0] == "threads" {
                let messages = mail.filter { $0.thread == parts[1] }.map(json).map { message in
                    guard query["format"] == "metadata", var payload = message["payload"] as? [String: Any] else {
                        return message
                    }
                    payload["parts"] = nil
                    var message = message
                    message["payload"] = payload
                    return message
                }
                return messages.isEmpty ? nil : ["id": parts[1], "messages": messages]
            }
            if parts[0] == "messages" {
                guard var message = mail.first(where: { $0.id == parts[1] }).map(json) else { return nil }
                if let wanted = query["metadataHeaders"], var payload = message["payload"] as? [String: Any] {
                    payload["parts"] = nil
                    payload["headers"] = (payload["headers"] as? [[String: String]] ?? []).filter { $0["name"] == wanted }
                    message["payload"] = payload
                }
                return message
            }
            return nil
        }
    }

    /// Remembers which fixture messages an accepted archive removed from Inbox.
    fileprivate func batchModify(_ body: Data?) -> (Int, Any) {
        guard let body, let request = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let ids = request["ids"] as? [String],
              let removals = request["removeLabelIds"] as? [String],
              let additions = request["addLabelIds"] as? [String]
        else { return (400, ["error": ["code": 400, "status": "INVALID_ARGUMENT"]]) }
        // Only an archive is refused: opening an unread thread sends its read mark first.
        if mode == .archiveRefusedOnce, removals.contains(Label.inboxID), hasRefusedArchive.withLock({ refused in
            defer { refused = true }
            return !refused
        }) {
            return (400, ["error": ["code": 400]])
        }
        if removals.contains(Label.inboxID) { archivedMessageIDs.withLock { $0.formUnion(ids) } }
        for item in fixtureMail where ids.contains(item.id) {
            changedLabels.withLock { changes in
                var labels = changes[item.id] ?? Set(item.labels)
                labels.formUnion(additions)
                labels.subtract(removals)
                changes[item.id] = labels
            }
        }
        return (204, [:] as [String: String])
    }

    private let hasSnoozedLabel = Mutex(false)

    fileprivate func createSnoozedLabel(_ body: Data?) -> (Int, Any) {
        guard let body, let request = try? JSONDecoder().decode([String: String].self, from: body),
              request["name"] == "Snoozed" else { return (400, ["error": ["code": 400]]) }
        return hasSnoozedLabel.withLock { created in
            guard !created else { return (409, ["error": ["code": 409]]) }
            created = true
            return (200, ["id": "Label_snoozed", "name": "Snoozed", "type": "user"])
        }
    }

    fileprivate func modifyThread(_ path: String, _ body: Data?) -> (Int, Any) {
        let parts = path.split(separator: "/")
        guard parts.count == 3 else { return (404, ["error": ["code": 404]]) }
        let messages = fixtureMail.filter { $0.thread == parts[1] }
        guard !messages.isEmpty else { return (404, ["error": ["code": 404]]) }
        guard let body, var labels = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            return (400, ["error": ["code": 400]])
        }
        labels["ids"] = messages.map(\.id)
        let result = batchModify(try? JSONSerialization.data(withJSONObject: labels))
        if mode == .snoozeMutationHeld, result.0 == 204 { snoozeMutations.withLock { $0.applied += 1 } }
        return result
    }

    fileprivate func trash(_ path: String) -> (Int, Any) {
        let parts = path.split(separator: "/")
        guard parts.count == 3, let fixture = fixtureMail.first(where: { $0.id == parts[1] }) else {
            return (404, ["error": ["code": 404]])
        }
        changedLabels.withLock { changes in
            var labels = changes[fixture.id] ?? Set(fixture.labels)
            labels.remove(Label.inboxID)
            labels.insert(Label.trashID)
            changes[fixture.id] = labels
        }
        return (200, ["id": fixture.id, "threadId": fixture.thread])
    }

    /// `messages.send`: takes the raw message in the body's `raw` as a sent mail, in the body's `threadId` or a new
    /// thread. Returns the answer's JSON, or nil for a 400.
    fileprivate func send(_ body: Data?) -> Any? {
        guard let body, let request = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let raw = (request["raw"] as? String).flatMap(Self.data(base64URL:)),
              let parsed = SentMessage(raw)
        else { return nil }
        let item = sent.withLock { sent in
            let number = sent.count + 1
            let item = Mail(
                id: "m-sent-\(number)", thread: request["threadId"] as? String ?? "t-sent-\(number)",
                minutesAgo: -Date.now.timeIntervalSince(now) / 60, from: parsed.header("From") ?? "",
                to: parsed.header("To") ?? "", cc: parsed.header("Cc"), subject: parsed.header("Subject") ?? "",
                labels: ["SENT"], plain: parsed.text, messageID: parsed.header("Message-ID"))
            sent.append((raw, item))
            return item
        }
        return ["id": item.id, "threadId": item.thread, "labelIds": item.labels]
    }

    private static func data(base64URL text: String) -> Data? {
        var base64 = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        return Data(base64Encoded: base64)
    }

    private func messageIDHeader(_ mail: Mail) -> String {
        mail.messageID ?? "<\(mail.id)@mail.example.com>"
    }

    private func json(_ mail: Mail) -> [String: Any] {
        var headers = [["name": "From", "value": mail.from], ["name": "To", "value": mail.to],
                       ["name": "Subject", "value": mail.subject],
                       ["name": "Message-ID", "value": messageIDHeader(mail)]]
        if let results = mail.authenticationResults {
            headers.insert(["name": "Authentication-Results", "value": results], at: 0)
        }
        if let cc = mail.cc { headers.append(["name": "Cc", "value": cc]) }
        if let references = mail.references { headers.append(["name": "References", "value": references]) }
        func part(_ id: String, _ type: String, _ text: String) -> [String: Any] {
            ["partId": id, "mimeType": type, "body": ["size": text.utf8.count, "data": base64URL(Data(text.utf8))]]
        }
        let attachments: [[String: Any]] = mail.attachments.map {
            var headers = [["name": "Content-Disposition",
                            "value": "\($0.contentID == nil ? "attachment" : "inline"); filename=\"\($0.filename)\""]]
            if let contentID = $0.contentID { headers.append(["name": "Content-ID", "value": "<\(contentID)>"]) }
            return ["partId": $0.partID, "mimeType": $0.mimeType, "filename": $0.filename, "headers": headers,
                    "body": ["size": $0.bytes.count, "attachmentId": $0.id]]
        }
        let parts = [mail.plain.map { part("0", "text/plain", $0) }, mail.html.map { part("1", "text/html", $0) }]
            .compactMap { $0 } + attachments
        var payload: [String: Any] = [
            "mimeType": attachments.isEmpty ? "multipart/alternative" : "multipart/mixed", "headers": headers,
            "parts": parts,
        ]
        payload["partId"] = ""
        let date = now.addingTimeInterval(-mail.minutesAgo * 60)
        return [
            "id": mail.id, "threadId": mail.thread, "labelIds": mail.labels, "snippet": mail.snippet,
            "internalDate": String(Int64(date.timeIntervalSince1970 * 1000)), "payload": payload,
        ]
    }
}

/// The little of a raw message the fake serves back: its headers as written (encoded words left as they are) and the
/// text of its first part, when that is plain text in 7bit or quoted-printable. Anything else serves no text.
private struct SentMessage {
    private var headers: [(name: String, value: String)] = []
    var text: String?

    init?(_ raw: Data) {
        guard let message = String(data: raw, encoding: .utf8), let split = message.range(of: "\r\n\r\n") else {
            return nil
        }
        headers = Self.headers(String(message[..<split.lowerBound]))
        var body = String(message[split.upperBound...])
        var partHeaders = headers
        if let type = header("Content-Type", in: headers), type.lowercased().hasPrefix("multipart/"),
           let boundary = type.components(separatedBy: "boundary=\"").dropFirst().first?.split(separator: "\"").first {
            let parts = body.components(separatedBy: "--\(boundary)")
            guard parts.count > 1, let first = parts[1].range(of: "\r\n\r\n") else { return }
            partHeaders = Self.headers(String(parts[1][..<first.lowerBound]))
            body = String(parts[1][first.upperBound...])
        }
        guard header("Content-Type", in: partHeaders)?.lowercased().hasPrefix("text/plain") ?? true else { return }
        switch header("Content-Transfer-Encoding", in: partHeaders)?.lowercased() {
        case "quoted-printable": text = Self.quotedPrintable(body)
        case nil, "7bit", "8bit": text = body
        default: return
        }
        text = text?.replacingOccurrences(of: "\r\n", with: "\n").trimmingCharacters(in: .newlines)
    }

    func header(_ name: String) -> String? { header(name, in: headers) }

    private func header(_ name: String, in headers: [(name: String, value: String)]) -> String? {
        headers.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    /// Header lines unfolded, name and trimmed value each.
    private static func headers(_ block: String) -> [(name: String, value: String)] {
        var headers: [(name: String, value: String)] = []
        for line in block.components(separatedBy: "\r\n") {
            if line.hasPrefix(" ") || line.hasPrefix("\t"), !headers.isEmpty {
                headers[headers.count - 1].value += line
            } else if let colon = line.firstIndex(of: ":") {
                headers.append((String(line[..<colon]), String(line[line.index(after: colon)...])))
            }
        }
        return headers.map { ($0.name, $0.value.trimmingCharacters(in: .whitespaces)) }
    }

    private static func quotedPrintable(_ body: String) -> String {
        var bytes: [UInt8] = []
        let source = Array(body.replacingOccurrences(of: "=\r\n", with: "").utf8)
        var index = 0
        while index < source.count {
            if source[index] == UInt8(ascii: "="), index + 2 < source.count,
               let byte = UInt8(String(decoding: source[(index + 1)...(index + 2)], as: UTF8.self), radix: 16) {
                bytes.append(byte)
                index += 3
            } else {
                bytes.append(source[index])
                index += 1
            }
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}

/// Base64url without padding, as Gmail sends bytes.
func base64URL(_ data: Data) -> String {
    data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
}

/// Answers requests to `FakeGmailServer.host` from the current server.
final class FakeGmailProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == FakeGmailServer.host
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let server = FakeGmailServer.current.withLock({ $0 }), let url = request.url else { return }
        guard FakeGmailServer.answers(request) else {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        let root = FakeGmailServer.baseURL.path()
        let path = String(url.path().dropFirst(root.count))
        let query = Dictionary(
            (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") },
            uniquingKeysWith: { _, last in last })
        let isPost = request.httpMethod == "POST"
        let requestBody = Self.body(of: request)
        server.record(path)
        server.whenAnswerable(path) { [self] in
            guard server.mode != .offline, server.mode != .historyFailureHeld || path != "history" else {
                client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
                return
            }
            let (status, answer): (Int, Any) = if let refusal = server.refusal {
                (403, refusal)
            } else if isPost, path == "labels" {
                server.createSnoozedLabel(requestBody)
            } else if isPost, path.hasPrefix("threads/"), path.hasSuffix("/modify") {
                server.modifyThread(path, requestBody)
            } else if isPost, path == "messages/batchModify" {
                server.batchModify(requestBody)
            } else if isPost, path.hasPrefix("messages/"), path.hasSuffix("/trash") {
                server.trash(path)
            } else if isPost {
                (path == "messages/send" ? server.send(requestBody) : nil).map { (200, $0) }
                    ?? (400, ["error": ["code": 400, "status": "INVALID_ARGUMENT"]])
            } else {
                server.answer(path, query: query).map { (200, $0) } ?? (404, ["error": ["code": 404]])
            }
            let data = (try? JSONSerialization.data(withJSONObject: answer)) ?? Data()
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                           headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}

    /// A request's body: `httpBody`, or what its stream holds, as `URLSession` hands a protocol the body.
    private static func body(of request: URLRequest) -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }
}
#endif
