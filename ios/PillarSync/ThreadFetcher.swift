import Foundation
import PillarStore

/// Fetches one thread whole and stores it, for a search result opened from All Mail (decision 0070): a thread the
/// store doesn't hold, or holds out of the inbox, where sync doesn't keep it current.
///
/// It keeps the sync engine's inbox promise (`SyncEngine`): the copy is Gmail's whole thread from `threads.get` in
/// full format, stored in one `MailStore.apply` with a body for every message it shows, replacing the stored copy
/// and deleting stored messages Gmail no longer has. So the thread is in the store's inbox only when Gmail's copy
/// is, and then it is whole and newer than the store's history id: a later sync's replay of history from that id
/// only re-applies changes the copy already has.
public struct ThreadFetcher: Sendable {
    private let client: GmailClient
    private let store: MailStore

    public init(client: GmailClient, store: MailStore) {
        self.client = client
        self.store = store
    }

    /// Fetches thread `threadID` and stores it. When Gmail answers 404, deletes the stored copy and throws
    /// `GmailError.notFound`. Any other failure leaves the store as it was.
    public func fetch(threadID: String) async throws {
        let thread: GmailThread?
        do {
            thread = try await client.thread(id: threadID, format: .full)
        } catch GmailError.notFound {
            thread = nil
        }
        try Task.checkCancellation()
        let messages = thread?.messages ?? []
        let stored = try store.messageIDs(inThreads: [threadID])[threadID] ?? []
        try store.apply(SyncBatch(
            messages: messages.map(\.storeMessage),
            deletedMessageIDs: Array(stored.subtracting(messages.map(\.id))).sorted(),
            bodyParts: Dictionary(
                messages.filter { !$0.isHidden }.map { ($0.id, $0.bodyParts) }, uniquingKeysWith: { _, last in last })))
        if thread == nil { throw GmailError.notFound }
    }
}
