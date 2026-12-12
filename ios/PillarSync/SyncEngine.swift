import PillarStore

/// Brings the local store up to date with Gmail (FR-31, FR-32).
///
/// **The invariant.** Every thread the store shows in the inbox is whole and current: every message Gmail has in
/// it, with Gmail's labels, and a body for every message it shows (not trashed, spam or draft). Threads out of the
/// inbox carry no such promise. They may lack messages, bodies or changes, because nothing reads them until they come
/// back. Every path keeps the promise:
/// - A thread enters the inbox only through a whole `threads.get` (full format) that replaces its stored copy and
///   deletes stored messages Gmail no longer has. That happens in a full sync for every listed thread. In an
///   incremental sync it happens for any message added, given `INBOX` or unhidden, in a thread the store doesn't
///   show in the inbox.
/// - A thread already in the inbox stays current through history. A message added or unhidden there is fetched, in
///   full when it is shown. Label changes and deletions are applied as recorded.
/// - After a 404 the history is gone, so a full sync re-fetches every listed thread whole. Before taking a stored
///   inbox thread the listing missed out of the inbox, it confirms with `threads.get`. Then it replays history from
///   the id taken before the listing, so changes made while it listed are applied. If there were any, it lists
///   again and fetches inbox threads the shifting listing skipped.
/// - Every write for a page, the replacements, deletions and new history id included, is one `MailStore.apply(_:)`
///   transaction. An interrupted sync leaves the store as it was after some whole page.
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
    /// Bumped by `cancel()`, so a cancelled worker that is still unwinding leaves the next one's state alone.
    private var generation = 0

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
                let generation = generation
                worker = Task { await self.work(generation) }
            } else {
                nextWaiters.append(waiter)
            }
        }
    }

    /// Stops the running sync before its next store write, and fails every call waiting on it with
    /// `CancellationError`. The store keeps the pages already applied. A `sync()` made after this starts afresh.
    public func cancel() {
        guard let worker else { return }
        worker.cancel()
        self.worker = nil
        generation += 1
        let waiters = currentWaiters + nextWaiters
        currentWaiters = []
        nextWaiters = []
        for waiter in waiters { waiter.resume(throwing: CancellationError()) }
    }

    private func work(_ generation: Int) async {
        while self.generation == generation, !currentWaiters.isEmpty {
            let result: Result<Outcome, any Error>
            do {
                result = .success(try await run())
            } catch {
                result = .failure(error)
            }
            // cancel() has already answered this pass's callers, and a newer worker may own the state.
            guard self.generation == generation else { return }
            for waiter in currentWaiters { waiter.resume(with: result) }
            currentWaiters = nextWaiters
            nextWaiters = []
        }
        if self.generation == generation { worker = nil }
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
        // Taken before the listing. History from here is replayed at the end.
        let profile = try await client.profile()
        let labels = try await client.labels().map(\.storeLabel)
        try Task.checkCancellation()
        try store.replaceLabels(labels)

        var listed = Set<String>()
        var pageToken: String?
        repeat {
            let page = try await client.inboxThreads(pageToken: pageToken, maxResults: pageSize)
            let threadIDs = page.threads?.map(\.id) ?? []
            listed.formUnion(threadIDs)
            let threads = try await fetchThreads(threadIDs, format: .full)
            pageToken = page.nextPageToken

            var batch = try replacing(threads)
            if pageToken == nil {
                // The listing is complete only now. A stored inbox thread it didn't return is confirmed with Gmail:
                // listings page while mail moves, so a thread still in the inbox can be skipped.
                let missed = try store.inboxThreadIDs().subtracting(listed)
                let confirmed = try await fetchThreads(Array(missed).sorted(), format: .metadata)
                let stillInInbox = confirmed.filter { $0.1?.isInInbox == true }.map(\.0)
                let refreshed = try await fetchThreads(stillInInbox, format: .full)
                let others = confirmed.filter { $0.1?.isInInbox != true }
                // Out of the inbox now: its labels and messages as Gmail has them, with no new bodies.
                batch.merge(try replacing(refreshed + others, bodies: { thread in stillInInbox.contains(thread.id) }))
                batch.historyID = profile.historyId
            }
            try apply(batch)
        } while pageToken != nil

        // Changes made while the listing ran. If there were any, the listing may have shifted between pages and
        // skipped a thread that was in the inbox all along, so list again (ids only) and fetch any the store lacks.
        // Bounded, since mail can keep arriving; a thread still missed after that is fetched when it next changes.
        var changed = try await replay(from: profile.historyId)
        var relists = 0
        while changed, relists < 3, let historyID = try store.historyID() {
            relists += 1
            let listed = try await listInbox()
            let inInbox = try store.inboxThreadIDs()
            let missing = listed.filter { !inInbox.contains($0) }
            let threads = try await fetchThreads(missing, format: .full)
            try apply(try replacing(threads.filter { $0.1?.isInInbox == true }))
            changed = try await replay(from: historyID)
        }
    }

    /// An incremental sync from `historyID` that tolerates Gmail having dropped that history already. Returns true
    /// when it applied any history record.
    private func replay(from historyID: String) async throws -> Bool {
        do {
            return try await incrementalSync(from: historyID)
        } catch GmailError.notFound {
            // The next sync finds the stored id stale and runs a full sync.
            return false
        }
    }

    /// Every thread id `threads.list` returns for the inbox, page by page.
    private func listInbox() async throws -> [String] {
        var ids: [String] = []
        var pageToken: String?
        repeat {
            let page = try await client.inboxThreads(pageToken: pageToken, maxResults: pageSize)
            ids += page.threads?.map(\.id) ?? []
            pageToken = page.nextPageToken
        } while pageToken != nil
        return ids
    }

    // MARK: Incremental sync

    /// Returns true when it applied any history record.
    @discardableResult
    private func incrementalSync(from startHistoryID: String) async throws -> Bool {
        let client = client
        var applied = false
        var pageToken: String?
        repeat {
            let page = try await client.history(
                startHistoryID: startHistoryID, pageToken: pageToken, maxResults: pageSize)
            let records = page.history ?? []
            let changes = HistoryChanges(records)
            let plan = try plan(changes.candidates)

            let threads = try await fetchThreads(plan.threads, format: .full)
            let messages = try await fetchEach(plan.messages) { request in
                (request.id, try await ignoringNotFound { try await client.message(id: request.id, format: request.format) })
            }
            pageToken = page.nextPageToken

            // A thread entering the inbox replaces its stored copy. One that isn't in the inbox after all is left
            // as it was.
            var batch = try replacing(threads.filter { $0.1?.isInInbox == true })
            let fullIDs = Set(plan.messages.filter { $0.format == .full }.map(\.id))
            let single = messages.compactMap(\.1)
            batch.merge(Self.batch(storing: single, withBodies: { fullIDs.contains($0.id) && !$0.isHidden }))
            let fetchedIDs = Set(batch.messages.map(\.id))
            // A fetched message is already in its current state, so its label changes are left out.
            batch.labelChanges = changes.labelChanges.filter { !fetchedIDs.contains($0.messageID) }
            // A message named in the history but gone by the time it was fetched has been deleted.
            batch.deletedMessageIDs += Array(changes.deleted) + messages.filter { $0.1 == nil }.map(\.0)
            // Mid-way, the last record applied, so an interrupted sync resumes after this page. At the end, the
            // mailbox's current history id.
            batch.historyID = pageToken == nil ? (page.historyId ?? records.last?.id) : records.last?.id
            try apply(batch)
            applied = applied || !records.isEmpty
        } while pageToken != nil
        return applied
    }

    private struct MessageRequest: Sendable {
        var id: String
        var format: GmailClient.MessageFormat
    }

    /// What to fetch for the messages a page of history adds, gives `INBOX` or unhides:
    /// - in a thread the store shows in the inbox: the message, in full if it is shown, else as metadata;
    /// - in any other thread, stored or not: the whole thread, if the message is in the inbox and shown (or its
    ///   labels are unknown). Otherwise nothing: mail outside the inbox isn't kept current (see the invariant).
    private func plan(_ candidates: [HistoryChanges.Candidate]) throws -> (threads: [String], messages: [MessageRequest]) {
        let inInbox = try store.inboxStates(threadIDs: candidates.compactMap(\.ref.threadId))
        var threads: [String] = []
        var messages: [MessageRequest] = []
        for candidate in candidates {
            let labels = Set(candidate.ref.labelIds ?? []).union(candidate.addsInbox ? [Label.inboxID] : [])
            let hidden = !labels.isDisjoint(with: hiddenLabelIDs)
            guard let threadID = candidate.ref.threadId else {
                messages.append(MessageRequest(id: candidate.ref.id, format: .full))
                continue
            }
            if inInbox[threadID] == true {
                messages.append(MessageRequest(id: candidate.ref.id, format: hidden ? .metadata : .full))
            } else if candidate.ref.labelIds == nil || (labels.contains(Label.inboxID) && !hidden),
                      !threads.contains(threadID) {
                threads.append(threadID)
            }
        }
        return (threads, messages)
    }

    // MARK: Helpers

    /// Checks for cancellation, then applies the batch: `cancel()` never leaves half a page written.
    private func apply(_ batch: SyncBatch) throws {
        try Task.checkCancellation()
        try store.apply(batch)
    }

    /// Fetches each thread, pairing its id with the thread, or nil when Gmail answers 404.
    private func fetchThreads(
        _ ids: [String], format: GmailClient.MessageFormat
    ) async throws -> [(String, GmailThread?)] {
        let client = client
        return try await fetchEach(ids) { id in
            (id, try await ignoringNotFound { try await client.thread(id: id, format: format) })
        }
    }

    /// A batch replacing each thread's stored copy with Gmail's: its messages stored, and stored messages it no
    /// longer has deleted (all of them for a thread that answered 404). Bodies are stored for the messages the thread
    /// shows, in the threads `bodies` picks.
    private func replacing(
        _ threads: [(String, GmailThread?)], bodies: (GmailThread) -> Bool = { _ in true }
    ) throws -> SyncBatch {
        let stored = try store.messageIDs(inThreads: threads.map(\.0))
        var batch = SyncBatch()
        for (threadID, thread) in threads {
            let messages = thread?.messages ?? []
            let withBodies = thread.map(bodies) ?? false
            batch.merge(Self.batch(storing: messages, withBodies: { withBodies && !$0.isHidden }))
            batch.deletedMessageIDs += stored[threadID, default: []].subtracting(messages.map(\.id))
        }
        return batch
    }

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

extension SyncBatch {
    /// Adds `other`'s messages, body parts, label changes and deletions. History ids are left alone.
    fileprivate mutating func merge(_ other: SyncBatch) {
        messages += other.messages
        bodyParts.merge(other.bodyParts) { _, new in new }
        labelChanges += other.labelChanges
        deletedMessageIDs += other.deletedMessageIDs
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
    /// A message the page adds, gives the `INBOX` label, or unhides (takes `TRASH`, `SPAM` or `DRAFT` off), as the
    /// history record names it.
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
                candidates[index].ref = ref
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
            for entry in record.labelsRemoved ?? [] {
                change(entry.message.id, remove: entry.labelIds)
                if !hiddenLabelIDs.isDisjoint(with: entry.labelIds) { candidate(entry.message, addsInbox: false) }
            }
        }
        candidates.removeAll { deleted.contains($0.ref.id) }
    }

    var labelChanges: [LabelChange] {
        labelOrder.compactMap { id in
            labels[id].map { LabelChange(messageID: id, added: $0.added, removed: $0.removed) }
        }
    }
}
