import Foundation
import PillarStore
@testable import PillarSync

/// An in-memory Gmail mailbox served to `GmailClient` through a `URLProtocol` stub. It answers the calls the sync
/// engine and the send service make, keeps Gmail's history as the mailbox changes, records every call, and can be
/// told to fail or slow down chosen calls. `messages/send` takes a raw message into the mailbox as a sent mail and
/// keeps its bytes (`received`). Each fake has its own host, so tests running in parallel don't share one.
///
/// Every person in it is made up, on example.com.
final class FakeGmail: @unchecked Sendable {
    struct Call: Equatable {
        /// The path under the mailbox root, such as `threads/t1` or `history`.
        var path: String
        var query: [String: String]
        var authorization: String?
        var method = "GET"
        /// The request's body, for a POST.
        var body: Data?
    }

    /// A message `messages/send` took: its raw bytes and the thread id the request named.
    struct Received {
        var raw: Data
        var threadID: String?
    }

    struct Mail {
        var id: String
        var threadID: String
        var labels: Set<String>
        var minutes: Int
        var from: EmailAddress
        var subject: String
        var text: String
        var html: String?
        var attachments: [Attachment] = []
        /// The charset the plain part's `Content-Type` names, and the bytes it holds when they aren't `text`'s UTF-8.
        var textCharset = "UTF-8"
        var textBytes: Data?
        /// The `Message-ID` header's value, angle brackets included; nil for `<id@mail.example.com>`.
        var messageIDHeader: String?
        /// The `Authentication-Results` headers' values, topmost first, above every other header.
        var authenticationResults: [String] = []

        var messageIDValue: String { messageIDHeader ?? "<\(id)@mail.example.com>" }

        var isHidden: Bool { !labels.isDisjoint(with: [Label.trashID, Label.spamID, Label.draftID]) }
    }

    /// A non-text part of a message: an attachment or an inline image. Its bytes are made up.
    struct Attachment {
        var partID: String
        var mimeType: String
        var filename: String = ""
        /// The `Content-ID` header's value, angle brackets included, or nil for none.
        var contentID: String?
        /// The `Content-Disposition` type (`inline` or `attachment`), or nil for no header.
        var disposition: String?
        var bytes: Data
        /// True when Gmail sends the bytes inside the message (`body.data`), false when behind an attachment id.
        var sentInline = false

        /// The id `messages.attachments.get` serves the bytes by, for a part not sent inline.
        var attachmentID: String { "att-\(partID)" }
    }

    static let ada = EmailAddress(name: "Ada Fernsby", address: "ada@example.com")
    static let bruno = EmailAddress(name: "Bruno Quill", address: "bruno@example.com")
    static let me = EmailAddress(name: "Sam Tester", address: "sam@example.com")

    let baseURL: URL
    let session: URLSession

    private let lock = NSLock()
    private var mail: [String: Mail] = [:]
    /// History records, oldest first, as JSON objects.
    private var history: [[String: Any]] = []
    private var currentHistoryID = 1000
    /// `history.list` from an id below this answers 404.
    private var oldestHistoryID = 1000
    private var recorded: [Call] = []
    private var offline: (on: Bool, paths: Set<String>?) = (false, nil)
    private var offlineError = URLError.Code.notConnectedToInternet
    /// Calls to `settings/...`, kept apart from `calls`: the sync engine lists the send-as addresses after every
    /// sync, and the tests of the mail sync count the calls it makes for the mail.
    private var recordedSettings: [Call] = []
    /// The send-as addresses `settings/sendAs` lists, as Gmail's JSON entries: a primary address, an accepted alias
    /// and a pending alias, all made up on example.com.
    private var sendAsEntries: [[String: Any]] = FakeGmail.defaultSendAs
    private var failures: [String: [(status: Int, retryAfter: String?, error: [String: Any])]] = [:]
    private var holds: [String: (skip: Int, hold: Hold)] = [:]
    private var unlisted = Set<String>()
    private var hooks: [(path: String, skip: Int, action: @Sendable () -> Void)] = []
    private var receivedMail: [Received] = []
    /// Paths whose next answer is dropped after the fake has acted on the call, as a connection lost on the way back.
    private var dropped: [String: Int] = [:]
    /// When set, `messages/send` sends from this address whatever the raw message's `From` says, as Gmail does
    /// for an alias the account can no longer send from.
    private var sendFromOverride: EmailAddress?
    private var searchLag = 0
    /// When set, `history.list` names messages without their thread id.
    var historyOmitsThreadIDs: Bool {
        get { locked { omitsThreadIDs } }
        set { locked { omitsThreadIDs = newValue } }
    }
    /// When set, `history.list` gives each message's labels as they are now, not as they were at the record.
    var historyShowsCurrentLabels: Bool {
        get { locked { showsCurrentLabels } }
        set { locked { showsCurrentLabels = newValue } }
    }
    /// The user labels `labels.list` returns, by id.
    private var userLabels: [String: String] = ["Label_1": "Receipts"]
    private var omitsThreadIDs = false
    private var showsCurrentLabels = false

