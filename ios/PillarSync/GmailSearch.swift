import Foundation
import PillarStore

/// Asks Gmail to search all of the mail, for the All Mail switch with a connection (FR-29, decision 0070), and
/// turns what it finds into inbox rows.
///
/// One page costs one `threads.list` (at most `maxResults` threads) and one `threads.get` in metadata format for each
/// thread on it that the store doesn't hold: `threads.list` gives only ids and a snippet, with no sender, subject or
/// date to show. A thread the store holds shows the store's own row, with no call. The first page is asked for with
/// the search; each further page only when the user asks for more ("load more" in the results).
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

    /// One page of the threads Gmail finds for `text`: the first with `pageToken` nil, then the page each answer's
    /// `nextPageToken` names. Its threads are newest first, each once. A thread Gmail lists but no longer has (a 404
    /// to its `threads.get`), or whose every message is hidden, is left out.
    public func page(matching text: String, pageToken: String? = nil) async throws -> GmailSearchPage {
        let listed = try await client.searchThreads(query: text, pageToken: pageToken, maxResults: maxResults)
        var ids: [String] = []
        for ref in listed.threads ?? [] where !ids.contains(ref.id) { ids.append(ref.id) }
        let stored = try store.threadRows(ids: ids)
        let storedIDs = Set(stored.map(\.id))
        let fetched = try await fetchThreads(ids.filter { !storedIDs.contains($0) })
        let locallyTrashed = try store.locallyTrashedMessageIDs(inThreads: fetched.map(\.id))
        let ownAddresses = try store.sendableAddresses().map(\.address)
        let fetchedRows = fetched.compactMap { thread in
            let visible = (thread.messages ?? []).filter { !locallyTrashed.contains($0.id) }
            return InboxThread(id: thread.id, messages: visible.map(\.storeMessage), ownAddresses: ownAddresses)
        }
        return GmailSearchPage(
            threads: (stored + fetchedRows).sorted { ($0.lastMessageDate, $0.id) > ($1.lastMessageDate, $1.id) },
            nextPageToken: listed.nextPageToken)
    }

    /// A metadata read for each of `ids`, `fetchConcurrency` at a time.
    private func fetchThreads(_ ids: [String]) async throws -> [GmailThread] {
        let client = client
        return try await withThrowingTaskGroup(of: GmailThread?.self) { group in
            var next = 0
            func add() {
                let id = ids[next]
                next += 1
                group.addTask {
                    do {
                        return try await client.thread(id: id, format: .metadata)
                    } catch GmailError.notFound {
                        return nil
                    }
                }
            }
            while next < ids.count, next < fetchConcurrency { add() }
            var threads: [GmailThread] = []
            while let thread = try await group.next() {
                if let thread { threads.append(thread) }
                if next < ids.count { add() }
            }
            return threads
        }
    }
}

/// One page of Gmail's search, as rows (`GmailThreadSearch.page(matching:pageToken:)`).
public struct GmailSearchPage: Sendable, Equatable {
    public var threads: [InboxThread]
    /// The token of Gmail's next page, or nil when this is the last.
    public var nextPageToken: String?

    public init(threads: [InboxThread], nextPageToken: String? = nil) {
        self.threads = threads
        self.nextPageToken = nextPageToken
    }
}
