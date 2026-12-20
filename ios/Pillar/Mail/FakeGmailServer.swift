#if DEBUG
import Foundation
import Synchronization

/// Debug builds only: a fixed Gmail mailbox served to `GmailClient` through a `URLProtocol`, for UI tests,
/// screenshots and the fake-data mode. Nothing leaves the process. Every person in it is made up, on example.com.
///
/// Modes (`--pillar-fake-gmail=<mode>`):
/// - `fixture`: four inbox threads, one of them a conversation with a reply and one an HTML newsletter. The receipt
///   has a text attachment, and the newsletter an inline logo it shows by `cid:`, whose bytes
///   `messages.attachments.get` serves.
/// - `arriving`: as `fixture`, but each sync after the first finds a new thread at the top.
/// - `arriving-held`: as `arriving`, from the first sync on, and its history answer waits until a UI test releases
///   it (`releaseHeldAnswers()`), so the test taps before the new thread lands however slow its runner. For a
///   launch on a store an earlier launch filled.
/// - `held`: as `fixture`, with every answer waiting until a UI test releases it, so the first sync can be seen.
/// - `empty`: a mailbox with nothing in the inbox.
/// - `offline`: every call fails as with no network.
/// - `api-disabled`: every call is refused as Gmail refuses a project without the Gmail API enabled: 403
///   `accessNotConfigured`, `PERMISSION_DENIED`, `SERVICE_DISABLED`.
/// - `scope-insufficient`: every call is refused as Gmail refuses a token without the Gmail scope: 403
///   `insufficientPermissions`, `PERMISSION_DENIED`, `ACCESS_TOKEN_SCOPE_INSUFFICIENT`.
///
/// The held modes wait on the UI test, not on the clock: a test releases them once it has checked what the wait is
/// for. `UITestScenarios` passes the release on, so they are for launches with `--pillar-ui-tests`.
final class FakeGmailServer: Sendable {
    enum Mode: String, Sendable, CaseIterable {
        case fixture, arriving, held, empty, offline
        case arrivingHeld = "arriving-held"
        case apiDisabled = "api-disabled"
        case scopeInsufficient = "scope-insufficient"
    }

    static let host = "gmail.fake.test"
    static let baseURL = URL(string: "https://\(host)/gmail/v1/users/me/")!

    /// The server the protocol answers from. One per process.
    fileprivate static let current = Mutex<FakeGmailServer?>(nil)

    let mode: Mode
    private let historyCalls = Mutex(0)
    private let now = Date.now
    /// Answers waiting for `releaseHeldAnswers()`, and whether it has come, after which none waits.
    private let held = Mutex<(released: Bool, answers: [@Sendable () -> Void])>((false, []))

    private init(mode: Mode) {
        self.mode = mode
    }

