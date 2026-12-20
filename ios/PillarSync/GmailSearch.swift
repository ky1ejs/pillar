import Foundation
import PillarStore

/// Asks Gmail to search all of the mail, for the All Mail switch with a connection (FR-29, decision 0070), and
/// turns what it finds into inbox rows.
///
/// One search costs one `threads.list` (the first page, at most `maxResults` threads) and one `threads.get` in
/// metadata format for each thread on it that the store doesn't hold: `threads.list` gives only ids and a snippet,
/// with no sender, subject or date to show. A thread the store holds shows the store's own row, with no call.
///
/// The text goes to Gmail as typed, in the request only. Nothing here logs it.
public struct GmailThreadSearch: Sendable {
    private let client: GmailClient
    private let store: MailStore
    private let maxResults: Int
    private let fetchConcurrency: Int

    public init(client: GmailClient, store: MailStore, maxResults: Int = 20, fetchConcurrency: Int = 4) {
        self.client = client
        self.store = store
        self.maxResults = maxResults
        self.fetchConcurrency = max(1, fetchConcurrency)
    }

    /// The threads Gmail finds for `text`, newest first, each once. A thread Gmail lists but no longer has (a 404
    /// to its `threads.get`), or whose every message is hidden, is left out.
    public func threads(matching text: String) async throws -> [InboxThread] {
        let listed = try await client.searchThreads(query: text, pageToken: nil, maxResults: maxResults)
        var ids: [String] = []
        for ref in listed.threads ?? [] where !ids.contains(ref.id) { ids.append(ref.id) }
        let stored = try store.threadRows(ids: ids)
        let storedIDs = Set(stored.map(\.id))
        let fetched = try await rows(ids.filter { !storedIDs.contains($0) })
        return (stored + fetched).sorted { ($0.lastMessageDate, $0.id) > ($1.lastMessageDate, $1.id) }
    }

    /// A row from `threads.get` (metadata) for each of `ids`, `fetchConcurrency` at a time.
    private func rows(_ ids: [String]) async throws -> [InboxThread] {
        let client = client
        return try await withThrowingTaskGroup(of: InboxThread?.self) { group in
            var next = 0
            func add() {
                let id = ids[next]
                next += 1
                group.addTask {
                    let thread: GmailThread
                    do {
                        thread = try await client.thread(id: id, format: .metadata)
                    } catch GmailError.notFound {
                        return nil
                    }
                    return InboxThread(id: id, messages: (thread.messages ?? []).map(\.storeMessage))
                }
            }
            while next < ids.count, next < fetchConcurrency { add() }
            var rows: [InboxThread] = []
            while let row = try await group.next() {
                if let row { rows.append(row) }
                if next < ids.count { add() }
            }
            return rows
        }
    }
}
