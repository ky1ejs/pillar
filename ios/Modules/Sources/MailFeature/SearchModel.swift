import Foundation
import Observation
import PillarStore
import PillarSync
import os

/// Where a search's threads come from. `StoredMailSearch` in the app, the store's full-text search (decision 0056);
/// tests pass one whose answers they hold and release.
protocol MailSearching: Sendable {
    /// The threads matching `text` in `scope`, newest first. Runs off the main thread.
    func search(_ text: String, scope: SearchScope) async throws -> [InboxThread]
}

/// Gmail's own search over all of the mail, which the All Mail switch adds with a connection (FR-29, decision
/// 0070). `GmailThreadSearch` in the app; tests pass one that counts, holds or fails.
public protocol GmailSearching: Sendable {
    /// One page of the threads Gmail finds for `text` as typed, as inbox rows, newest first: the first with
    /// `pageToken` nil, then the page the last answer's `nextPageToken` names. Runs off the main thread.
    func search(_ text: String, pageToken: String?) async throws -> GmailSearchPage
}

extension GmailThreadSearch: GmailSearching {
    public func search(_ text: String, pageToken: String?) async throws -> GmailSearchPage {
        try await page(matching: text, pageToken: pageToken)
    }
}

/// The store's own search, run off the main thread. Reads only the store, so it answers offline (FR-30).
struct StoredMailSearch: MailSearching {
    private let read: @Sendable (String, SearchScope) throws -> [InboxThread]

    init(store: MailStore) {
        read = { text, scope in try store.search(text, scope: scope) }
    }

    #if DEBUG
    /// For tests: `read` stands in for the store's search, to see where it runs.
    init(read: @escaping @Sendable (String, SearchScope) throws -> [InboxThread]) {
        self.read = read
    }
    #endif

    func search(_ text: String, scope: SearchScope) async throws -> [InboxThread] {
        let read = read
        // Detached, so the read never runs on the main actor, whoever calls.
        return try await Task.detached(priority: .userInitiated) {
            try read(text, scope)
        }.value
    }
}

/// The inbox's search (decisions 0061, 0070): the text as typed, the All Mail switch, and the threads the last search
/// found. Each change of either runs a new search; only the newest search's answer is shown, so a slower earlier
/// one never replaces it.
///
/// With All Mail on, the store's search answers first, and Gmail's search (`gmail`) runs beside it, after
/// `gmailDelay` so a burst of keystrokes asks Gmail once. Gmail's threads are merged in when they arrive: each thread
/// once, newest first. Gmail's rows for the previous text stay until the newer search's answer replaces them, as the
/// stored rows do, so the list doesn't blank between keystrokes. When Gmail has more, `loadMoreFromGmail()` asks for
/// its next page, merged in the same way. With All Mail off, Gmail is never asked. When Gmail can't be reached or
/// fails, the stored results stay and `gmailState` says so; it is never shown as an error.
///
/// A search session starts when the field is first used and ends with Cancel, when the field loses focus with
/// nothing in it, or when the text is cleared while the field has no focus. The switch is off at the start of every session, never remembered.
///
/// Nothing here logs the search text: it is mail-adjacent (decision 0061). It goes to Gmail only, in the request.
@Observable @MainActor
public final class SearchModel {
    /// What the inbox shows for the search.
    public enum Phase: Equatable, Sendable {
        /// The text has no word to search for: the inbox shows, as with no search.
        case inbox
        /// The first search of this text is running, or Gmail is still being asked, and nothing is shown yet.
        case searching
        /// The last search found threads (`results`).
        case results
        /// The last search found nothing.
        case noResults
        /// The last search failed.
        case failed
    }

    /// Gmail's part of the current search.
    public enum GmailState: Equatable, Sendable {
        /// Gmail isn't asked: All Mail is off, there is nothing to search for, or the app has no Gmail search.
        case notAsked
        /// Gmail's answer is awaited.
        case asking
        /// Gmail's threads are merged into `results`.
        case answered
        /// Gmail couldn't be reached or failed: the results are from this iPhone only.
        case unavailable
    }

    /// The search text as typed.
    public var text = "" {
        didSet {
            guard text != oldValue else { return }
            // Emptied with no focus (the clear button after opening a result or scrolling): the session is over,
            // so the switch turns off here, whichever way the text was emptied (FR-29).
            if text.isEmpty, !isEditing, !isEnding { end() } else { run() }
        }
    }

    /// The All Mail switch: on, the search looks through every stored thread but those in Trash or Spam, and asks
    /// Gmail too (FR-29); off, through inbox threads only (FR-28).
    public var allMail = false {
        didSet { if allMail != oldValue, !isEnding { run() } }
    }

