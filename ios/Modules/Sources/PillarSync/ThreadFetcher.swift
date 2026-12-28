import Foundation
import PillarStore

/// Fetches one thread whole and stores it, for a search result opened from All Mail (decision 0070): a thread the
/// store doesn't hold, or holds out of the inbox, where sync doesn't keep it current.
///
/// It keeps the sync engine's inbox promise (`SyncEngine`): the copy is Gmail's whole thread from `threads.get` in
/// full format, stored in one `MailStore.apply` with a body for every message it shows, replacing the stored copy
/// and deleting stored messages Gmail no longer has. So the thread is in the store's inbox only when Gmail's copy
/// is, and then it is whole.
///
/// It runs beside the sync engine, not on its worker, so a sync can store the same thread, or move the history id
/// past a change to it, while Gmail's answer is on its way; written then, the older copy would undo the sync's.
/// So the copy is written only if the store has had no `apply`, `replaceLabels` or `eraseAll` since just before the request
/// (`MailStore.apply(_:ifNothingWrittenSince:)`), checked in the write's own transaction, and otherwise fetched
/// again, up to `attempts` times. A copy written that way was served after every change the store holds, so it is
/// at least as new as the store's history id, and a later sync's replay from that id only re-applies changes the
/// copy has. A sync that stores the thread after it writes the copy replaces it, as any sync does.
public struct ThreadFetcher: Sendable {
    private let client: GmailClient
    private let store: MailStore
    private let attempts: Int

    private let onVerifiedMail: (@Sendable () -> Void)?

    /// - Parameters:
    ///   - attempts: how many times a fetch asks Gmail while the store keeps changing under it.
    ///   - onVerifiedMail: told when `fetchMissingVerdicts` has stored a verdict, as `SyncEngine`'s is.
    public init(
        client: GmailClient, store: MailStore, attempts: Int = 3, onVerifiedMail: (@Sendable () -> Void)? = nil
    ) {
        self.onVerifiedMail = onVerifiedMail
        self.client = client
        self.store = store
        self.attempts = max(1, attempts)
    }

    /// Fetches thread `threadID` and stores it. When Gmail answers 404, deletes the stored copy and throws
    /// `GmailError.notFound`. When the store changes under every one of `attempts` fetches, throws
    /// `ThreadFetcher.StoreKeptChanging`. Any other failure leaves the store as it was.
    public func fetch(threadID: String) async throws {
        for _ in 0..<attempts {
            let mark = store.writeMark()
            let thread: GmailThread?
            do {
                thread = try await client.thread(id: threadID, format: .full)
            } catch GmailError.notFound {
                thread = nil
            }
            try Task.checkCancellation()
            let messages = thread?.messages ?? []
            let stored = try store.messageIDs(inThreads: [threadID])[threadID] ?? []
            let written = try store.apply(SyncBatch(
                messages: messages.map(\.storeMessage),
                deletedMessageIDs: Array(stored.subtracting(messages.map(\.id))).sorted(),
                bodyParts: Dictionary(
                    messages.filter { !$0.isHidden }.map { ($0.id, $0.bodyParts) },
                    uniquingKeysWith: { _, last in last })),
                ifNothingWrittenSince: mark)
            guard written else { continue }
            if thread == nil { throw GmailError.notFound }
            return
        }
        throw StoreKeptChanging()
    }

    /// Asks Gmail for the `Authentication-Results` headers of each message thread `threadID` shows that was stored
    /// before the app read them, and stores the verdict (decision 0099). `VerdictBackfill` asks for the
    /// inbox's after a sync, so this covers other mail and what that hasn't reached. One with no such header is stored as
    /// unknown, so each is asked for once. A message Gmail no longer has is passed over; any other failure throws,
    /// leaving that message and those after it to the next open.
    public func fetchMissingVerdicts(threadID: String) async throws {
        var hasStored = false
        defer { if hasStored { onVerifiedMail?() } }
        for message in try store.messagesWithoutVerdict(inThread: threadID) {
            do {
                let headers = try await client.authenticationResults(messageID: message.id)
                try store.storeVerdict(
                    AuthenticationResults.dmarcVerdict(headers: headers, from: message.from), messageID: message.id)
                hasStored = true
            } catch GmailError.notFound {
                continue
            }
        }
    }

    /// The store was written by something else, such as a sync, during every fetch, so no copy was stored.
    public struct StoreKeptChanging: Error, Equatable {
        public init() {}
    }
}