    init() {
        let host = "\(UUID().uuidString.lowercased()).gmail.test"
        baseURL = URL(string: "https://\(host)/gmail/v1/users/me/")!
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FakeGmailProtocol.self]
        // As long as a test may take: by default a call held for 60 seconds, on a slow machine, times out.
        configuration.timeoutIntervalForRequest = 600
        session = URLSession(configuration: configuration)
        FakeGmailProtocol.register(self, host: host)
    }

    func client(
        tokens: any AccessTokenProvider = FixedToken(),
        sleep: @escaping @Sendable (Duration) async throws -> Void = { _ in }
    ) -> GmailClient {
        GmailClient(tokens: tokens, baseURL: baseURL, session: session, retry: .init(sleep: sleep))
    }

    // MARK: Mailbox changes, each recorded in the history as Gmail would

    var historyID: Int { locked { currentHistoryID } }

    /// Every call so far, in order.
    var calls: [Call] { locked { recorded } }

    private var attachmentsInFlight = 0
    private var peakAttachmentsInFlight = 0

    /// Peak concurrent attachments observed at the fake transport, before responses are delivered.
    var mostAttachmentsInFlight: Int { locked { peakAttachmentsInFlight } }

    fileprivate func startAttachmentRequest() {
        locked {
            attachmentsInFlight += 1
            peakAttachmentsInFlight = max(peakAttachmentsInFlight, attachmentsInFlight)
        }
    }

    fileprivate func endAttachmentRequest() {
        locked { attachmentsInFlight -= 1 }
    }

    func clearCalls() { locked { recorded = []; recordedSettings = [] } }

    /// Every call to a `settings/...` path so far, in order.
    var settingsCalls: [Call] { locked { recordedSettings } }

    static var defaultSendAs: [[String: Any]] { [
        ["sendAsEmail": me.address, "displayName": me.name, "isPrimary": true, "isDefault": true],
        ["sendAsEmail": "sam.alias@example.com", "displayName": "Sam at Work", "isDefault": false,
         "verificationStatus": "accepted"],
        ["sendAsEmail": "sam.pending@example.com", "displayName": "Sam Pending", "isDefault": false,
         "verificationStatus": "pending"],
    ] }

    /// Makes calls to `paths` (every call when nil) fail before they leave, with `code`, until `goOnline()`.
    func goOffline(paths: Set<String>? = nil, with code: URLError.Code = .notConnectedToInternet) {
        locked { offline = (true, paths); offlineError = code }
    }

    func goOnline() { locked { offline = (false, nil) } }

    /// Captures the offline failure when the request starts, even if a fixture reconnects before releasing its hold.
    fileprivate func offlineFailure(_ request: URLRequest) -> (URLError.Code, Hold?)? {
        guard let url = request.url else { return nil }
        let path = String(url.path.dropFirst(baseURL.path.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return locked {
            guard offline.on && (offline.paths?.contains(path) ?? true) else { return nil }
            return (offlineError, takeHold(for: path))
        }
    }

    /// The caller holds the fixture lock.
    private func takeHold(for path: String) -> Hold? {
        if holds[path]?.skip == 0 { return holds.removeValue(forKey: path)?.hold }
        holds[path]?.skip -= 1
        return nil
    }

    /// Every message `messages/send` took, in order.
    var received: [Received] { locked { receivedMail } }

    /// The next `times` calls to `path` are acted on, then answered with a lost connection instead of the answer.
    func dropAnswer(_ path: String, times: Int = 1) { locked { dropped[path, default: 0] += times } }
    /// The next `times` searches find nothing, whatever the fake holds.
    func lagSearch(times: Int) { locked { searchLag += times } }

    /// Makes `messages/send` send from `address`, whatever the raw message's `From` says.
    func sendFrom(_ address: EmailAddress?) { locked { sendFromOverride = address } }

    /// Replaces what `settings/sendAs` lists.
    func setSendAs(_ entries: [[String: Any]]) { locked { sendAsEntries = entries } }

    func add(
        _ id: String, thread: String, minutes: Int, from: EmailAddress = ada, subject: String = "Lunch on Friday",
        labels: Set<String> = [Label.inboxID, Label.unreadID], text: String? = nil, html: String? = nil,
        attachments: [Attachment] = [], textCharset: String = "UTF-8", textBytes: Data? = nil
    ) {
        locked {
            let message = Mail(
                id: id, threadID: thread, labels: labels, minutes: minutes, from: from, subject: subject,
                text: text ?? "Text of \(id)", html: html, attachments: attachments,
                textCharset: textCharset, textBytes: textBytes)
            mail[id] = message
            record(["messagesAdded": [["message": ref(message)]]])
        }
    }

    /// Sets the message's `Authentication-Results` headers, topmost first.
    func setAuthenticationResults(_ values: [String], of id: String) {
        locked { mail[id]?.authenticationResults = values }
    }

    func addLabels(_ labels: [String], to id: String) {
        locked {
            mail[id]?.labels.formUnion(labels)
            record(["labelsAdded": [["message": ref(mail[id]!), "labelIds": labels]]])
        }
    }

    func removeLabels(_ labels: [String], from id: String) {
        locked {
            mail[id]?.labels.subtract(labels)
            record(["labelsRemoved": [["message": ref(mail[id]!), "labelIds": labels]]])
        }
    }

    /// Creates a user label. Gmail records no history for it until a message gets it.
    func createLabel(_ id: String, name: String) {
        locked { userLabels[id] = name }
    }

    /// Renames a user label, keeping its id. Gmail records no history for that.
    func renameLabel(_ id: String, to name: String) {
        locked { userLabels[id] = name }
    }

    /// Deletes a user label, which takes it off every message. Gmail records no history for that.
    func deleteLabel(_ id: String) {
        locked {
            userLabels[id] = nil
            for messageID in Array(mail.keys) { mail[messageID]?.labels.remove(id) }
        }
    }

    /// Removes `INBOX` from every message of the thread, as archiving in Gmail's web client does.
    func archive(thread: String) {
        let ids = locked { mail.values.filter { $0.threadID == thread }.map(\.id).sorted() }
        for id in ids { removeLabels([Label.inboxID], from: id) }
    }

    /// Deletes a message for good.
    func delete(_ id: String) {
        locked {
            guard let message = mail.removeValue(forKey: id) else { return }
            record(["messagesDeleted": [["message": ref(message)]]])
        }
    }

    /// Drops the history before now, so `history.list` from any earlier id answers 404, as after about a week
    /// offline. History from the current id on stays available.
    func expireHistory() {
        locked { oldestHistoryID = currentHistoryID }
    }

    /// Leaves `thread` out of `threads.list` while it stays in the inbox, as a listing that shifts between pages
    /// can.
    func hideFromListing(_ thread: String) {
        locked { _ = unlisted.insert(thread) }
    }

    /// The next calls to `path` answer these statuses, one call each, before it answers normally again. Each
    /// failure sends `retryAfter` as its `Retry-After` header, and `reason` as its error reason, if given.
    func fail(_ path: String, with statuses: [Int], retryAfter: String? = nil, reason: String? = nil) {
        locked {
            failures[path, default: []].append(contentsOf: statuses.map { status in
                var error: [String: Any] = ["code": status]
                if let reason { error["errors"] = [["domain": "usageLimits", "reason": reason]] }
                return (status, retryAfter, error)
            })
        }
    }

    /// The next `times` calls to `path` are refused with `status` and an error body shaped as Gmail's: `message`
    /// as its text (in `error.message` and `errors[0].message`), `reason` as `errors[0].reason`, `errorStatus` as
    /// `error.status`, and each of `details` as an `ErrorInfo` detail's `reason`, with metadata naming a made-up
    /// project. Each part is left out when nil or empty.
    func refuse(
        _ path: String, status: Int = 403, times: Int = 1, reason: String? = nil, errorStatus: String? = nil,
        details: [String] = [], message: String = "Made-up text that names project 000 and quotes the request."
    ) {
        var error: [String: Any] = ["code": status, "message": message]
        if let reason { error["errors"] = [["message": message, "domain": "global", "reason": reason]] }
        if let errorStatus { error["status"] = errorStatus }
        if !details.isEmpty {
            error["details"] = details.map { detail -> [String: Any] in
                ["@type": "type.googleapis.com/google.rpc.ErrorInfo", "reason": detail, "domain": "googleapis.com",
                 "metadata": ["service": "gmail.googleapis.com", "consumer": "projects/000"]]
            }
        }
        let failure: (status: Int, retryAfter: String?, error: [String: Any]) = (status, nil, error)
        locked { failures[path, default: []].append(contentsOf: Array(repeating: failure, count: times)) }
    }

    /// Runs `action` once, when a call to `path` arrives after `skipping` earlier ones, before that call is answered.
    /// The call then answers from the mailbox as `action` left it. Lets a test change the mailbox
    /// at an exact point in a sync.
    func onCall(_ path: String, skipping: Int = 0, _ action: @escaping @Sendable () -> Void) {
        locked { hooks.append((path, skipping, action)) }
    }

    /// The threads Gmail shows in the inbox: those with a message labelled `INBOX` that isn't trashed, spam or a
    /// draft, as the store decides.
    var inboxThreadIDs: Set<String> {
        locked { Set(mail.values.filter { $0.labels.contains(Label.inboxID) && !$0.isHidden }.map(\.threadID)) }
    }

    /// Each message of the thread with its labels.
    func labels(inThread thread: String) -> [String: Set<String>] {
        locked {
            Dictionary(uniqueKeysWithValues: mail.values.filter { $0.threadID == thread }.map { ($0.id, $0.labels) })
        }
    }

    /// Holds the next call to `path`.
    func hold(_ path: String) -> Hold {
        hold(path, skipping: 0)
    }

    /// Holds a call to `path` after `skipping` earlier ones. It is recorded, then waits unanswered until `open()`.
    func hold(_ path: String, skipping: Int) -> Hold {
        let hold = Hold()
        locked { holds[path] = (skipping, hold) }
        return hold
    }

    // MARK: Serving

    /// The answer to `request`, and the hold its call must wait on before the answer is delivered, if any.
    func respond(
        to request: URLRequest
    ) -> (answer: (status: Int, headers: [String: String], body: Data), hold: Hold?, dropped: Bool) {
        let url = request.url!
        let path = String(url.path.dropFirst(baseURL.path.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let query = Dictionary(
            (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") },
            uniquingKeysWith: { _, last in last })

        let due: [@Sendable () -> Void] = locked {
            let due = hooks.filter { $0.path == path && $0.skip == 0 }.map(\.action)
            hooks.removeAll { $0.path == path && $0.skip == 0 }
            for index in hooks.indices where hooks[index].path == path { hooks[index].skip -= 1 }
            return due
        }
        for action in due { action() }

        let body = Self.body(of: request)
        let (hold, result, drop): (Hold?, (Int, [String: String], Data), Bool) = locked {
            let call = Call(
                path: path, query: query, authorization: request.value(forHTTPHeaderField: "Authorization"),
                method: request.httpMethod ?? "GET", body: body)
            if path.hasPrefix("settings/") { recordedSettings.append(call) } else { recorded.append(call) }
            let hold = takeHold(for: path)
            if var queued = failures[path], !queued.isEmpty {
                let failure = queued.removeFirst()
                failures[path] = queued
                let headers = failure.retryAfter.map { ["Retry-After": $0] } ?? [:]
                return (hold, (failure.status, headers, json(["error": failure.error])), false)
            }
            let result = call.method == "POST" ? post(path, body) : serve(path, query)
            let drop = (dropped[path] ?? 0) > 0
            if drop { dropped[path]! -= 1 }
            return (hold, result, drop)
        }
        return (result, hold, drop)
    }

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

    private func post(_ path: String, _ body: Data?) -> (Int, [String: String], Data) {
        let parts = path.split(separator: "/")
        if path == "labels", let body, let request = try? JSONDecoder().decode([String: String].self, from: body),
           let name = request["name"] {
            guard !userLabels.values.contains(name) else { return (409, [:], Data()) }
            let id = "Label_\(userLabels.count + 1)"
            userLabels[id] = name
            return ok(["id": id, "name": name, "type": "user"])
        }
        let modifiesThread = parts.count == 3 && parts[0] == "threads" && parts[2] == "modify"
        if path == "messages/batchModify" || modifiesThread {
            let change = body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            let additions = Set(change?["addLabelIds"] as? [String] ?? [])
            let removals = Set(change?["removeLabelIds"] as? [String] ?? [])
            let ids = modifiesThread ? mail.values.filter { $0.threadID == parts[1] }.map(\.id)
                : change?["ids"] as? [String] ?? []
            if modifiesThread, ids.isEmpty { return (404, [:], Data()) }
            for id in ids {
                guard var message = mail[id] else { continue }
                let added = additions.subtracting(message.labels)
                let removed = message.labels.intersection(removals)
                message.labels.formUnion(added)
                message.labels.subtract(removed)
                mail[id] = message
                if !added.isEmpty { record(["labelsAdded": [["message": ref(message), "labelIds": added.sorted()]]]) }
                if !removed.isEmpty { record(["labelsRemoved": [["message": ref(message), "labelIds": removed.sorted()]]]) }
            }
            return (204, [:], Data())
        }

        if parts.count == 3, parts[0] == "messages", parts[2] == "trash" {
            let id = String(parts[1])
            guard var message = mail[id] else { return (404, [:], Data()) }
            message.labels.remove(Label.inboxID)
            message.labels.insert(Label.trashID)
            mail[id] = message
            record(["labelsAdded": [["message": ref(message), "labelIds": [Label.trashID]]],
                    "labelsRemoved": [["message": ref(message), "labelIds": [Label.inboxID]]]])
            return (200, [:], json(ref(message)))
        }

        // messages/send takes the raw message into the mailbox and records it in history.
        guard path == "messages/send", let body,
              let request = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let raw = (request["raw"] as? String).flatMap({ Data(base64URLEncoded: $0) }),
              let parsed = try? ParsedEntity(raw)
        else { return (400, [:], json(["error": ["code": 400, "status": "INVALID_ARGUMENT"]])) }
        let threadID = request["threadId"] as? String
        receivedMail.append(Received(raw: raw, threadID: threadID))

        let number = receivedMail.count
        let id = "sent-\(number)"
        let text = (try? Self.text(of: parsed)) ?? ""
        let from = sendFromOverride ?? (try? parsed.addresses("From").first) ?? EmailAddress(address: "")
        let message = Mail(
            id: id, threadID: threadID ?? "t-sent-\(number)", labels: ["SENT"],
            minutes: (mail.values.map(\.minutes).max() ?? 0) + 1, from: from,
            subject: (try? parsed.decodedHeader("Subject")) ?? "", text: text,
            messageIDHeader: try? parsed.header("Message-ID"))
        mail[id] = message
        record(["messagesAdded": [["message": ref(message)]]])
        return ok(ref(message))
    }

    /// The first text part's decoded text.
    private static func text(of entity: ParsedEntity) throws -> String {
        if try entity.contentType().type.hasPrefix("multipart/") {
            return try entity.parts().first.map(text) ?? ""
        }
        return String(decoding: try entity.decodedBody(), as: UTF8.self)
    }

    private func serve(_ path: String, _ query: [String: String]) -> (Int, [String: String], Data) {
        let parts = path.split(separator: "/").map(String.init)
        switch (parts.first, parts.count) {
        case ("profile", 1):
            return ok(["emailAddress": Self.me.address, "historyId": String(currentHistoryID)])
        case ("labels", 1):
            // As Gmail lists them, every system label the mailbox uses is in the list.
            let system: [[String: String]] = ["INBOX", "UNREAD", "SENT", "SPAM", "TRASH", "DRAFT"].map { id in
                ["id": id, "name": id, "type": "system"]
            }
            let user: [[String: String]] = userLabels.map { id, name in ["id": id, "name": name, "type": "user"] }
                .sorted { first, second in first["id"]! < second["id"]! }
            return ok(["labels": system + user])
        case ("settings", 2) where parts[1] == "sendAs":
            return ok(["sendAs": sendAsEntries])
        case ("threads", 1) where query["q"] != nil:
            // A search: Gmail's `q`, matched simply. Every word must be in a message's subject, sender or text,
            // ignoring case, and messages in Trash or Spam are left out, as Gmail leaves them out by default. No
            // label filter. Threads newest first, as Gmail lists them.
            let words = query["q"]!.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
            let matching = mail.values.filter { message in
                message.labels.isDisjoint(with: [Label.trashID, Label.spamID]) && !words.isEmpty && words.allSatisfy {
                    [message.subject, message.from.name, message.from.address, message.text, message.html ?? ""]
                        .joined(separator: " ").lowercased().contains($0)
                }
            }
            let newest = Dictionary(matching.map { ($0.threadID, $0.minutes) }, uniquingKeysWith: max)
            let ids = newest.keys.sorted { (newest[$0]!, $0) > (newest[$1]!, $1) }
            let (page, next) = paginate(ids, query)
            return ok(["threads": page.map { ["id": $0] }], nextPageToken: next)
        case ("threads", 1):
            let ids = Set(mail.values.filter { $0.labels.contains(Label.inboxID) }.map(\.threadID))
                .subtracting(unlisted).sorted()
            let (page, next) = paginate(ids, query)
            return ok(["threads": page.map { ["id": $0] }], nextPageToken: next)
        case ("threads", 2):
            let messages = mail.values.filter { $0.threadID == parts[1] }.sorted { ($0.minutes, $0.id) < ($1.minutes, $1.id) }
            guard !messages.isEmpty else { return notFound }
            return ok(["id": parts[1], "messages": messages.map { format($0, query) }])
        case ("messages", 1):
            // Only the one search the send service makes: `rfc822msgid:<id>`.
            if searchLag > 0 { searchLag -= 1; return ok([:]) }
            let wanted = (query["q"] ?? "").replacingOccurrences(of: "rfc822msgid:", with: "")
                .trimmingCharacters(in: CharacterSet(charactersIn: "<> "))
            let matches = mail.values.filter { $0.messageIDValue == "<\(wanted)>" }.sorted { $0.id < $1.id }
            return ok(matches.isEmpty ? [:] : ["messages": matches.map { ["id": $0.id, "threadId": $0.threadID] }])
        case ("messages", 2):
            guard let message = mail[parts[1]] else { return notFound }
            return ok(format(message, query))
        case ("messages", 4) where parts[2] == "attachments":
            guard let attachment = mail[parts[1]]?.attachments.first(where: {
                !$0.sentInline && $0.attachmentID == parts[3]
            }) else { return notFound }
            return ok(["size": attachment.bytes.count, "data": attachment.bytes.base64URLEncoded])
        case ("history", 1):
            guard let start = Int(query["startHistoryId"] ?? ""), start >= oldestHistoryID else { return notFound }
            let records = history.filter { Int($0["id"] as! String)! > start }.map(served)
            let (page, next) = paginate(records, query)
            return ok(["history": page, "historyId": String(currentHistoryID)], nextPageToken: next)
        default:
            return notFound
        }
    }

    /// A history record as `history.list` serves it, after the knobs above.
    private func served(_ record: [String: Any]) -> [String: Any] {
        var record = record
        for key in ["messagesAdded", "messagesDeleted", "labelsAdded", "labelsRemoved"] {
            guard let entries = record[key] as? [[String: Any]] else { continue }
            record[key] = entries.map { entry in
                var entry = entry
                var ref = entry["message"] as! [String: Any]
                if omitsThreadIDs { ref["threadId"] = nil }
                if showsCurrentLabels, let message = mail[ref["id"] as! String] { ref["labelIds"] = message.labels.sorted() }
                entry["message"] = ref
                return entry
            }
        }
        return record
    }

    private func paginate<Item>(_ items: [Item], _ query: [String: String]) -> ([Item], String?) {
        let offset = Int(query["pageToken"] ?? "") ?? 0
        let size = Int(query["maxResults"] ?? "") ?? 100
        let end = min(offset + size, items.count)
        return (Array(items[min(offset, end)..<end]), end < items.count ? String(end) : nil)
    }

    private func record(_ changes: [String: Any]) {
        currentHistoryID += 1
        var entry = changes
        entry["id"] = String(currentHistoryID)
        history.append(entry)
    }

    private func ref(_ message: Mail) -> [String: Any] {
        ["id": message.id, "threadId": message.threadID, "labelIds": message.labels.sorted()]
    }

    /// The message in the request's `format`: `metadata` leaves out the body parts, and every header but the one
    /// `metadataHeaders` names, if it names one.
    private func format(_ message: Mail, _ query: [String: String]) -> [String: Any] {
        var body = full(message)
        if query["format"] == "metadata", var payload = body["payload"] as? [String: Any] {
            payload["parts"] = nil
            if let wanted = query["metadataHeaders"] {
                payload["headers"] = (payload["headers"] as? [[String: String]] ?? []).filter { $0["name"] == wanted }
            }
            body["payload"] = payload
        }
        return body
    }

    /// The message as `format=full` returns it: a multipart/alternative body with a text part and, if it has
    /// one, an HTML part; multipart/mixed when it has attachments, which follow the text parts. A message whose one
    /// attachment has part id `""` is single-part, as Gmail sends a message whose whole body is a file: the payload
    /// is that attachment, with no text parts.
    private func full(_ message: Mail) -> [String: Any] {
        let headers = message.authenticationResults.map { ["name": "Authentication-Results", "value": $0] } + [
            ["name": "From", "value": "\"\(message.from.name)\" <\(message.from.address)>"],
            ["name": "To", "value": "\(Self.me.name) <\(Self.me.address)>"],
            ["name": "Subject", "value": message.subject],
            ["name": "Message-ID", "value": message.messageIDValue],
        ]
        var payload: [String: Any]
        if message.attachments.count == 1, let only = message.attachments.first, only.partID.isEmpty {
            payload = attachmentLeaf(only)
            payload["headers"] = headers + (payload["headers"] as? [[String: String]] ?? [])
        } else {
            var parts: [[String: Any]] = [leaf("0", "text/plain", message.text, charset: message.textCharset, bytes: message.textBytes)]
            if let html = message.html { parts.append(leaf("1", "text/html", html)) }
            parts += message.attachments.map(attachmentLeaf)
            payload = [
                "partId": "",
                "mimeType": message.attachments.isEmpty ? "multipart/alternative" : "multipart/mixed",
                "filename": "", "headers": headers, "body": ["size": 0], "parts": parts,
            ]
        }
        let date = Int64(1_790_000_000_000) + Int64(message.minutes) * 60_000
        return [
            "id": message.id,
            "threadId": message.threadID,
            "labelIds": message.labels.sorted(),
            "snippet": String(message.text.prefix(40)),
            "internalDate": String(date),
            "payload": payload,
        ]
    }

    private func leaf(
        _ partID: String, _ mimeType: String, _ text: String, charset: String = "UTF-8", bytes: Data? = nil
    ) -> [String: Any] {
        let data = bytes ?? Data(text.utf8)
        return [
            "partId": partID, "mimeType": mimeType, "filename": "",
            "headers": [["name": "Content-Type", "value": "\(mimeType); charset=\"\(charset)\""]],
            "body": ["size": data.count, "data": data.base64URLEncoded],
        ]
    }

    private func attachmentLeaf(_ attachment: Attachment) -> [String: Any] {
        var headers = [["name": "Content-Type", "value": attachment.mimeType]]
        if let contentID = attachment.contentID { headers.append(["name": "Content-ID", "value": contentID]) }
        if let disposition = attachment.disposition {
            let filename = attachment.filename.isEmpty ? "" : "; filename=\"\(attachment.filename)\""
            headers.append(["name": "Content-Disposition", "value": disposition + filename])
        }
        var body: [String: Any] = ["size": attachment.bytes.count]
        if attachment.sentInline {
            body["data"] = attachment.bytes.base64URLEncoded
        } else {
            body["attachmentId"] = attachment.attachmentID
        }
        return [
            "partId": attachment.partID, "mimeType": attachment.mimeType, "filename": attachment.filename,
            "headers": headers, "body": body,
        ]
    }

    private var notFound: (Int, [String: String], Data) { (404, [:], json(["error": ["code": 404]])) }

    private func ok(_ object: [String: Any], nextPageToken: String? = nil) -> (Int, [String: String], Data) {
        var object = object
        if let nextPageToken { object["nextPageToken"] = nextPageToken }
        return (200, ["Content-Type": "application/json"], json(object))
    }

    private func json(_ object: Any) -> Data {
        try! JSONSerialization.data(withJSONObject: object)
    }

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }
}

extension Data {
    var base64URLEncoded: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

/// A call to the fake that waits, unanswered, until opened. See `FakeGmail.hold(_:)`.
final class Hold: Sendable {
    private let arrival = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    private let release = AsyncStream<Void>.makeStream()

    /// Returns once the held call has arrived at the fake.
    func arrived() async {
        for await _ in arrival.stream { return }
    }

    /// Lets the held call be answered. Safe to call more than once, and before the call arrives.
    func open() { release.continuation.finish() }

    func waitForRelease() async {
        arrival.continuation.yield()
        // Only open() finishes the stream. There are no elements to consume.
        for await _ in release.stream {}
    }
}

/// Routes each request to the fake registered for its host.
final class FakeGmailProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var fakes: [String: FakeGmail] = [:]

    static func register(_ fake: FakeGmail, host: String) {
        lock.lock()
        defer { lock.unlock() }
        fakes[host] = fake
    }

    private static func fake(for host: String) -> FakeGmail? {
        lock.lock()
        defer { lock.unlock() }
        return fakes[host]
    }

    private let stopLock = NSLock()
    private var stopped = false

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host(), let fake = Self.fake(for: host) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        if let (code, hold) = fake.offlineFailure(request) {
            let fail: @Sendable () -> Void = { [self] in
                guard !stopLock.withLock({ stopped }) else { return }
                client?.urlProtocol(self, didFailWithError: URLError(code))
            }
            if let hold {
                Task {
                    await hold.waitForRelease()
                    fail()
                }
            } else {
                fail()
            }
            return
        }
        let isAttachment = url.path.contains("/attachments/")
        if isAttachment { fake.startAttachmentRequest() }
        let (answer, hold, dropped) = fake.respond(to: request)
        let deliver: @Sendable () -> Void = { [self] in
            if isAttachment { fake.endAttachmentRequest() }
            // A load the session has stopped gets no answer.
            guard !stopLock.withLock({ stopped }) else { return }
            guard !dropped else {
                client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
                return
            }
            let response = HTTPURLResponse(
                url: url, statusCode: answer.status, httpVersion: "HTTP/1.1", headerFields: answer.headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: answer.body)
            client?.urlProtocolDidFinishLoading(self)
        }
        if let hold {
            Task {
                await hold.waitForRelease()
                deliver()
            }
        } else {
            deliver()
        }
    }

    override func stopLoading() { stopLock.withLock { stopped = true } }
}

struct FixedToken: AccessTokenProvider {
    var token = "test-token"
    func accessToken() async throws -> String { token }
}

struct FailingToken: AccessTokenProvider {
    var error: AccessTokenError
    func accessToken() async throws -> String { throw error }
}

/// Records the waits a client asks for, and returns from each at once.
final class SleepRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [Duration] = []

    var delays: [Duration] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    var sleep: @Sendable (Duration) async throws -> Void {
        { [self] duration in lock.withLock { recorded.append(duration) } }
    }
}
