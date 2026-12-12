import PillarStore

/// Brings the local store up to date with Gmail (FR-31, FR-32).
///
/// The store holds inbox threads, each one whole: every message of the thread, with bodies for the messages a
/// thread shows (not trashed, spam or draft). The first sync, and any sync whose stored history id Gmail no longer
/// has, is a full sync: the labels, then every inbox thread, reconciled with what the store holds. Later syncs read
/// `history.list` from the stored history id and fetch only what it names. Each page of either is one
/// `MailStore.apply(_:)` transaction, so an interrupted sync leaves the store as it was after some whole page.
public actor SyncEngine {
    public enum Outcome: Sendable, Equatable {
        case full
        case incremental
    }

    private typealias Waiter = CheckedContinuation<Outcome, any Error>

    private let client: GmailClient
    private let store: MailStore
    private let pageSize: Int
    private let fetchConcurrency: Int
    /// Callers the running pass will answer, and callers who asked while it ran, whom one more pass answers.
    private var currentWaiters: [Waiter] = []
    private var nextWaiters: [Waiter] = []
    private var worker: Task<Void, Never>?

    /// - Parameters:
    ///   - pageSize: threads per `threads.list` page and records per `history.list` page; each page is one
    ///     store transaction.
    ///   - fetchConcurrency: how many thread or message fetches run at once.
    public init(client: GmailClient, store: MailStore, pageSize: Int = 100, fetchConcurrency: Int = 4) {
        self.client = client
        self.store = store
        self.pageSize = pageSize
        self.fetchConcurrency = fetchConcurrency
    }

    /// Syncs, and says which kind of sync ran. Only one sync runs at a time. A call made while one runs is answered
    /// by one more sync that starts after it, which every such call shares, so no call is answered by a sync that
    /// began before it.
    @discardableResult
    public func sync() async throws -> Outcome {
        try await withCheckedThrowingContinuation { (waiter: Waiter) in
            if worker == nil {
                currentWaiters.append(waiter)
                worker = Task { await self.work() }
            } else {
                nextWaiters.append(waiter)
            }
        }
    }

    /// Stops the running sync before its next store transaction and fails every waiting call with
    /// `CancellationError`. The store keeps the pages already applied; the next sync carries on from them.
    public func cancel() {
        worker?.cancel()
    }

    private func work() async {
        while !currentWaiters.isEmpty {
            let result: Result<Outcome, any Error>
            do {
                result = .success(try await run())
            } catch {
                result = .failure(Task.isCancelled ? CancellationError() : error)
            }
            for waiter in currentWaiters { waiter.resume(with: result) }
            currentWaiters = nextWaiters
            nextWaiters = []
            if Task.isCancelled {
                for waiter in currentWaiters { waiter.resume(throwing: CancellationError()) }
                currentWaiters = []
            }
        }
        worker = nil
    }

    private func run() async throws -> Outcome {
        if let historyID = try store.historyID() {
            do {
                try await incrementalSync(from: historyID)
                return .incremental
            } catch GmailError.notFound {
                // FR-32: Gmail no longer has history from this id. Only history.list throws notFound here:
                // a message or thread that is gone is skipped where it is fetched.
            }
        }
        try await fullSync()
        return .full
    }

    // MARK: Full sync

    private func fullSync() async throws {
        let client = client
        // Taken before the listing, so changes made while it runs are replayed by the next incremental sync.
        let profile = try await client.profile()
        try store.replaceLabels(try await client.labels().map(\.storeLabel))

        var listed = Set<String>()
        var pageToken: String?
        repeat {
            let page = try await client.inboxThreads(pageToken: pageToken, maxResults: pageSize)
            let threadIDs = page.threads?.map(\.id) ?? []
            let fetched = try await fetchEach(threadIDs) { id in
                (id, try await ignoringNotFound { try await client.thread(id: id) })
            }
            pageToken = page.nextPageToken

            let messages = fetched.flatMap { $0.1?.messages ?? [] }
            var batch = Self.batch(storing: messages, withBodies: { !$0.isHidden })
            // Each thread as Gmail has it now: stored messages it no longer has are deleted. A thread that is gone
            // (404) loses all of them.
            let stored = try store.messageIDs(inThreads: threadIDs)
            for (threadID, thread) in fetched {
                let current = Set(thread?.messages?.map(\.id) ?? [])
                batch.deletedMessageIDs += stored[threadID, default: []].subtracting(current)
                listed.formUnion(current)
            }
            if pageToken == nil {
                // The listing is complete only now. Stored inbox mail it didn't return has left the inbox.
                batch.labelChanges = try store.messageIDs(labelledWith: Label.inboxID).subtracting(listed)
                    .map { LabelChange(messageID: $0, removed: [Label.inboxID]) }
                batch.historyID = profile.historyId
            }
            try Task.checkCancellation()
            try store.apply(batch)
        } while pageToken != nil
    }

    // MARK: Incremental sync

    private func incrementalSync(from startHistoryID: String) async throws {
        let client = client
        var pageToken: String?
        repeat {
            let page = try await client.history(
                startHistoryID: startHistoryID, pageToken: pageToken, maxResults: pageSize)
            let records = page.history ?? []
            let changes = HistoryChanges(records)
            let plan = try plan(changes.candidates)

            let threads = try await fetchEach(plan.threads) { id in
                try await ignoringNotFound { try await client.thread(id: id) }
            }
            let messages = try await fetchEach(plan.messages) { request in
                (request.id, try await ignoringNotFound { try await client.message(id: request.id, format: request.format) })
            }
            pageToken = page.nextPageToken

            // A thread the store didn't have is stored whole, if it is in the inbox now.
            let threadMessages = threads.filter(\.isInInbox).flatMap { $0.messages ?? [] }
            let threadMessageIDs = Set(threadMessages.map(\.id))
            let fullIDs = Set(plan.messages.filter { $0.format == .full }.map(\.id))
            let fetched = threadMessages + messages.compactMap(\.1)
            let fetchedIDs = Set(fetched.map(\.id))
            var batch = Self.batch(storing: fetched, withBodies: { message in
                fullIDs.contains(message.id) || (threadMessageIDs.contains(message.id) && !message.isHidden)
            })
            // A fetched message is already in its current state, so its label changes are left out.
            batch.labelChanges = changes.labelChanges.filter { !fetchedIDs.contains($0.messageID) }
            // A message named in the history but gone by the time it was fetched has been deleted.
            batch.deletedMessageIDs = Array(changes.deleted) + messages.filter { $0.1 == nil }.map(\.0)
            // Mid-way, the last record applied, so an interrupted sync resumes after this page. At the end, the
            // mailbox's current history id.
            batch.historyID = pageToken == nil ? (page.historyId ?? records.last?.id) : records.last?.id
            try Task.checkCancellation()
            try store.apply(batch)
        } while pageToken != nil
    }

    private struct MessageRequest: Sendable {
        var id: String
        var format: GmailClient.MessageFormat
    }

    /// What to fetch for the messages a page of history adds or moves to the inbox:
    /// - in a thread the store has (so has whole): the message, in full if it is inbox mail, else metadata only;
    /// - in a thread the store doesn't have: the whole thread, if the message is in the inbox. Other mail outside
    ///   the stored threads (spam, filtered mail, sent mail in an archived conversation) is not fetched.
    private func plan(_ candidates: [HistoryChanges.Candidate]) throws -> (threads: [String], messages: [MessageRequest]) {
        let stored = try store.inboxStates(threadIDs: candidates.compactMap(\.ref.threadId))
        var threads: [String] = []
        var messages: [MessageRequest] = []
        for candidate in candidates {
            let labels = Set(candidate.ref.labelIds ?? []).union(candidate.addsInbox ? [Label.inboxID] : [])
            let hidden = !labels.isDisjoint(with: hiddenLabelIDs)
            guard let threadID = candidate.ref.threadId else {
                messages.append(MessageRequest(id: candidate.ref.id, format: .full))
                continue
            }
            if let threadInInbox = stored[threadID] {
                let isInboxMail = !hidden && (threadInInbox || labels.contains(Label.inboxID))
                messages.append(MessageRequest(id: candidate.ref.id, format: isInboxMail ? .full : .metadata))
            } else if candidate.ref.labelIds == nil || labels.contains(Label.inboxID), !threads.contains(threadID) {
                threads.append(threadID)
            }
        }
        return (threads, messages)
    }

    // MARK: Helpers

    /// A batch storing `messages`, and the body parts of those `withBodies` picks.
    private static func batch(storing messages: [GmailMessage], withBodies: (GmailMessage) -> Bool) -> SyncBatch {
        SyncBatch(
            messages: messages.map(\.storeMessage),
            bodyParts: Dictionary(
                messages.filter(withBodies).map { ($0.id, $0.bodyParts) }, uniquingKeysWith: { _, last in last }))
    }

    /// Runs `fetch` for each item, `fetchConcurrency` at a time, and returns the non-nil results in the items'
    /// order. The first error cancels the rest and is thrown.
    private func fetchEach<Item: Sendable, Value: Sendable>(
        _ items: [Item], _ fetch: @escaping @Sendable (Item) async throws -> Value?
    ) async throws -> [Value] {
        let width = max(1, fetchConcurrency)
        return try await withThrowingTaskGroup(of: (Int, Value?).self) { group in
            var results = [Value?](repeating: nil, count: items.count)
            var next = 0
            while next < items.count && next < width {
                let index = next
                group.addTask { (index, try await fetch(items[index])) }
                next += 1
            }
            while let (index, result) = try await group.next() {
                results[index] = result
                if next < items.count {
                    let index = next
                    group.addTask { (index, try await fetch(items[index])) }
                    next += 1
                }
            }
            return results.compactMap { $0 }
        }
    }
}