    /// Whether the search field has focus.
    private(set) var isEditing = false
    /// The store's part of the last search, as `Phase` names it: `.searching` until its first answer.
    private var storedPhase = Phase.inbox
    /// The threads the newest finished stored search found, newest first. Kept while a newer search runs, so the
    /// list doesn't blank between keystrokes.
    private var storedResults: [InboxThread] = []
    /// The search whose stored answer `storedResults` holds.
    private var storedSearch = 0
    /// The threads Gmail found, every page asked for so far, for which search, and the token of Gmail's next page.
    /// Kept while a newer search asks Gmail, so the list doesn't blank between keystrokes; replaced by that
    /// search's answer, and emptied when Gmail fails or isn't asked.
    private var gmailResults: (search: Int, threads: [InboxThread], nextPage: String?) = (0, [], nil)
    public private(set) var gmailState = GmailState.notAsked
    /// Whether Gmail's next page is being asked for.
    public private(set) var isLoadingMore = false
    /// Whether the last ask for Gmail's next page failed. The row stays, to try again.
    public private(set) var loadingMoreFailed = false

    /// Set while `end()` resets the state, so the resets start no search and don't end the session again.
    @ObservationIgnored private var isEnding = false
    @ObservationIgnored private let searcher: any MailSearching
    @ObservationIgnored private let gmail: (any GmailSearching)?
    @ObservationIgnored private let gmailDelay: Duration
    /// The threads `markRead(threadID:)` was told of since the newest search started.
    @ObservationIgnored private var readSinceSearch: Set<String> = []
    /// Counts the searches started, so an answer that isn't the newest's is dropped.
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var running: Task<Void, Never>?
    @ObservationIgnored private var asking: Task<Void, Never>?
    @ObservationIgnored private var askingMore: Task<Void, Never>?
    @ObservationIgnored private let log = Logger(subsystem: "dev.kylejs.pillar", category: "search")

    /// - Parameters:
    ///   - gmail: Gmail's search, asked with All Mail on; nil never asks Gmail.
    ///   - gmailDelay: how long the text and switch must stay as they are before Gmail is asked.
    init(searcher: any MailSearching, gmail: (any GmailSearching)? = nil, gmailDelay: Duration = .milliseconds(400)) {
        self.searcher = searcher
        self.gmail = gmail
        self.gmailDelay = gmailDelay
    }

    var scope: SearchScope { allMail ? .everythingStored : .inbox }

    /// Whether the text has a word to search for, so the results show in place of the inbox.
    public var showsResults: Bool { Self.hasWord(text) }

    /// Whether a search session is open, so the field offers Cancel.
    public var isActive: Bool { isEditing || !text.isEmpty }

    /// The threads to show: the stored search's, with Gmail's merged in, each thread once (the stored row wins),
    /// newest first. Until a newer search's answers arrive, either side's rows may be the previous search's.
    public var results: [InboxThread] {
        guard !gmailResults.threads.isEmpty else { return storedResults }
        return Self.merge(storedResults, gmailResults.threads)
    }

    /// Whether the results end with a row that loads Gmail's next page: Gmail answered the current search and has
    /// more.
    public var offersMoreFromGmail: Bool {
        gmailState == .answered && gmailResults.search == generation && gmailResults.nextPage != nil
    }

    public var phase: Phase {
        switch storedPhase {
        case .inbox, .searching:
            return storedPhase
        case .results, .noResults, .failed:
            if !results.isEmpty { return .results }
            // Nothing on the phone matched (or its search failed): wait for Gmail before saying so.
            if gmailState == .asking { return .searching }
            return storedPhase == .failed ? .failed : .noResults
        }
    }

    /// `stored` and `fetched` as one list: each thread once, the stored row first, newest first.
    static func merge(_ stored: [InboxThread], _ fetched: [InboxThread]) -> [InboxThread] {
        let storedIDs = Set(stored.map(\.id))
        return (stored + fetched.filter { !storedIDs.contains($0.id) })
            .sorted { ($0.lastMessageDate, $0.id) > ($1.lastMessageDate, $1.id) }
    }

    /// Re-reads the current inbox search after a local archive commits.
    public func refreshInboxResults() async {
        guard showsResults, !allMail else { return }
        run()
        await running?.value
    }

    /// Trash can change both the inbox and All Mail results.
    public func refreshAfterTrash(threadID: String) async {
        await refreshAfterTrash(threadIDs: [threadID])
    }

    public func refreshAfterTrash(threadIDs: Set<String>) async {
        guard showsResults else { return }
        storedResults.removeAll { threadIDs.contains($0.id) }
        gmailResults.threads.removeAll { threadIDs.contains($0.id) }
        run()
        await running?.value
    }

    /// Shows the thread's row as read, once it is open with nothing unread. The search isn't run again: with All Mail on that
    /// would ask Gmail again and drop the pages loaded so far.
    public func markRead(threadID: String) {
        readSinceSearch.insert(threadID)
        storedResults = showingRead(storedResults)
        gmailResults.threads = showingRead(gmailResults.threads)
    }

    /// `threads` with those read since the search started shown as read: its answer may have been read before.
    private func showingRead(_ threads: [InboxThread]) -> [InboxThread] {
        threads.map { thread in
            var thread = thread
            if readSinceSearch.contains(thread.id) { thread.isUnread = false }
            return thread
        }
    }

