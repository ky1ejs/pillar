import PillarStore

/// Brings the local store up to date with Gmail (FR-31, FR-32).
///
/// The first sync, and any sync whose stored history id Gmail no longer has, is a full sync: the labels, then every
/// inbox thread with its messages' bodies. Later syncs read `history.list` from the stored history id and fetch only
/// the messages it names. Each page of either is one `MailStore.apply(_:)` transaction, so an interrupted sync leaves
/// the store as it was after some whole page, and the next sync carries on from there.
public actor SyncEngine {
    public enum Outcome: Sendable, Equatable {
        case full
        case incremental
    }

    private let client: GmailClient
    private let store: MailStore
    private let pageSize: Int
    private let fetchConcurrency: Int
    private var running: Task<Outcome, any Error>?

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

    /// Syncs, and says which kind of sync ran. Only one sync runs at a time: a call made while one runs waits for
    /// that sync and gets its result rather than starting another.
    @discardableResult
    public func sync() async throws -> Outcome {
        if let running { return try await running.value }
        let task = Task { try await self.run() }
        running = task
        defer { running = nil }
        return try await task.value
    }

    private func run() async throws -> Outcome {
        if let historyID = try store.historyID() {
            do {
                try await incrementalSync(from: historyID)
                return .incremental
            } catch GmailError.notFound {
                // FR-32: Gmail no longer has history from this id. Only history.list throws notFound here:
                // a message that is gone is skipped where it is fetched.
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
            let threads = try await fetchEach(page.threads?.map(\.id) ?? []) { id in
                try await ignoringNotFound { try await client.thread(id: id) }
            }
            let messages = threads.flatMap { $0.messages ?? [] }
            listed.formUnion(messages.map(\.id))
            pageToken = page.nextPageToken

            var batch = Self.batch(storing: messages)
            if pageToken == nil {
                // Stored inbox mail the listing didn't return has left the inbox since the store last synced.
                batch.labelChanges = try store.messageIDs(labelledWith: Label.inboxID).subtracting(listed)
                    .map { LabelChange(messageID: $0, removed: [Label.inboxID]) }
                batch.historyID = profile.historyId
            }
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
            let fetched = try await fetchEach(changes.messagesToFetch) { id in
                try await ignoringNotFound { try await client.message(id: id) }
            }
            let fetchedIDs = Set(fetched.map(\.id))
            pageToken = page.nextPageToken

            var batch = Self.batch(storing: fetched)
            // A fetched message is already in its current state, so its label changes are left out.
            batch.labelChanges = changes.labelChanges.filter { !fetchedIDs.contains($0.messageID) }
            // A message named in the history but gone by the time it was fetched has been deleted.
            batch.deletedMessageIDs = Array(changes.deleted.union(changes.messagesToFetch).subtracting(fetchedIDs))
            // Mid-way, the last record applied, so an interrupted sync resumes after this page. At the end, the
            // mailbox's current history id.
            batch.historyID = pageToken == nil ? (page.historyId ?? records.last?.id) : records.last?.id
            try store.apply(batch)
        } while pageToken != nil
    }

    // MARK: Helpers

    /// A batch storing `messages` and their body parts.
    private static func batch(storing messages: [GmailMessage]) -> SyncBatch {
        SyncBatch(
            messages: messages.map(\.storeMessage),
            bodyParts: Dictionary(messages.map { ($0.id, $0.bodyParts) }, uniquingKeysWith: { _, last in last }))
    }

    /// Runs `fetch` for each id, `fetchConcurrency` at a time, and returns the non-nil results in the ids' order.
    /// The first error cancels the rest and is thrown.
    private func fetchEach<Value: Sendable>(
        _ ids: [String], _ fetch: @escaping @Sendable (String) async throws -> Value?
    ) async throws -> [Value] {
        let width = max(1, fetchConcurrency)
        return try await withThrowingTaskGroup(of: (Int, Value?).self) { group in
            var results = [Value?](repeating: nil, count: ids.count)
            var next = 0
            while next < ids.count && next < width {
                let index = next
                group.addTask { (index, try await fetch(ids[index])) }
                next += 1
            }
            while let (index, result) = try await group.next() {
                results[index] = result
                if next < ids.count {
                    let index = next
                    group.addTask { (index, try await fetch(ids[index])) }
                    next += 1
                }
            }
            return results.compactMap { $0 }
        }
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
    /// Messages to fetch whole: those added, and those given the `INBOX` label, which the store may not have yet
    /// (mail moved back to the inbox). In first-seen order.
    private(set) var messagesToFetch: [String] = []
    private(set) var deleted = Set<String>()
    private var labels: [String: (added: Set<String>, removed: Set<String>)] = [:]
    private var labelOrder: [String] = []

    init(_ records: [GmailHistoryRecord]) {
        var toFetch = Set<String>()
        func fetch(_ id: String) {
            if toFetch.insert(id).inserted { messagesToFetch.append(id) }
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
            for entry in record.messagesAdded ?? [] { fetch(entry.message.id) }
            for entry in record.messagesDeleted ?? [] { deleted.insert(entry.message.id) }
            for entry in record.labelsAdded ?? [] {
                change(entry.message.id, add: entry.labelIds)
                if entry.labelIds.contains(Label.inboxID) { fetch(entry.message.id) }
            }
            for entry in record.labelsRemoved ?? [] { change(entry.message.id, remove: entry.labelIds) }
        }
        messagesToFetch.removeAll { deleted.contains($0) }
    }

    var labelChanges: [LabelChange] {
        labelOrder.compactMap { id in
            labels[id].map { LabelChange(messageID: id, added: $0.added, removed: $0.removed) }
        }
    }
}