    /// Starts serving `mode`, and returns a session whose requests reach it.
    static func start(_ mode: Mode) -> URLSession {
        serve(mode)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FakeGmailProtocol.self]
        return URLSession(configuration: configuration)
    }

    /// Serves `mode` from now on, to every session `start` returned, as a launch on it would: from a fresh server,
    /// whose syncs count from the first. A UI test's scenario switch calls it. Answers the old server still held
    /// go out, so no request is left waiting.
    static func serve(_ mode: Mode) {
        let old = current.withLock { current in
            defer { current = FakeGmailServer(mode: mode) }
            return current
        }
        old?.releaseHeldAnswers()
    }

    /// Lets the current server's held answers go, and every later one at once.
    static func releaseHeldAnswers() {
        current.withLock { $0 }?.releaseHeldAnswers()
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

        /// Gmail's snippets are text, with entities escaped.
        var snippet: String {
            String((plain ?? html.map(MessageText.plainText(fromHTML:)) ?? "").replacingOccurrences(of: "\n", with: " ")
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
    static let logo = Data(base64Encoded: """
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
        // An HTML newsletter (FR-25, FR-26): its remote image and stylesheet must never load, and its script must
        // never run, so the thread reads the same with or without them.
        Mail(id: "m-news-1", thread: "t-news", minutesAgo: 60 * 5, from: "Hollow Lane Gazette <news@example.com>",
             to: "sam@example.com", subject: "This week on Hollow Lane",
             labels: ["INBOX"],
             html: """
                 <!DOCTYPE html><html><head><title>Hollow Lane Gazette</title>
                 <link rel="stylesheet" href="https://news.example.com/style.css"></head>
                 <body style="font-family: -apple-system, sans-serif; padding: 12px">
                 <img id="logo" src="cid:logo.hollow-lane@example.com" width="160" height="48"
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
                contentID: "logo.hollow-lane@example.com")]),
        Mail(id: "m-garden-1", thread: "t-garden", minutesAgo: 60 * 26, from: "Cleo Marsh <cleo@example.com>",
             to: "Garden Club <garden@example.com>", subject: "Garden club minutes",
             labels: ["INBOX"],
             plain: "Minutes from Tuesday: the tulip bulbs arrive next week, and the shed key is with Dev."),
        Mail(id: "m-receipt-1", thread: "t-receipt", minutesAgo: 60 * 24 * 9, from: "Billing <billing@example.com>",
             to: "sam@example.com", subject: "Your receipt for December",
             labels: ["INBOX", "UNREAD"],
             plain: "Thanks for your order. Total: $18.00. This is a made-up receipt.",
             attachments: [Attachment(
                partID: "1", id: "att-receipt-1", mimeType: "text/plain", filename: "receipt.txt",
                bytes: Data("Made-up receipt\nOne lunch voucher: $18.00\n".utf8))]),
    ]

    private static let arrival = Mail(
        id: "m-new-1", thread: "t-new", minutesAgo: 0, from: "Dev Okafor <dev@example.com>",
        to: "Sam Tester <sam@example.com>", subject: "Just arrived", labels: ["INBOX", "UNREAD"],
        plain: "This one came in while the inbox was open.")

    private var hasArrived: Bool {
        mode == .arrivingHeld || (mode == .arriving && historyCalls.withLock { $0 } > 1)
    }

    private var mail: [Mail] {
        switch mode {
        case .empty, .offline, .apiDisabled, .scopeInsufficient: []
        case .fixture, .held: Self.mailbox
        case .arriving, .arrivingHeld: Self.mailbox + (hasArrived ? [Self.arrival] : [])
        }
    }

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
        if mode == .arriving, path == "history" { historyCalls.withLock { $0 += 1 } }
        let holds = switch mode {
        case .held: true
        case .arrivingHeld: path == "history"
        default: false
        }
        let atOnce = !holds || held.withLock { held in
            if !held.released { held.answers.append(answer) }
            return held.released
        }
        if atOnce { DispatchQueue.global().async(execute: answer) }
    }

    /// The JSON body for a GET of `path` under the mailbox root, or nil for a 404.
    fileprivate func answer(_ path: String) -> Any? {
        let historyID = hasArrived ? "2001" : "2000"
        switch path {
        case "profile":
            return ["emailAddress": "sam@example.com", "historyId": historyID]
        case "labels":
            return ["labels": ["INBOX", "UNREAD", "SENT", "TRASH", "SPAM", "DRAFT"].map {
                ["id": $0, "name": $0, "type": "system"]
            }]
        case "settings/sendAs":
            // A primary address, an accepted alias and a pending one: the picker lists the first two only.
            return ["sendAs": [
                ["sendAsEmail": "sam@example.com", "displayName": "Sam Tester", "isPrimary": true, "isDefault": true],
                ["sendAsEmail": "sam.alias@example.com", "displayName": "Sam at Work", "isDefault": false,
                 "verificationStatus": "accepted"],
                ["sendAsEmail": "sam.pending@example.com", "displayName": "Sam Pending", "isDefault": false,
                 "verificationStatus": "pending"],
            ] as [[String: Any]]]
        case "threads":
            var ids: [String] = []
            for item in mail.sorted(by: { $0.minutesAgo < $1.minutesAgo }) where !ids.contains(item.thread) {
                ids.append(item.thread)
            }
            return ["threads": ids.map { ["id": $0] }]
        case "history":
            guard hasArrived else { return ["historyId": historyID] }
            let ref: [String: Any] = ["id": Self.arrival.id, "threadId": Self.arrival.thread, "labelIds": Self.arrival.labels]
            return ["historyId": historyID, "history": [["id": "2001", "messagesAdded": [["message": ref]]]]]
        default:
            let parts = path.split(separator: "/").map(String.init)
            if parts.count == 4, parts[0] == "messages", parts[2] == "attachments" {
                return mail.first { $0.id == parts[1] }?.attachments.first { $0.id == parts[3] }.map {
                    ["size": $0.bytes.count, "data": base64URL($0.bytes)]
                }
            }
            guard parts.count == 2 else { return nil }
            if parts[0] == "threads" {
                let messages = mail.filter { $0.thread == parts[1] }
                return messages.isEmpty ? nil : ["id": parts[1], "messages": messages.map(json)]
            }
            if parts[0] == "messages" {
                return mail.first { $0.id == parts[1] }.map(json)
            }
            return nil
        }
    }

    private func json(_ mail: Mail) -> [String: Any] {
        var headers = [["name": "From", "value": mail.from], ["name": "To", "value": mail.to],
                       ["name": "Subject", "value": mail.subject],
                       ["name": "Message-ID", "value": "<\(mail.id)@mail.example.com>"]]
        if let cc = mail.cc { headers.append(["name": "Cc", "value": cc]) }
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

/// Base64url without padding, as Gmail sends bytes.
private func base64URL(_ data: Data) -> String {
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
        let root = FakeGmailServer.baseURL.path()
        let path = String(url.path().dropFirst(root.count))
        server.whenAnswerable(path) { [self] in
            guard server.mode != .offline else {
                client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
                return
            }
            let refusal = server.refusal
            let body = refusal == nil ? server.answer(path) : nil
            let status = refusal != nil ? 403 : body == nil ? 404 : 200
            let data = (try? JSONSerialization.data(withJSONObject: refusal ?? body ?? ["error": ["code": 404]])) ?? Data()
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                           headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}
}
#endif