/// Messages with these labels are not shown in a thread (as `MailStore` decides), so their bodies aren't fetched.
private let hiddenLabelIDs: Set<String> = [Label.trashID, Label.spamID, Label.draftID]

extension GmailMessage {
    fileprivate var isHidden: Bool { !Set(labelIds ?? []).isDisjoint(with: hiddenLabelIDs) }
}

extension GmailThread {
    /// True when a message the thread shows is labelled `INBOX`.
    fileprivate var isInInbox: Bool {
        (messages ?? []).contains { !$0.isHidden && ($0.labelIds ?? []).contains(Label.inboxID) }
    }
}

/// Runs `call`, and returns nil when Gmail answers 404.
private func ignoringNotFound<Value>(_ call: () async throws -> Value) async throws -> Value? {
    do {
        return try await call()
    } catch GmailError.notFound {
        return nil
    }
}

/// The net effect of one page of history records, in their order.
struct HistoryChanges {
    /// A message the page adds, or gives the `INBOX` label, as the history record names it.
    struct Candidate {
        var ref: GmailRef
        var addsInbox: Bool
    }

    /// In first-seen order, leaving out messages the page deletes.
    private(set) var candidates: [Candidate] = []
    private(set) var deleted = Set<String>()
    private var labels: [String: (added: Set<String>, removed: Set<String>)] = [:]
    private var labelOrder: [String] = []