    /// The field gained or lost focus. Losing it with nothing typed ends the session.
    public func setEditing(_ editing: Bool) {
        isEditing = editing
        if !editing, text.isEmpty { end() }
    }

    /// Ends the session: Cancel, sign-out and a UI test's scenario switch. The text empties, the switch turns
    /// off and any running search's answer is dropped.
    public func end() {
        isEnding = true
        defer { isEnding = false }
        isEditing = false
        text = ""
        allMail = false
        stop()
        storedResults = []
        storedPhase = .inbox
        gmailResults = (0, [], nil)
    }

    /// Text with a letter or digit in it: the store splits the text into words at every other character, so text
    /// with none finds nothing (decision 0056).
    static func hasWord(_ text: String) -> Bool {
        text.unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) }
    }

    /// Asks Gmail for the next page of the current search, when `offersMoreFromGmail`. Its threads are merged in
    /// as the first page's were. A failure keeps what is shown and the row, to try again.
    public func loadMoreFromGmail() {
        guard offersMoreFromGmail, !isLoadingMore, let gmail, let token = gmailResults.nextPage else { return }
        let current = generation, text = text
        isLoadingMore = true
        loadingMoreFailed = false
        askingMore = Task { [weak self] in
            let answer: Result<GmailSearchPage, any Error>
            do {
                answer = .success(try await gmail.search(text, pageToken: token))
            } catch {
                answer = .failure(error)
            }
            self?.finishMore(current, answer)
        }
    }

    /// Cancels the running searches and drops their answers. Gmail's rows stay until `run()` or an answer
    /// replaces them.
    private func stop() {
        running?.cancel()
        running = nil
        asking?.cancel()
        asking = nil
        askingMore?.cancel()
        askingMore = nil
        generation += 1
        readSinceSearch = []
        gmailState = .notAsked
        isLoadingMore = false
        loadingMoreFailed = false
    }

    private func run() {
        let shownBefore = phase
        stop()
        let current = generation
        guard showsResults else {
            storedResults = []
            storedPhase = .inbox
            gmailResults = (0, [], nil)
            return
        }
        // From no results too, so the placeholder doesn't answer for a search that hasn't finished.
        if shownBefore == .inbox || shownBefore == .failed || shownBefore == .noResults {
            storedResults = []
            storedPhase = .searching
            gmailResults = (0, [], nil)
        }
        let searcher = searcher, text = text, scope = scope
        running = Task { [weak self] in
            let answer: Result<[InboxThread], any Error>
            do {
                answer = .success(try await searcher.search(text, scope: scope))
            } catch {
                answer = .failure(error)
            }
            self?.finish(current, answer)
        }
        guard allMail, let gmail else {
            gmailResults = (0, [], nil)
            return
        }
        gmailState = .asking
        let delay = gmailDelay
        asking = Task { [weak self] in
            let answer: Result<GmailSearchPage, any Error>
            do {
                try await Task.sleep(for: delay)
                answer = .success(try await gmail.search(text, pageToken: nil))
            } catch {
                answer = .failure(error)
            }
            self?.finishGmail(current, answer)
        }
    }

    private func finish(_ search: Int, _ answer: Result<[InboxThread], any Error>) {
        // A newer search, or the session's end, came since this one started.
        guard search == generation else { return }
        running = nil
        storedSearch = search
        switch answer {
        case .success(let threads):
            storedResults = showingRead(threads)
            storedPhase = threads.isEmpty ? .noResults : .results
        case .failure(let error):
            // The error's type only: its description could carry the query.
            log.error("search failed: \(String(describing: type(of: error)), privacy: .public)")
            storedResults = []
            storedPhase = .failed
        }
    }

    private func finishGmail(_ search: Int, _ answer: Result<GmailSearchPage, any Error>) {
        // A newer search, or the session's end, came since this one started: its answer is for other text.
        guard search == generation else { return }
        asking = nil
        switch answer {
        case .success(let page):
            gmailResults = (search, showingRead(page.threads), page.nextPageToken)
            gmailState = .answered
        case .failure(let error):
            // No connection, or Gmail refused: the stored results stand. The error's type only, as above.
            log.notice("Gmail search failed: \(String(describing: type(of: error)), privacy: .public)")
            gmailResults = (0, [], nil)
            gmailState = .unavailable
        }
    }

    private func finishMore(_ search: Int, _ answer: Result<GmailSearchPage, any Error>) {
        // A newer search, or the session's end, came since this page was asked for.
        guard search == generation else { return }
        askingMore = nil
        isLoadingMore = false
        switch answer {
        case .success(let page):
            let shown = Set(gmailResults.threads.map(\.id))
            gmailResults.threads += showingRead(page.threads.filter { !shown.contains($0.id) })
            gmailResults.nextPage = page.nextPageToken
        case .failure(let error):
            // The error's type only, as above.
            log.notice("Gmail's next page failed: \(String(describing: type(of: error)), privacy: .public)")
            loadingMoreFailed = true
        }
    }
}