    init(_ records: [GmailHistoryRecord]) {
        var seen: [String: Int] = [:]
        func candidate(_ ref: GmailRef, addsInbox: Bool) {
            if let index = seen[ref.id] {
                candidates[index].addsInbox = candidates[index].addsInbox || addsInbox
            } else {
                seen[ref.id] = candidates.count
                candidates.append(Candidate(ref: ref, addsInbox: addsInbox))
            }
        }
        func change(_ id: String, add: [String] = [], remove: [String] = []) {
            if labels[id] == nil { labelOrder.append(id) }
            var entry = labels[id] ?? ([], [])
            // The later record wins for each label.
            for label in add { entry.added.insert(label); entry.removed.remove(label) }
            for label in remove { entry.removed.insert(label); entry.added.remove(label) }
            labels[id] = entry
        }

        for record in records {
            for entry in record.messagesAdded ?? [] { candidate(entry.message, addsInbox: false) }
            for entry in record.messagesDeleted ?? [] { deleted.insert(entry.message.id) }
            for entry in record.labelsAdded ?? [] {
                change(entry.message.id, add: entry.labelIds)
                if entry.labelIds.contains(Label.inboxID) { candidate(entry.message, addsInbox: true) }
            }
            for entry in record.labelsRemoved ?? [] { change(entry.message.id, remove: entry.labelIds) }
        }
        candidates.removeAll { deleted.contains($0.ref.id) }
    }

    var labelChanges: [LabelChange] {
        labelOrder.compactMap { id in
            labels[id].map { LabelChange(messageID: id, added: $0.added, removed: $0.removed) }
        }
    }
}
